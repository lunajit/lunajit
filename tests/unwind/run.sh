#!/bin/sh
# Build the unwind helpers in a temporary directory and compare all tests
# against the no-JIT oracle.  Each test is run five times on the oracle to
# check determinism and once on the candidate binary; each run has a 60 s
# limit.  Outputs are compared as (exit status, stdout, stderr).
set -eu

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <binary>" >&2
  exit 2
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
NEXT_DIR=$(CDPATH= cd -- "$SCRIPT_DIR/../.." && pwd)
INCLUDE_DIR="$NEXT_DIR/src/include"
ORACLE="$SCRIPT_DIR/../oracle-nojit/src/luajit"
CANDIDATE=$1

if [ ! -x "$CANDIDATE" ]; then
  echo "run.sh: candidate is not executable: $CANDIDATE" >&2
  exit 2
fi
if [ ! -x "$ORACLE" ]; then
  echo "run.sh: oracle is not executable: $ORACLE" >&2
  exit 2
fi

WORK=$(mktemp -d "${TMPDIR:-/tmp}/unwind-run.XXXXXX")
cleanup() {
  rm -rf "$WORK"
}
trap cleanup EXIT HUP INT TERM

CC=${CC:-gcc}
CXX=${CXX:-g++}

"$CC" -shared -fPIC -O2 -I"$INCLUDE_DIR" -o "$WORK/cmod.so" "$SCRIPT_DIR/cmod.c"
"$CXX" -shared -fPIC -O2 -I"$INCLUDE_DIR" -o "$WORK/cxxmod.so" "$SCRIPT_DIR/cxxmod.cc"
"$CC" -shared -fPIC -O2 -funwind-tables -o "$WORK/cblib.so" "$SCRIPT_DIR/cblib.c"
"$CXX" -shared -fPIC -O2 -o "$WORK/cblibxx.so" "$SCRIPT_DIR/cblib.cc"

export UNWIND_MODDIR="$WORK"
python3 - "$SCRIPT_DIR" "$CANDIDATE" "$ORACLE" "$WORK" <<'PY'
import difflib
import os
import signal
import subprocess
import sys

script_dir, candidate, oracle, workdir = sys.argv[1:5]
candidate = os.path.realpath(candidate)
oracle = os.path.realpath(oracle)
TIMEOUT = 60
ORACLE_RUNS = 5
TESTS = [
    "errors.lua",
    "coro.lua",
    "hooks.lua",
    "ffi_cb.lua",
    "cxx.lua",
    "gc.lua",
    "depth.lua", "cb_slots.lua",
]


def run_one(binary, test_path):
    env = dict(os.environ)
    for k in ("LUA_INIT", "LUA_PATH", "LUA_CPATH"):
        env.pop(k, None)
    env["UNWIND_MODDIR"] = workdir
    env["TZ"] = "UTC"
    proc = subprocess.Popen(
        [binary, "-joff", test_path],
        cwd=workdir,
        env=env,
        stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    timed_out = False
    try:
        out, err = proc.communicate(timeout=TIMEOUT)
        rc = proc.returncode
    except subprocess.TimeoutExpired:
        timed_out = True
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except OSError:
            pass
        out, err = proc.communicate()
        rc = 124
    return (rc, out, err, timed_out)


def show_diff(name, cand, ref):
    crc, cout, cerr, cto = cand
    rrc, rout, rerr, rto = ref
    print("--- %s candidate rc=%s timeout=%s oracle rc=%s timeout=%s" %
          (name, crc, cto, rrc, rto), file=sys.stderr)
    if cout != rout:
        print("stdout differs:", file=sys.stderr)
        diff = difflib.unified_diff(
            rout.decode("utf-8", "replace").splitlines(),
            cout.decode("utf-8", "replace").splitlines(),
            "oracle", "candidate", lineterm="")
        for line in list(diff)[:80]:
            print(line, file=sys.stderr)
    if cerr != rerr:
        print("stderr differs:", file=sys.stderr)
        diff = difflib.unified_diff(
            rerr.decode("utf-8", "replace").splitlines(),
            cerr.decode("utf-8", "replace").splitlines(),
            "oracle", "candidate", lineterm="")
        for line in list(diff)[:80]:
            print(line, file=sys.stderr)


def is_bad_run(result):
    rc, out, err, timed_out = result
    return timed_out or rc < 0


bad = False
for name in TESTS:
    path = os.path.join(script_dir, name)
    oracle_runs = [run_one(oracle, path) for _ in range(ORACLE_RUNS)]
    deterministic = all(r == oracle_runs[0] for r in oracle_runs[1:])
    cand = run_one(candidate, path)
    ref = oracle_runs[0]

    if not deterministic:
        status = "DIFFERENT"
        bad = True
        print("# oracle output not deterministic across 5 runs", file=sys.stderr)
        print("%s %s" % (name, status))
        continue

    if cand == ref:
        if is_bad_run(cand):
            status = "fails_in_both"
            bad = True
        elif cand[0] != 0:
            status = "fails_in_both"
            bad = True
        else:
            status = "same"
    else:
        status = "DIFFERENT"
        bad = True
        show_diff(name, cand, ref)

    if is_bad_run(cand) or is_bad_run(ref):
        bad = True
    print("%s %s" % (name, status))

sys.exit(1 if bad else 0)
PY
