#!/bin/sh
# Conformance test runner.
#
# Usage: tests/run.sh <binary>
#
# Runs the three suites in tests/vendor/ with <binary> and with the reference
# no-JIT oracle (tests/oracle-nojit, built from unmodified sources with
# -DLUAJIT_DISABLE_JIT), always passing -joff to both. Each test file runs in
# its own process (60 second timeout) in a fresh copy of its suite in a
# temporary working directory. lua5.1-tests runs with the all.lua prelude via
# tests/puc-driver.lua and with LUA_PATH=?;./?.lua;;; files in tests/patched/
# replace vendored files only to skip documented Lua 5.1-vs-LuaJIT differences.
# Exit code and combined stdout+stderr are compared after exactly these
# normalisations:
#
#   1. Addresses: every 0x[0-9a-fA-F]+ is replaced with 0xADDR.
#   2. Program path: the absolute path of the interpreter under test and the
#      absolute path of the oracle are both replaced with <LUAJIT>.
#   3. Timings: decimal/integer numbers followed by a time unit
#      (seconds/sec/s/milliseconds/msec/ms/us/µs/ns) are replaced with <TIME>.
#   4. Build number: the time of the commit at the end of the version. The two
#      programs are built from different commits.
#
# No other normalisation is applied (in particular dates, temp file names,
# locale strings and exit codes are compared literally).
#
# Suites:
#   lua-Harness:        every test_lua/*.t file, run with -l profile_luajit21.
#   lua5.1-tests:       every top-level *.lua file except all.lua (the suite
#                       driver); files.lua is skipped (see SKIP below).
#   LuaJIT-test-cleanup: every .lua file selected by the suite's index files,
#                       evaluated with the suite's tag rules for a non-JIT
#                       LuaJIT 2.1 build on x64 Linux, run through its
#                       test/test.lua runner.
#   The sibling jit/ directory of each binary, if present, is copied to the
#   temporary working directory so require("jit.*") uses that tree's modules.
#
# Skipped (non-deterministic) tests, with reason:
#   lua5.1-tests/files.lua: prints the current wall-clock date and time.
#
# A test whose exit code or normalised output differs is "different".
# A test that fails in both (non-zero exit, or a non-TODO TAP "not ok" line
# for lua-Harness) with identical normalised output and exit code counts as
# "same" and is listed separately as "fails in both".
#
# Exit status is 0 only if no test differs.

set -eu

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <binary>" >&2
  exit 2
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
CANDIDATE=$1
ORACLE=${ORACLE:-$SCRIPT_DIR/oracle-nojit/src/luajit}

exec python3 - "$SCRIPT_DIR" "$CANDIDATE" "$ORACLE" <<'PY'
import difflib
import os
import re
import shutil
import signal
import subprocess
import sys
import tempfile
from concurrent.futures import ThreadPoolExecutor

script_dir, candidate, oracle = sys.argv[1:4]
vendor = os.path.join(script_dir, "vendor")
harness_dir = os.path.join(vendor, "lua-Harness", "test_lua")
puc_dir = os.path.join(vendor, "lua5.1-tests")
cleanup_dir = os.path.join(vendor, "LuaJIT-test-cleanup")
patched_dir = os.path.join(script_dir, "patched")
puc_driver = os.path.join(script_dir, "puc-driver.lua")

candidate = os.path.realpath(candidate)
oracle = os.path.realpath(oracle)
TIMEOUT = 60

# Non-deterministic tests: name -> reason.
SKIP = {
    "lua5.1-tests/files.lua": "prints the current wall-clock date and time",
}
# Driver script, not a test file.
PUC_DRIVER = "all.lua"
PUC_WRAPPER = "__driver.lua"

# Tags used by LuaJIT-test-cleanup's index filter. This is the tag set of a
# non-JIT LuaJIT 2.1 build on x64 Linux with FFI and bit enabled.
CLEANUP_TAGS = {
    "lua": 5.1,
    "luajit": 2.1,
    "x64": True,
    "linux": True,
    "ffi": True,
    "bit": True,
    "goto": True,
    "hexfloat": True,
    "le": True,
    "fpu": True,
    "abi64": True,
    "table.new": True,
    "compat5.2": False,
    "slow": False,
    "jit": False,
}

TIMING_RE = re.compile(
    r"\b\d+(?:\.\d+)?\s*(?:seconds?|secs?|s|milliseconds?|msecs?|ms|us|µs|ns)\b"
)


def normalize(text, bin_paths):
    for p in bin_paths:
        text = text.replace(p, "<LUAJIT>")
    text = re.sub(r"0x[0-9a-fA-F]+", "0xADDR", text)
    text = TIMING_RE.sub("<TIME>", text)
    text = re.sub(r"LuaJIT 2\.1\.(\d+|ROLLING)", "LuaJIT 2.1.<BUILD>", text)
    return text


def want_meta(meta):
    for polarity, tag, cond in re.findall(r"([+-])([^ <>=]+)([<>=0-9.]*)", meta):
        tagval = CLEANUP_TAGS.get(tag)
        if cond == "" or not tagval:
            condresult = tagval
        else:
            op = cond.rstrip("0123456789.")
            val = float(cond[len(op):])
            if tagval is None:
                condresult = False
            elif op == "<":
                condresult = tagval < val
            elif op == ">":
                condresult = tagval > val
            elif op == ">=":
                condresult = tagval >= val
            elif op == "<=":
                condresult = tagval <= val
            elif op == "=":
                condresult = tagval == val
            else:
                condresult = False
        if polarity == "-":
            condresult = not condresult
        if not condresult:
            return False
    return True


def cleanup_files():
    files = []

    def scan(path):
        with open(os.path.join(path, "index")) as fp:
            for line in fp:
                line = line.strip()
                if not line:
                    continue
                m = re.search(r" [+-]", line)
                if m:
                    name, meta = line[:m.start()], line[m.start():]
                else:
                    name, meta = line, ""
                if not want_meta(meta):
                    continue
                p = os.path.join(path, name)
                if os.path.isdir(p):
                    scan(p)
                else:
                    files.append(os.path.relpath(p, cleanup_dir))

    scan(os.path.join(cleanup_dir, "test"))
    return files


def build_test_list():
    tests = []
    for f in sorted(os.listdir(harness_dir)):
        if f.endswith(".t"):
            tests.append(("lua-Harness", f))
    for f in sorted(os.listdir(puc_dir)):
        if f.endswith(".lua") and f != PUC_DRIVER:
            tests.append(("lua5.1-tests", f))
    for f in sorted(cleanup_files()):
        tests.append(("LuaJIT-test-cleanup", f))
    return tests


def prepare(suite, base, binpath):
    if suite == "lua-Harness":
        shutil.copytree(harness_dir, base)
    elif suite == "lua5.1-tests":
        shutil.copytree(puc_dir, base)
        shutil.copyfile(puc_driver, os.path.join(base, PUC_WRAPPER))
    else:
        os.makedirs(base)
        shutil.copytree(os.path.join(cleanup_dir, "test"), os.path.join(base, "test"))
        csrc = os.path.join(patched_dir, "contents.lua")
        if os.path.isfile(csrc):
            shutil.copyfile(csrc, os.path.join(base, "test", "lib", "contents.lua"))
    if suite in ("lua-Harness", "lua5.1-tests"):
        for name in os.listdir(patched_dir):
            src = os.path.join(patched_dir, name)
            dst = os.path.join(base, name)
            if os.path.isfile(src) and os.path.isfile(dst):
                shutil.copyfile(src, dst)
    jitdir = os.path.join(os.path.dirname(binpath), "jit")
    if os.path.isdir(jitdir):
        shutil.copytree(jitdir, os.path.join(base, "jit"))


def run_command(cmd, cwd, suite):
    env = dict(os.environ)
    for k in ("LUA_INIT", "LUA_PATH", "LUA_CPATH"):
        env.pop(k, None)
    env["TZ"] = "UTC"
    if suite == "lua5.1-tests":
        env["LUA_PATH"] = "?;./?.lua;;"
    proc = subprocess.Popen(
        cmd, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True,
    )
    try:
        out, _ = proc.communicate(timeout=TIMEOUT)
        rc = proc.returncode
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except OSError:
            pass
        out, _ = proc.communicate()
        rc = 124
        out += b"\n<RUNNER: TIMEOUT>\n"
    return rc, out.decode("utf-8", "replace")


def run_test(suite, name, tmpbase):
    base = os.path.join(tmpbase, suite, re.sub(r"[^A-Za-z0-9_.-]", "_", name))
    results = []
    for binpath in (candidate, oracle):
        if os.path.exists(base):
            shutil.rmtree(base)
        prepare(suite, base, binpath)
        if suite == "lua-Harness":
            cmd = [binpath, "-joff", "-l", "profile_luajit21", name]
        elif suite == "lua5.1-tests":
            cmd = [binpath, "-joff", PUC_WRAPPER, name]
        else:
            cmd = [binpath, "-joff", "test/test.lua", name]
        rc, out = run_command(cmd, base, suite)
        out = normalize(out, (candidate, oracle))
        results.append((rc, out))
        shutil.rmtree(base, ignore_errors=True)
    return results


def main():
    tests = build_test_list()
    skipped = []
    runnable = []
    for suite, name in tests:
        key = suite + "/" + name
        if key in SKIP:
            skipped.append((suite, name, SKIP[key]))
        else:
            runnable.append((suite, name))

    tmpbase = tempfile.mkdtemp(prefix="lj-tests-")
    try:
        with ThreadPoolExecutor(max_workers=min(8, os.cpu_count() or 4)) as ex:
            futures = [(t, ex.submit(run_test, t[0], t[1], tmpbase)) for t in runnable]
            results = []
            for (suite, name), fut in futures:
                (rc_c, out_c), (rc_o, out_o) = fut.result()
                results.append((suite, name, rc_c, out_c, rc_o, out_o))
    finally:
        shutil.rmtree(tmpbase, ignore_errors=True)

    suites = ["lua-Harness", "lua5.1-tests", "LuaJIT-test-cleanup"]
    any_diff = False
    for suite in suites:
        sres = [r for r in results if r[0] == suite]
        sres.sort(key=lambda r: r[1])
        same = []
        different = []
        fails_both = []
        for _, name, rc_c, out_c, rc_o, out_o in sres:
            same_run = (rc_c == rc_o and out_c == out_o)
            failed = rc_c != 0 or rc_o != 0
            if suite == "lua-Harness":
                def tap_failed(out):
                    return any(l.startswith("not ok") and "# TODO" not in l
                               for l in out.splitlines())
                if tap_failed(out_c) or tap_failed(out_o):
                    failed = True
            if same_run:
                same.append(name)
                if failed:
                    fails_both.append(name)
            else:
                different.append((name, rc_c, out_c, rc_o, out_o))
        names_diff = [d[0] for d in different]
        print("%s: tests=%d same=%d different=%d fails_in_both=%d" % (
            suite, len(sres), len(same), len(different), len(fails_both)))
        print("  different: %s" % (", ".join(names_diff) if names_diff else "(none)"))
        print("  fails in both: %s" % (", ".join(fails_both) if fails_both else "(none)"))
        suite_skips = [(n, r) for s, n, r in skipped if s == suite]
        if suite_skips:
            print("  skipped: %s" % ", ".join("%s (%s)" % x for x in suite_skips))
        if "-v" in sys.argv:
            for name, rc_c, out_c, rc_o, out_o in different:
                print("  --- %s (candidate rc=%d, oracle rc=%d)" % (name, rc_c, rc_o))
                for line in difflib.unified_diff(
                        out_c.splitlines(), out_o.splitlines(),
                        "candidate", "oracle", lineterm=""):
                    print("    " + line)
        if different:
            any_diff = True
    sys.exit(1 if any_diff else 0)


main()
PY
