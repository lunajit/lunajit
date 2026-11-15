// lj — process entry: embedded images, globals, env configuration, the CLI.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"

extern const unsigned char LJ_IMG_JIT[];
extern const uint32_t LJ_IMG_JIT_LEN;
extern const unsigned char LJ_IMG_STDLIB[];
extern const uint32_t LJ_IMG_STDLIB_LEN;
extern const unsigned char LJ_IMG_COMPILER[];
extern const uint32_t LJ_IMG_COMPILER_LEN;
extern const unsigned char LJ_IMG_OPT[];
extern const uint32_t LJ_IMG_OPT_LEN;

static int loadingBundle, loadingOpt;

static uint8_t *readAll(FILE *f, size_t *outLen) {
    size_t cap = 1 << 16, len = 0;
    uint8_t *buf = malloc(cap);
    if (!buf) { fputs("lj: out of memory\n", stderr); exit(1); }
    for (;;) {
        if (len == cap) {
            cap *= 2;
            uint8_t *grown = realloc(buf, cap);
            if (!grown) { fputs("lj: out of memory\n", stderr); exit(1); }
            buf = grown;
        }
        size_t n = fread(buf + len, 1, cap - len, f);
        len += n;
        if (n == 0) break;
    }
    *outLen = len;
    return buf;
}

static int envInt(const char *name, int fallback) {
    const char *s = getenv(name);
    if (!s || !*s) return fallback;
    char *end;
    long v = strtol(s, &end, 10);
    if (end == s) return fallback;
    return (int)v;
}

// Run one image (or source through the embedded compiler).  Bootstrap images
// run before the stdlib's globals exist, so `paused` keeps their own hot loops
// from installing RBO mid-load.
static int runImage(const uint8_t *data, size_t size, const char *name,
                    Value *args, int nargs, Value *ret, int paused) {
    int savedTierPaused = G.tierPaused;
    if (paused) G.tierPaused = 1;
    Value bc = NIL;
    Value err = NIL;
    if (size < 4 || memcmp(data, "ljb4", 4) != 0) {
        Value src = newStr((const char *)data, (uint32_t)size);
        bc = toBytecode(src, str(name), &err);
        if (isNil(bc)) throwValue(err);
        Str *s = (Str *)asObj(bc);
        data = (const uint8_t *)s->data;
        size = s->len;
    }
    // Keep the compiled source image (a GC string) alive across readImage.
    volatile Value keepBc = bc;
    Proto *proto = readImage(data, size);
    tagProto(proto, name);
    Closure *cl = newClosure(proto);
    int n = call(obj(cl), args, nargs, ret, 1);
    (void)keepBc;
    G.tierPaused = savedTierPaused;
    return n;
}

void loadCompilerBundle(void) {
    if (!isNil(G.compilerFn) || loadingBundle) return;
    loadingBundle = 1;
    Value ret = NIL;
    runImage(LJ_IMG_COMPILER, (size_t)LJ_IMG_COMPILER_LEN, "<compiler>", NULL, 0, &ret, 1);
    if (!isNil(ret)) G.compilerFn = ret;
    loadingBundle = 0;
}

// First tier-up: build the native identity map, then run the opt bundle with
// the vm table as its argument.  The hook it installs via vm.onhot arms RBO.
// Runs inside tierUp's protected call, so a broken bundle disables tiering.
void loadOptBundle(void) {
    if (G.optState || loadingOpt) return;
    G.optState = 2;  // stay disabled unless the bundle installs a hook
    loadingOpt = 1;
    jmp_buf jb, *prev = G.errJmp;
    Value *savedTop = G.top;
    Frame *savedFrame = G.frame;
    int savedFrames = G.nframes, savedDepth = G.callDepth;
    size_t savedScratch = ljScratchDepth();
    Value savedErr = G.errValue;
    G.errValue = NIL;
    G.errJmp = &jb;
    int ok = 0;
    if (!setjmp(jb)) {
        Value ret = NIL;
        // The machine-code backend's modules live in their own image: tier 1
        // must not decode them, and tier 2 needs their preloads registered
        // before the opt bundle requires "lj.jit".
        if (LJ_JIT && G.tier >= 2)
            runImage(LJ_IMG_JIT, (size_t)LJ_IMG_JIT_LEN, "<jit>", NULL, 0, &ret, 1);
        runImage(LJ_IMG_OPT, (size_t)LJ_IMG_OPT_LEN, "<opt>", &G.vmTable, 1, &ret, 1);
        ok = 1;
    } else {
        G.errValue = NIL;
    }
    G.errJmp = prev;
    G.top = savedTop;
    G.frame = savedFrame;
    G.nframes = savedFrames;
    G.callDepth = savedDepth;
    ljScratchRestore(savedScratch);
    G.errValue = savedErr;
    loadingOpt = 0;
    if (ok && !isNil(G.optHook)) G.optState = 1;
}

int main(int argc, char **argv) {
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

    G.tier = envInt("LJ_TIER", 2);
    if (G.tier < 0) G.tier = 0;
    if (G.tier > 2) G.tier = 2;
    if (!LJ_JIT && G.tier > 1) G.tier = 1;  // no machine-code backend here
    G.hot = envInt("LJ_HOT", LJ_HOT_DEFAULT);
    if (G.hot < 1) G.hot = 1;
    G.hot2 = envInt("LJ_HOT2", LJ_HOT2_DEFAULT);
    if (G.hot2 < 1) G.hot2 = 1;
    G.jitLog = envInt("LJ_JITLOG", 0) != 0;

    gcInit(&argc);
    G.top = G.stack;
    G.globals = obj(newTable());
    G.nextFn = NIL;
    G.ipairsAux = NIL;
    G.compilerFn = NIL;
    G.errValue = NIL;
    G.vmTable = NIL;
    G.optHook = NIL;
    G.optLog = NIL;
    G.jitHook = NIL;
    G.optState = 0;
    G.feedback = 0;
    for (int i = 0; i < 10; i++) G.intrFns[i] = NIL;
    gcRoot(&G.globals);
    gcRoot(&G.nextFn);
    gcRoot(&G.ipairsAux);
    gcRoot(&G.compilerFn);
    gcRoot(&G.errValue);
    gcRoot(&G.vmTable);
    gcRoot(&G.optHook);
    gcRoot(&G.optLog);
    gcRoot(&G.jitHook);
    for (int i = 0; i < 10; i++) gcRoot(&G.intrFns[i]);

    Value prims = openLibs();
    gcRoot(&prims);

    // LJ_COMPAT is read exactly once, here, and handed to the stdlib chunk as
    // its second argument: `luajit` switches require("ffi") to the LuaJIT
    // front-end (src/stdlib/luajit/ffi.lua).  Nothing else reads the variable.
    const char *compat = getenv("LJ_COMPAT");
    Value stdlibArgs[2] = { prims, boo(compat && !strcmp(compat, "luajit")) };

    Value ret = NIL;
    G.tierPaused = 1;
    runImage(LJ_IMG_STDLIB, (size_t)LJ_IMG_STDLIB_LEN, "src/stdlib/init.lua",
            stdlibArgs, 2, &ret, 1);
    // Capture intrinsic identities from the freshly installed stdlib, before
    // user code can reassign any of them.
    ljBuildNatives(G.vmTable);
    G.tierPaused = 0;
    if (runImage(data, size, path, NULL, 0, &ret, 0) > 0) {
        writeValue(stdout, ret);
        putchar('\n');
    }
    free(data);
    gcShutdown();
    return 0;
}
