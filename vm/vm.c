// lj — bytecode interpreter, entry point.
//
// The VM is split into modules, each with its own header:
//
//   value.h    NaN-boxed Value representation and object layouts
//   gc         stop-the-world mark-sweep collector
//   error      longjmp-based error handling
//   strings    interned strings
//   tables     hash tables
//   cdata      ctypes and cdata for the ffi
//   bytecode   ljbc image reader and opcode numbering
//   convert    value conversions and type checks
//   meta       metamethods and indexing
//   interp     the register-machine dispatch loop
//   ffi        foreign function binding and the SysV call trampoline
//   natives    the C functions behind the stdlib
//
// This file keeps only process setup: read the input, start the runtime,
// run the stdlib, the embedded compiler, and the user's chunk.

// The startup trace below needs a monotonic clock: clock_gettime on POSIX,
// QueryPerformanceCounter on Windows.  The binary-mode switch keeps bytecode
// on stdin and program output on stdout byte-exact on Windows, where the
// default CRT mode would translate CRLF and stop at ^Z.
#if !defined(_WIN32)
#define _POSIX_C_SOURCE 199309L
#endif
#include <time.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#if defined(_WIN32)
#include <fcntl.h>
#include <io.h>
#include <windows.h>
// lj's value.h owns TRUE/FALSE (NaN-boxed booleans); windows.h's macro
// versions would rewrite them in every later header.
#undef TRUE
#undef FALSE
#endif

#include "bytecode.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "interp.h"
#include "natives.h"
#include "strings.h"
#include "tables.h"
#include "value.h"

// The embedded images: bytecode for the stdlib and compiler bundles, linked in
// by `just build` from the generated vm/target/images.c (see src/init.lua).
// Each carries an explicit u32 length.  A .ljbc on disk or in a string is read
// as it stands.
extern const unsigned char LJ_IMG_STDLIB[];
extern const uint32_t LJ_IMG_STDLIB_LEN;
extern const unsigned char LJ_IMG_COMPILER[];
extern const uint32_t LJ_IMG_COMPILER_LEN;

static uint8_t *readAll(FILE *f, size_t *outLen) {
    size_t cap = 1 << 16, len = 0;
    uint8_t *buf = malloc(cap);
    for (;;) {
        if (len == cap) { cap *= 2; buf = realloc(buf, cap); }
        if (!buf) fail("out of memory");
        size_t n = fread(buf + len, 1, cap - len, f);
        len += n;
        if (n == 0) break;
    }
    *outLen = len;
    return buf;
}

// Startup phases, for LJ_STARTUP=1.  Process startup is the one thing an
// embedding program cannot amortise, so it is worth being able to see.
static double nowUs(void) {
#if defined(_WIN32)
    static LARGE_INTEGER freq;
    LARGE_INTEGER now;
    if (!freq.QuadPart) QueryPerformanceFrequency(&freq);
    QueryPerformanceCounter(&now);
    return (double)now.QuadPart * 1e6 / (double)freq.QuadPart;
#else
    struct timespec ts;
    clock_gettime(CLOCK_MONOTONIC, &ts);
    return (double)ts.tv_sec * 1e6 + (double)ts.tv_nsec / 1e3;
#endif
}

static int startupTrace(void) {
    static int on = -1;
    if (on < 0) on = getenv("LJ_STARTUP") != NULL;
    return on;
}

// Loads an ljbc image — or source, compiled through the embedded compiler —
// and runs its chunk; returns how many values it returned.
// The stdlib is loaded during startup; the compiler is loaded on demand, on the
// first source chunk, and is not needed at all when the input is already
// bytecode -- which is what an embedding program has.  Each loader is
// idempotent and re-entrant-safe, because running a bundle can itself trip the
// trigger that asks for another one.
static int loadingBundle;
// >0 while an embedded bundle is being executed.  The bundles publish globals
// in order -- stdlib, then compiler -- and one that ran early would read a
// global the previous bundle has not defined yet.  While this is set the
// request is refused and the caller resets its counter, so it simply asks again
// later.
static int bundleDepth;

static int runEmbedded(const uint8_t *data, size_t size, const char *name,
                       Value *args, int nargs, Value *ret);

void loadCompilerBundle(void) {
    if (!isNil(compilerFn) || loadingBundle) return;
    loadingBundle = 1;
    Value ret = NIL;
    if (runEmbedded(LJ_IMG_COMPILER, (size_t)LJ_IMG_COMPILER_LEN, "<compiler>", NULL, 0, &ret) > 0)
        compilerFn = ret;
    loadingBundle = 0;
}

static int runImage(const uint8_t *data, size_t size, const char *name, Value *args, int nargs, Value *ret) {
    Value bc = NIL;
    if (size < 4 || (memcmp(data, "ljb2", 4) && memcmp(data, "ljb3", 4))) {
        Value err = NIL;
        loadCompilerBundle();
        bc = toBytecode(newStr((const char *)data, (uint32_t)size), str("=(command line)"), &err);
        if (isNil(bc)) throwValue(err);
        Str *b = asObj(bc);
        data = (const uint8_t *)b->data;
        size = b->len;
    }
    // Rooted across readImage: `data` is an interior pointer into `bc`, which
    // the conservative C-stack scan cannot recognise, and reading a compiled
    // image allocates (and so may collect) before the proto exists.  Without
    // this the image bytes are freed mid-read and a valid chunk fails as a
    // truncated image -- LJ_GC_STRESS found exactly that on `print(1)`.
    if (isObj(bc)) gcPushRoot(asObj(bc));
    Proto *proto = readImage(data, size);
    if (isObj(bc)) gcPopRoot();
    Closure *cl = newClosure(proto);
    tagProto(proto, name);
    return run(cl, args, nargs, ret, 1);
}

// Runs one of the embedded images.  Nothing keeps a pointer into the bytes —
// readProto copies the code, the upvalue list, and every string constant — so
// the image can stay in read-only storage.
static int runEmbedded(const uint8_t *data, size_t size, const char *name,
                       Value *args, int nargs, Value *ret) {
    double t = nowUs();
    bundleDepth++;
    int n = runImage(data, size, name, args, nargs, ret);
    bundleDepth--;
    if (startupTrace()) fprintf(stderr, "startup   %-12s %8.1f us run (%zu bytes)\n", name, nowUs() - t, size);
    return n;
}

static void mark(const char *what, double *last) {
    if (!startupTrace()) return;
    double t = nowUs();
    fprintf(stderr, "startup %-14s %8.1f us\n", what, t - *last);
    *last = t;
}

int main(int argc, char **argv) {
#if defined(_WIN32)
    // The CLI protocol is bytes, not text: - reads a bytecode image from stdin
    // and print() output is compared byte-for-byte by the test harness.
    _setmode(_fileno(stdin), _O_BINARY);
    _setmode(_fileno(stdout), _O_BINARY);
    _setmode(_fileno(stderr), _O_BINARY);
#endif
    double t0 = nowUs(), tPhase = t0;
    const char *path = argc > 1 ? argv[1] : "-";
    size_t size;
    uint8_t *data;
    if (!strcmp(path, "-")) {
        data = readAll(stdin, &size);
    } else {
        FILE *f = fopen(path, "rb");
        if (!f) { perror(path); return 1; }
        data = readAll(f, &size);
        fclose(f);
    }

    gcInit(&argc);
    globals = obj(newTable());
    gcRoot(&globals);
    gcRoot(&errValue);
    Value prims = openLibs();
    // Rooted until the stdlib chunk's frame owns it: decoding that image
    // allocates, and `prims` is otherwise only a C local.
    gcRoot(&prims);
    mark("openLibs", &tPhase);

    Value ret = NIL;
    gcRoot(&compilerFn);
    // LJ_COMPAT is read exactly once, here, and handed to the stdlib chunk as
    // its second argument: `luajit` switches require("ffi") to the LuaJIT
    // front-end (src/stdlib/luajit/ffi.lua).  Nothing else reads the variable.
    const char *compat = getenv("LJ_COMPAT");
    Value stdlibArgs[2] = { prims, boo(compat && !strcmp(compat, "luajit")) };
    runEmbedded(LJ_IMG_STDLIB, (size_t)LJ_IMG_STDLIB_LEN, "src/stdlib/init.lua",
                stdlibArgs, 2, &ret);
    mark("stdlib", &tPhase);
    if (runImage(data, size, path, NULL, 0, &ret) > 0) {
        writeValue(stdout, ret);
        putchar('\n');
    }
    mark("chunk", &tPhase);
    mark("TOTAL", &t0);
    free(data);
    gcShutdown();
    return 0;
}
