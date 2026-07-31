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

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "interp.h"
#include "natives.h"
#include "strings.h"
#include "tables.h"
#include "value.h"

#include "stdlib.h"    // generated from src/stdlib/init.lua by `just build`
#include "compiler.h"  // generated from the src/compiler bundle by `just build`
#include "jit.h"       // generated from the src/jit bundle by `just build`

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

// Loads an ljbc image — or source, compiled through the embedded compiler —
// and runs its chunk; returns how many values it returned.
static int runImage(const uint8_t *data, size_t size, const char *name, Value *args, int nargs, Value *ret) {
    Value bc = NIL;
    if (size < 4 || memcmp(data, "ljbc", 4)) {
        Value err = NIL;
        bc = toBytecode(newStr((const char *)data, (uint32_t)size), str("=(command line)"), &err);
        if (isNil(bc)) throwValue(err);
        Str *b = asObj(bc);
        data = (const uint8_t *)b->data;
        size = b->len;
    }
    Reader r = { data + 4, data + size };
    Closure *cl = gcAlloc(sizeof(Closure), O_CLO);
    cl->proto = readProto(&r);
    tagProto(cl->proto, name);
    cl->upvals = NULL;
    cl->jit = NIL;
    cl->calls = 0;
    cl->region = NIL;
    cl->regionPc = -1;
    return run(cl, args, nargs, ret, 1);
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
    globals = obj(newTable());
    gcRoot(&globals);
    gcRoot(&errValue);
    Value prims = openLibs();

    Value ret = NIL;
    gcRoot(&compilerFn);
    runImage(STDLIB, sizeof STDLIB, "src/stdlib/init.lua", &prims, 1, &ret);
    if (runImage(COMPILER, sizeof COMPILER, "<compiler>", NULL, 0, &ret) > 0)
        compilerFn = ret;
    runImage(JIT, sizeof JIT, "<jit>", NULL, 0, &ret);   // publishes the `jit` global

    if (runImage(data, size, path, NULL, 0, &ret) > 0) {
        writeValue(stdout, ret);
        putchar('\n');
    }
    free(data);
    gcShutdown();
    return 0;
}
