// lj — process entry: embedded images, globals, env configuration, the CLI.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"

extern const unsigned char LJ_IMG_STDLIB[];
extern const uint32_t LJ_IMG_STDLIB_LEN;
extern const unsigned char LJ_IMG_COMPILER[];
extern const uint32_t LJ_IMG_COMPILER_LEN;
extern const unsigned char LJ_IMG_TRACE[];
extern const uint32_t LJ_IMG_TRACE_LEN;

static int loadingBundle;
static int loadingTrace;

// Library images (stdlib, compiler, trace pipeline) run with recording
// paused: their own loops are not what the JIT is for, and the trace bundle
// must not be re-entered by its own loader.
static void jitPause(int on) {
    G.jitPaused = (uint8_t)(G.jitPaused + (on ? 1 : -1));
}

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

// Run one image (or source through the embedded compiler).
static int runImage(const uint8_t *data, size_t size, const char *name,
                    Value *args, int nargs, Value *ret) {
    Value bc = NIL;
    Value err = NIL;
    if (size < 4 || memcmp(data, "ljb4", 4) != 0) {
        // Compiling runs the embedded compiler: a library image like any
        // other, so its loops are not recorded.
        Value src = newStr((const char *)data, (uint32_t)size);
        jitPause(1);
        bc = toBytecode(src, str(name), &err);
        jitPause(0);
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
    return n;
}

void loadCompilerBundle(void) {
    if (!isNil(G.compilerFn) || loadingBundle) return;
    loadingBundle = 1;
    jitPause(1);
    Value ret = NIL;
    runImage(LJ_IMG_COMPILER, (size_t)LJ_IMG_COMPILER_LEN, "<compiler>", NULL, 0, &ret);
    if (!isNil(ret)) G.compilerFn = ret;
    jitPause(0);
    loadingBundle = 0;
}

// The trace pipeline (recorder, IR, optimizer, backend) is one more embedded
// bundle.  It is loaded on the first hot loop, only when LJ_JIT is on, and is
// handed a private `vm` table: the recorder never sees a global hook.
void loadTraceBundle(void) {
    if (!isNil(G.traceFn) || loadingTrace) return;
    loadingTrace = 1;
    Value vmt = traceVmTable();
    Value ret = NIL;
    jitPause(1);
    runImage(LJ_IMG_TRACE, (size_t)LJ_IMG_TRACE_LEN, "<trace>", &vmt, 1, &ret);
    jitPause(0);
    if (isKind(ret, O_TAB)) {
        Table *t = (Table *)asObj(ret);
        G.traceFn = ret;
        G.traceStart = tabGetRaw(t, str("start"));
        G.traceIns = tabGetRaw(t, str("ins"));
    }
    loadingTrace = 0;
}

static int envInt(const char *name, int def) {
    const char *s = getenv(name);
    if (!s || !*s) return def;
    return atoi(s);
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

    gcInit(&argc);
    G.hotloop = (uint16_t)envInt("LJ_HOTLOOP", 56);
    if (!G.hotloop) G.hotloop = 1;
    // Function-entry root traces are off by default: their entry is keyed by
    // closure and arity only, and the remaining bugs are documented in PLAN.
    G.hotcall = (uint16_t)envInt("LJ_HOTCALL", 0);
    G.jitOn = envInt("LJ_JIT", 1) != 0;
    G.jitlog = (uint8_t)envInt("LJ_JITLOG", 0);
    traceInit();
    G.top = G.stack;
    G.globals = obj(newTable());
    G.nextFn = NIL;
    G.ipairsAux = NIL;
    G.compilerFn = NIL;
    G.errValue = NIL;
    gcRoot(&G.globals);
    gcRoot(&G.nextFn);
    gcRoot(&G.ipairsAux);
    gcRoot(&G.compilerFn);
    gcRoot(&G.errValue);

    Value prims = openLibs();
    gcRoot(&prims);

    // LJ_COMPAT is read exactly once, here, and handed to the stdlib chunk as
    // its second argument: `luajit` switches require("ffi") to the LuaJIT
    // front-end (src/stdlib/luajit/ffi.lua).  Nothing else reads the variable.
    const char *compat = getenv("LJ_COMPAT");
    Value stdlibArgs[2] = { prims, boo(compat && !strcmp(compat, "luajit")) };

    Value ret = NIL;
    jitPause(1);
    runImage(LJ_IMG_STDLIB, (size_t)LJ_IMG_STDLIB_LEN, "src/stdlib/init.lua",
            stdlibArgs, 2, &ret);
    jitPause(0);
    if (runImage(data, size, path, NULL, 0, &ret) > 0) {
        writeValue(stdout, ret);
        putchar('\n');
    }
    free(data);
    gcShutdown();
    return 0;
}
