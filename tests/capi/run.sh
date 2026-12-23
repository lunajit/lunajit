#!/bin/sh
# C-module conformance tests: lua-cjson, LPeg and LuaSocket.
#
# Usage: tests/capi/run.sh <binary>
#
# Downloads pinned release tarballs into /tmp/lj-capi-cache, verifies their
# SHA-256 checksums from checksums.txt, builds the unmodified C modules against
# src headers, and runs each project's own regression tests with both the
# candidate binary and the no-JIT oracle (always passing -joff).
#
#   lua-cjson 2.1.0.20 -> tests/test.lua via cjson-driver.lua (sorted pairs
#                        for diagnostic dumps only; with tests/genutf8.pl data)
#   lpeg 1.1.0        -> test.lua
#   luasocket 3.1.0   -> the Linux CI regression list from .github/workflows:
#                        hello.lua, testclnt.lua (with testsrvr.lua on
#                        localhost:8383), stufftest.lua, excepttest.lua,
#                        test_bind.lua, test_getaddrinfo.lua, ltn12test.lua,
#                        mimetest.lua, urltest.lua, test_socket_error.lua
#
# Each test runs in a temporary working directory; the luasocket network tests
# use only loopback. Exit code and stdout/stderr are compared after only:
#   1. the candidate and oracle binary paths are replaced by <LUAJIT>;
#   2. the number in "done in <number>s" timing lines is replaced by <TIME>.
#
# Exit status is 0 only if no test differs.

set -eu

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <binary>" >&2
  exit 2
fi

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
CANDIDATE=$1
ORACLE=${ORACLE:-$SCRIPT_DIR/../oracle-nojit/src/luajit}

exec python3 - "$SCRIPT_DIR" "$CANDIDATE" "$ORACLE" <<'PY'
import hashlib
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time

script_dir, candidate, oracle = sys.argv[1:4]
candidate = os.path.realpath(candidate)
oracle = os.path.realpath(oracle)
headers = os.path.realpath(os.path.join(script_dir, "..", "..", "src", "include"))
checksums_path = os.path.join(script_dir, "checksums.txt")
cache_dir = "/tmp/lj-capi-cache"
timeout = 120

if not os.path.isfile(candidate) or not os.access(candidate, os.X_OK):
    sys.exit("capi: candidate is not executable: %s" % candidate)
if not os.path.isfile(oracle) or not os.access(oracle, os.X_OK):
    sys.exit("capi: oracle is not executable: %s" % oracle)
for h in ("lua.h", "luaconf.h", "lauxlib.h", "lualib.h"):
    if not os.path.isfile(os.path.join(headers, h)):
        sys.exit("capi: missing header in project src: %s" % os.path.join(headers, h))

URLS = {
    "lua-cjson-2.1.0.20.tar.gz":
        "https://github.com/openresty/lua-cjson/archive/refs/tags/2.1.0.20.tar.gz",
    "lpeg-1.1.0.tar.gz":
        "https://www.inf.puc-rio.br/~roberto/lpeg/lpeg-1.1.0.tar.gz",
    "luasocket-v3.1.0.tar.gz":
        "https://github.com/lunarmodules/luasocket/archive/refs/tags/v3.1.0.tar.gz",
}
ARCHIVE_TO_DIR = {
    "lua-cjson-2.1.0.20.tar.gz": "lua-cjson",
    "lpeg-1.1.0.tar.gz": "lpeg",
    "luasocket-v3.1.0.tar.gz": "luasocket",
}


def sha256_file(path):
    h = hashlib.sha256()
    with open(path, "rb") as fp:
        for chunk in iter(lambda: fp.read(1024 * 1024), b""):
            h.update(chunk)
    return h.hexdigest()


def read_checksums():
    expected = {}
    with open(checksums_path, "r", encoding="utf-8") as fp:
        for line in fp:
            line = line.strip()
            if not line or line.startswith("#"):
                continue
            parts = line.split()
            if len(parts) != 2:
                sys.exit("capi: malformed checksums.txt line: %r" % line)
            expected[parts[1]] = parts[0]
    if set(expected) != set(URLS):
        sys.exit("capi: checksums.txt does not match pinned archives")
    return expected


def fetch_archives():
    expected = read_checksums()
    os.makedirs(cache_dir, exist_ok=True)
    paths = {}
    for name in sorted(URLS):
        path = os.path.join(cache_dir, name)
        want = expected[name]
        if not os.path.isfile(path):
            tmp = path + ".tmp"
            try:
                subprocess.run(["curl", "-fsSL", "--retry", "3", "-o", tmp, URLS[name]],
                               check=True)
            except Exception as e:
                sys.exit("capi: download failed for %s: %s" % (URLS[name], e))
            os.replace(tmp, path)
        got = sha256_file(path)
        if got != want:
            sys.exit("capi: sha256 mismatch for %s: expected %s got %s" %
                     (path, want, got))
        paths[name] = path
    return paths


def run_build(args, cwd, label):
    proc = subprocess.run(args, cwd=cwd, stdout=subprocess.PIPE,
                          stderr=subprocess.STDOUT, text=True)
    if proc.returncode != 0:
        sys.stderr.write("capi: build failed: %s\n" % label)
        sys.stderr.write(proc.stdout)
        sys.exit(1)


def run_limited(argv, cwd, env, timeout_s=timeout):
    proc = subprocess.Popen(
        argv, cwd=cwd, env=env, stdin=subprocess.DEVNULL,
        stdout=subprocess.PIPE, stderr=subprocess.PIPE,
        start_new_session=True,
    )
    try:
        out, err = proc.communicate(timeout=timeout_s)
        rc = proc.returncode
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except OSError:
            pass
        out, err = proc.communicate()
        rc = 124
        err += b"\n<RUNNER: TIMEOUT>\n"
    return rc, out.decode("utf-8", "replace"), err.decode("utf-8", "replace")


def base_env():
    env = dict(os.environ)
    for k in ("LUA_INIT", "LUA_INIT_5_1", "LUA_PATH", "LUA_PATH_5_1",
              "LUA_CPATH", "LUA_CPATH_5_1"):
        env.pop(k, None)
    env["TZ"] = "UTC"
    return env


def build_modules(work, archives):
    vendor = os.path.join(work, "vendor")
    os.makedirs(vendor)
    dirs = {}
    for archive, dirname in ARCHIVE_TO_DIR.items():
        dest = os.path.join(vendor, dirname)
        os.makedirs(dest)
        subprocess.run(["tar", "-xzf", archives[archive],
                        "--strip-components=1", "-C", dest], check=True)
        dirs[dirname] = dest

    cjson = dirs["lua-cjson"]
    run_build(["make", "-C", cjson, "LUA_INCLUDE_DIR=" + headers],
              None, "lua-cjson")
    if not os.path.isfile(os.path.join(cjson, "cjson.so")):
        sys.exit("capi: lua-cjson build did not produce cjson.so")
    run_build(["perl", "genutf8.pl"], os.path.join(cjson, "tests"), "lua-cjson genutf8.pl")

    lpeg = dirs["lpeg"]
    run_build(["make", "-C", lpeg, "linux", "LUADIR=" + headers],
              None, "lpeg")
    if not os.path.isfile(os.path.join(lpeg, "lpeg.so")):
        sys.exit("capi: lpeg build did not produce lpeg.so")

    luasocket = dirs["luasocket"]
    run_build(["make", "-C", os.path.join(luasocket, "src"), "linux",
               "LUAINC_linux=" + headers, "DEBUG=DEBUG"],
              None, "luasocket")
    for f in ("socket-3.0.0.so", "mime-1.0.3.so", "unix.so", "serial.so"):
        if not os.path.isfile(os.path.join(luasocket, "src", f)):
            sys.exit("capi: luasocket build did not produce %s" % f)
    return dirs


def norm(text, bin_paths):
    for p in sorted(set(bin_paths), key=len, reverse=True):
        if p:
            text = text.replace(p, "<LUAJIT>")
    return re.sub(r"(done in )[0-9]+(?:\.[0-9]+)?s\b", r"\1<TIME>", text)


def test_failed(rc, out, err):
    if rc != 0:
        return True
    if "ERROR:" in out or "ERROR:" in err:
        return True
    if "Summary:" in out and "failed" in out:
        return True
    return False


def run_cjson(binpath, root, dirs):
    src = dirs["lua-cjson"]
    cwd = os.path.join(root, "cjson")
    shutil.copytree(os.path.join(src, "tests"), cwd)
    shutil.copytree(os.path.join(src, "lua", "cjson"), os.path.join(cwd, "cjson"))
    shutil.copy2(os.path.join(src, "cjson.so"), cwd)
    shutil.copy2(os.path.join(script_dir, "cjson-driver.lua"), cwd)
    env = base_env()
    env["LUA_PATH"] = "./?.lua;;"
    env["LUA_CPATH"] = "./?.so;;"
    return {"test.lua": run_limited([binpath, "-joff", "cjson-driver.lua"], cwd, env)}


def run_lpeg(binpath, root, dirs):
    src = dirs["lpeg"]
    cwd = os.path.join(root, "lpeg")
    os.makedirs(cwd)
    for f in ("test.lua", "re.lua", "lpeg.so"):
        shutil.copy2(os.path.join(src, f), cwd)
    env = base_env()
    env["LUA_PATH"] = "./?.lua;;"
    env["LUA_CPATH"] = "./?.so;;"
    return {"test.lua": run_limited([binpath, "-joff", "test.lua"], cwd, env)}


def luasocket_layout(binpath, root, dirs):
    src = dirs["luasocket"]
    mod = os.path.join(root, "luasocket-mod")
    sock = os.path.join(mod, "socket")
    mime = os.path.join(mod, "mime")
    os.makedirs(sock)
    os.makedirs(mime)
    for f in ("ltn12.lua", "socket.lua", "mime.lua"):
        shutil.copy2(os.path.join(src, "src", f), mod)
    for f in ("http.lua", "url.lua", "tp.lua", "ftp.lua", "headers.lua", "smtp.lua"):
        shutil.copy2(os.path.join(src, "src", f), sock)
    shutil.copy2(os.path.join(src, "src", "socket-3.0.0.so"), os.path.join(sock, "core.so"))
    shutil.copy2(os.path.join(src, "src", "mime-1.0.3.so"), os.path.join(mime, "core.so"))
    shutil.copy2(os.path.join(src, "src", "unix.so"), os.path.join(sock, "unix.so"))
    shutil.copy2(os.path.join(src, "src", "serial.so"), os.path.join(sock, "serial.so"))
    testdir = os.path.join(root, "luasocket-test")
    shutil.copytree(os.path.join(src, "test"), testdir)
    env = base_env()
    env["LUA_PATH"] = mod + "/?.lua;" + mod + "/?/init.lua;./?.lua;;"
    env["LUA_CPATH"] = mod + "/?.so;;"
    return testdir, env


def run_luasocket_test(binpath, cwd, env, name):
    if name != "testclnt.lua":
        return run_limited([binpath, "-joff", name], cwd, env)

    outpath = os.path.join(cwd, ".testsrvr.stdout")
    errpath = os.path.join(cwd, ".testsrvr.stderr")
    with open(outpath, "wb") as fout, open(errpath, "wb") as ferr:
        srv = subprocess.Popen(
            [binpath, "-joff", "testsrvr.lua"], cwd=cwd, env=env,
            stdin=subprocess.DEVNULL, stdout=fout, stderr=ferr,
            start_new_session=True,
        )
        ready = False
        try:
            deadline = time.time() + 10.0
            while time.time() < deadline:
                if srv.poll() is not None:
                    break
                try:
                    s = socket.create_connection(("localhost", 8383), timeout=0.2)
                    s.close()
                    ready = True
                    break
                except OSError:
                    time.sleep(0.05)
            if ready:
                time.sleep(0.1)
                res = run_limited([binpath, "-joff", name], cwd, env)
            else:
                res = (125, "", "testsrvr.lua did not become ready (rc=%s)\n" % srv.poll())
        finally:
            if srv.poll() is None:
                try:
                    os.killpg(os.getpgid(srv.pid), signal.SIGTERM)
                except OSError:
                    pass
                try:
                    srv.wait(timeout=2)
                except subprocess.TimeoutExpired:
                    try:
                        os.killpg(os.getpgid(srv.pid), signal.SIGKILL)
                    except OSError:
                        pass
                    srv.wait()
    try:
        os.unlink(outpath)
    except OSError:
        pass
    try:
        with open(errpath, "r", encoding="utf-8", errors="replace") as fp:
            srv_err = fp.read()
    except OSError:
        srv_err = ""
    try:
        os.unlink(errpath)
    except OSError:
        pass
    rc, out, err = res
    if srv_err:
        err += "\n--- testsrvr.lua stderr ---\n" + srv_err
    return rc, out, err


def run_luasocket(binpath, root, dirs):
    cwd, env = luasocket_layout(binpath, root, dirs)
    names = [
        "hello.lua",
        "testclnt.lua",
        "stufftest.lua",
        "excepttest.lua",
        "test_bind.lua",
        "test_getaddrinfo.lua",
        "ltn12test.lua",
        "mimetest.lua",
        "urltest.lua",
        "test_socket_error.lua",
    ]
    return {name: run_luasocket_test(binpath, cwd, env, name) for name in names}


def run_side(label, binpath, work, dirs):
    root = os.path.join(work, "runs", label)
    os.makedirs(root)
    return {
        "lua-cjson": run_cjson(binpath, root, dirs),
        "lpeg": run_lpeg(binpath, root, dirs),
        "luasocket": run_luasocket(binpath, root, dirs),
    }


def main():
    archives = fetch_archives()
    work = tempfile.mkdtemp(prefix="lj-capi.")
    try:
        dirs = build_modules(work, archives)
        sides = {
            "oracle": run_side("oracle", oracle, work, dirs),
            "candidate": run_side("candidate", candidate, work, dirs),
        }
    finally:
        shutil.rmtree(work, ignore_errors=True)

    any_diff = False
    for project in ("lua-cjson", "lpeg", "luasocket"):
        c = sides["candidate"][project]
        o = sides["oracle"][project]
        names = list(o.keys())
        same = []
        different = []
        fails_both = []
        oracle_fails = []
        for name in names:
            rc_c, out_c, err_c = c[name]
            rc_o, out_o, err_o = o[name]
            same_run = (rc_c == rc_o and
                        norm(out_c, (candidate,)) == norm(out_o, (oracle,)) and
                        norm(err_c, (candidate,)) == norm(err_o, (oracle,)))
            if test_failed(rc_o, out_o, err_o):
                oracle_fails.append(name)
            if same_run:
                same.append(name)
                if test_failed(rc_c, out_c, err_c):
                    fails_both.append(name)
            else:
                different.append((name, rc_c, out_c, err_c, rc_o, out_o, err_o))
        print("%s: tests=%d same=%d different=%d fails_in_both=%d" %
              (project, len(names), len(same), len(different), len(fails_both)))
        print("  different: %s" %
              (", ".join(d[0] for d in different) if different else "(none)"))
        print("  fails in both: %s" %
              (", ".join(fails_both) if fails_both else "(none)"))
        if oracle_fails:
            print("  oracle failures: %s" % ", ".join(oracle_fails))
        if different:
            any_diff = True
    sys.exit(1 if any_diff else 0)


main()
PY
