"""Differential run of generated programs: see run.sh for usage."""
import argparse
import concurrent.futures
import hashlib
import os
import re
import resource
import shutil
import signal
import subprocess
import sys
import tempfile
import time

HERE = os.path.dirname(os.path.realpath(__file__))
ORACLE = os.path.join(HERE, "..", "oracle-nojit", "src", "luajit")
TIMEOUT = 10
ADDRESS = re.compile(rb"0x[0-9a-fA-F]+")
ENV = {k: v for k, v in os.environ.items() if k not in ("LUA_INIT", "LUA_PATH", "LUA_CPATH")}


PRELOAD_C = r'''#define _GNU_SOURCE
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>
#include <sys/syscall.h>
#include <unistd.h>

static const char *hashseed(void)
{
  const char *s = getenv("FUZZ_HASHSEED");
  return s && *s ? s : NULL;
}

static void fill_seed_bytes(unsigned char *buf, size_t len)
{
  uint64_t x = strtoull(hashseed(), NULL, 0);
  size_t i = 0;
  while (i < len) {
    x += UINT64_C(0x9e3779b97f4a7c15);
    uint64_t z = x;
    z = (z ^ (z >> 30)) * UINT64_C(0xbf58476d1ce4e5b9);
    z = (z ^ (z >> 27)) * UINT64_C(0x94d049bb133111eb);
    z ^= z >> 31;
    for (int j = 0; j < 8 && i < len; j++, i++)
      buf[i] = (unsigned char)(z >> (8 * j));
  }
}

static long (*real_syscall_fn)(long, ...);

static long call_real_syscall(long number, long a1, long a2, long a3,
                              long a4, long a5, long a6)
{
  if (!real_syscall_fn)
    real_syscall_fn = (long (*)(long, ...))dlsym(RTLD_NEXT, "syscall");
  if (!real_syscall_fn) {
    errno = ENOSYS;
    return -1;
  }
  return real_syscall_fn(number, a1, a2, a3, a4, a5, a6);
}

long syscall(long number, ...)
{
  va_list ap;
  va_start(ap, number);
#ifdef SYS_getrandom
  if (number == SYS_getrandom && hashseed()) {
    long a1 = va_arg(ap, long), a2 = va_arg(ap, long);
    (void)va_arg(ap, long);
    va_end(ap);
    size_t len = (size_t)a2;
    if (len && a1)
      fill_seed_bytes((unsigned char *)(uintptr_t)a1, len);
    return (long)len;
  }
#endif
  long a1 = va_arg(ap, long), a2 = va_arg(ap, long), a3 = va_arg(ap, long);
  long a4 = va_arg(ap, long), a5 = va_arg(ap, long), a6 = va_arg(ap, long);
  va_end(ap);
  return call_real_syscall(number, a1, a2, a3, a4, a5, a6);
}

static ssize_t (*real_getrandom_fn)(void *, size_t, unsigned int);

ssize_t getrandom(void *buf, size_t len, unsigned int flags)
{
  if (hashseed()) {
    if (len)
      fill_seed_bytes((unsigned char *)buf, len);
    return (ssize_t)len;
  }
  if (!real_getrandom_fn)
    real_getrandom_fn = (ssize_t (*)(void *, size_t, unsigned int))
      dlsym(RTLD_NEXT, "getrandom");
  if (!real_getrandom_fn) {
    errno = ENOSYS;
    return -1;
  }
  return real_getrandom_fn(buf, len, flags);
}

static int (*real_getentropy_fn)(void *, size_t);

int getentropy(void *buf, size_t len)
{
  if (hashseed()) {
    if (len > 256) {
      errno = EIO;
      return -1;
    }
    if (len)
      fill_seed_bytes((unsigned char *)buf, len);
    return 0;
  }
  if (!real_getentropy_fn)
    real_getentropy_fn = (int (*)(void *, size_t))dlsym(RTLD_NEXT, "getentropy");
  if (!real_getentropy_fn) {
    errno = ENOSYS;
    return -1;
  }
  return real_getentropy_fn(buf, len);
}

static int make_urandom_fd(int flags)
{
  unsigned char buf[4096];
  fill_seed_bytes(buf, sizeof(buf));
  int fd = memfd_create("fuzz-urandom", MFD_CLOEXEC);
  if (fd >= 0) {
    size_t off = 0;
    while (off < sizeof(buf)) {
      ssize_t n = write(fd, buf + off, sizeof(buf) - off);
      if (n <= 0) {
        close(fd);
        return -1;
      }
      off += (size_t)n;
    }
    if (lseek(fd, 0, SEEK_SET) < 0) {
      close(fd);
      return -1;
    }
    return fd;
  }
  int p[2];
  if (pipe2(p, O_CLOEXEC) == 0) {
    ssize_t n = write(p[1], buf, sizeof(buf));
    close(p[1]);
    if (n == (ssize_t)sizeof(buf))
      return p[0];
    close(p[0]);
  }
  (void)flags;
  errno = EMFILE;
  return -1;
}

static int open_impl(const char *pathname, int flags, mode_t mode, int has_mode,
                     const char *sym)
{
  if (hashseed() && strcmp(pathname, "/dev/urandom") == 0)
    return make_urandom_fd(flags);
  static int (*open_fn)(const char *, int, ...);
  static int (*open64_fn)(const char *, int, ...);
  if (sym[4] == '6') {
    if (!open64_fn)
      open64_fn = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, "open64");
    if (!open64_fn) {
      errno = ENOSYS;
      return -1;
    }
    return has_mode ? open64_fn(pathname, flags, mode) : open64_fn(pathname, flags);
  }
  if (!open_fn)
    open_fn = (int (*)(const char *, int, ...))dlsym(RTLD_NEXT, "open");
  if (!open_fn) {
    errno = ENOSYS;
    return -1;
  }
  return has_mode ? open_fn(pathname, flags, mode) : open_fn(pathname, flags);
}

int open(const char *pathname, int flags, ...)
{
  mode_t mode = 0;
  int has_mode = (flags & O_CREAT) != 0;
#ifdef O_TMPFILE
  if ((flags & O_TMPFILE) == O_TMPFILE)
    has_mode = 1;
#endif
  if (has_mode) {
    va_list ap;
    va_start(ap, flags);
    mode = (mode_t)va_arg(ap, int);
    va_end(ap);
  }
  return open_impl(pathname, flags, mode, has_mode, "open");
}

int open64(const char *pathname, int flags, ...)
{
  mode_t mode = 0;
  int has_mode = (flags & O_CREAT) != 0;
#ifdef O_TMPFILE
  if ((flags & O_TMPFILE) == O_TMPFILE)
    has_mode = 1;
#endif
  if (has_mode) {
    va_list ap;
    va_start(ap, flags);
    mode = (mode_t)va_arg(ap, int);
    va_end(ap);
  }
  return open_impl(pathname, flags, mode, has_mode, "open64");
}
'''


# The same for a wasm32 build, which runs under Node.js. Its executable is a
# script, so it also needs the right program name.
PRELOAD_JS = r"""
process.argv[1] = 'luajit';
const seed = process.env.FUZZ_HASHSEED;
if (seed) {
  const M = (1n << 64n) - 1n;
  crypto.getRandomValues = (view) => {
    const b = new Uint8Array(view.buffer, view.byteOffset, view.byteLength);
    let x = BigInt(seed);
    for (let i = 0; i < b.length; ) {
      let z = x = (x + 0x9e3779b97f4a7c15n) & M;
      z = ((z ^ (z >> 30n)) * 0xbf58476d1ce4e5b9n) & M;
      z = ((z ^ (z >> 27n)) * 0x94d049bb133111ebn) & M;
      z ^= z >> 31n;
      for (let j = 0; j < 8 && i < b.length; j++, i++, z >>= 8n) b[i] = Number(z & 255n);
    }
    return view;
  };
}
"""


def is_script(binary):
    with open(binary, "rb") as f:
        return f.read(2) == b"#!"


def build_preload():
  directory = tempfile.mkdtemp(prefix="fuzz-preload.", dir="/tmp")
  src = os.path.join(directory, "seed.c")
  so = os.path.join(directory, "seed.so")
  with open(src, "w") as f:
    f.write(PRELOAD_C)
  with open(os.path.join(directory, "seed.js"), "w") as f:
    f.write(PRELOAD_JS)
  cc = os.environ.get("CC", "cc").split()
  try:
    p = subprocess.run(cc + ["-shared", "-fPIC", "-O2", "-o", so, src, "-ldl"],
                       stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
  except OSError as e:
    shutil.rmtree(directory, ignore_errors=True)
    sys.exit("run.sh: cannot build preload library: %s" % e)
  if p.returncode != 0:
    shutil.rmtree(directory, ignore_errors=True)
    sys.exit("run.sh: cannot build preload library:\n" + p.stdout)
  return directory, so


# Recursion through C functions such as string.gsub with a callback overflows the
# usual 8 MB C stack before LuaJIT's own limit applies, even in the oracle.
resource.setrlimit(resource.RLIMIT_STACK, (512 << 20, resource.getrlimit(resource.RLIMIT_STACK)[1]))


def run(binary, program, cwd, seed, preload, pin_hash):
    """Exit code (negative for a signal, 124 for a timeout), stdout, stderr."""
    env = ENV
    if is_script(binary):
        env = dict(ENV, NODE_OPTIONS="--require=" + os.path.join(os.path.dirname(preload), "seed.js"))
        if pin_hash:
            env["FUZZ_HASHSEED"] = str(seed)
    elif pin_hash:
        env = dict(ENV)
        old_preload = env.get("LD_PRELOAD")
        env["LD_PRELOAD"] = preload + (":" + old_preload if old_preload else "")
        env["FUZZ_HASHSEED"] = str(seed)
    # Both binaries get the same argv[0], because error messages contain it.
    p = subprocess.Popen(["luajit", "-joff", program], executable=binary, cwd=cwd, env=env,
                         stdin=subprocess.DEVNULL, stdout=subprocess.PIPE, stderr=subprocess.PIPE,
                         start_new_session=True)
    try:
        out, err = p.communicate(timeout=TIMEOUT)
        rc = p.returncode
    except subprocess.TimeoutExpired:
        os.killpg(p.pid, signal.SIGKILL)
        out, err = p.communicate()
        rc = 124
    return rc, out, ADDRESS.sub(b"ADDR", err)


def generate(gen, first, count, cwd):
    if os.path.basename(gen) == "gen.lua":
        subprocess.run([ORACLE, "-joff", gen, str(first), str(count), cwd], env=ENV, check=True)
    else:
        for seed in range(first, first + count):
            with open("%s/%d.lua" % (cwd, seed), "wb") as f:
                subprocess.run([ORACLE, "-joff", gen, str(seed)], env=ENV, check=True, stdout=f)


def digest(result):
    return hashlib.sha1(repr(result).encode()).hexdigest()


def chunk(gen, candidate, first, count, faildir, cache, preload, pin_hash):
    """Returns (programs, uncaught errors, oracle timeouts, failures)."""
    cwd = tempfile.mkdtemp(prefix="fuzz-work.", dir="/dev/shm" if os.path.isdir("/dev/shm") else None)
    fails, errors, slow = [], 0, 0
    try:
        generate(gen, first, count, cwd)
        cachefile = cache and "%s/%d-%d" % (cache, first, count)
        known, new = {}, []
        if cachefile and os.path.exists(cachefile):
            with open(cachefile) as f:
                known = dict(line.split() for line in f)
        for seed in range(first, first + count):
            name = "%d.lua" % seed
            if known:
                ref = None
                want = known[str(seed)]
            else:
                ref = run(ORACLE, name, cwd, seed, preload, pin_hash)
                errors += ref[0] != 0
                slow += ref[0] == 124
                want = digest(ref)
                new.append("%d %s\n" % (seed, want))
            got = run(candidate, name, cwd, seed, preload, pin_hash)
            # A crash or timeout counts even if both binaries do it.
            if digest(got) == want and got[0] >= 0 and got[0] != 124:
                continue
            if ref is None:
                ref = run(ORACLE, name, cwd, seed, preload, pin_hash)
            what = "exit %d/%d" % (ref[0], got[0]) if ref[0] != got[0] else "stdout" if ref[1] != got[1] else "stderr"
            path = "%s/fail-%d.lua" % (faildir, seed)
            os.makedirs(faildir, exist_ok=True)  # Someone may have cleaned /tmp.
            shutil.copyfile("%s/%s" % (cwd, name), path)
            fails.append((seed, path, what))
        if cachefile and not known:
            with open(cachefile + ".tmp", "w") as f:
                f.writelines(new)
            os.rename(cachefile + ".tmp", cachefile)
    finally:
        shutil.rmtree(cwd, ignore_errors=True)
    return count, errors, slow, fails


def main():
    p = argparse.ArgumentParser(prog="run.sh")
    p.add_argument("candidate")
    p.add_argument("count", nargs="?", type=int, default=2000)
    p.add_argument("first", nargs="?", type=int, default=1)
    p.add_argument("-g", "--generator", default="gen", choices=["gen", "templates"])
    p.add_argument("-j", "--jobs", type=int, default=8)
    p.add_argument("-c", "--cache", help="directory to keep the oracle's results in")
    p.add_argument("-q", "--quiet", action="store_true", help="only print the summary")
    p.add_argument("--random-hash", action="store_true",
                   help="do not pin LuaJIT's string hash seed")
    a = p.parse_args()
    candidate = os.path.realpath(a.candidate)
    for b in (candidate, ORACLE):
        if not os.access(b, os.X_OK):
            sys.exit("run.sh: not executable: " + b)
    gen = os.path.join(HERE, a.generator + ".lua")
    if a.cache:  # Results are only valid for one version of the generator.
        with open(gen, "rb") as f:
            a.cache = os.path.join(a.cache, hashlib.sha1(f.read()).hexdigest()[:12])
        os.makedirs(a.cache, exist_ok=True)
    preload_dir, preload = build_preload()
    pin_hash = not a.random_hash
    faildir = tempfile.mkdtemp(prefix="fuzz-fail.", dir="/tmp")
    start, step = time.time(), 50
    fails, errors, slow = [], 0, 0
    try:
        with concurrent.futures.ProcessPoolExecutor(a.jobs) as pool:
            jobs = [pool.submit(chunk, gen, candidate, s, min(step, a.first + a.count - s),
                                faildir, a.cache, preload, pin_hash)
                    for s in range(a.first, a.first + a.count, step)]
            for job in jobs:
                _, e, t, f = job.result()
                errors += e
                slow += t
                fails += f
                for seed, path, what in f:
                    if not a.quiet:
                        print("FAIL %s (%s)" % (path, what), flush=True)
        seconds = time.time() - start
        print("%d programs, %d differ, %.0f programs/s" % (a.count, len(fails), a.count / seconds))
        if not a.cache:
            print("%.1f%% end with an error, %d time out" % (errors * 100.0 / a.count, slow))
        if fails:
            print("first at program %d; failing programs are in %s" % (fails[0][0] - a.first + 1, faildir))
            sys.exit(1)
        shutil.rmtree(faildir, ignore_errors=True)
    finally:
        shutil.rmtree(preload_dir, ignore_errors=True)


if __name__ == "__main__":
    main()
