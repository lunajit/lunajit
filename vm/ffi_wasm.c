// lj — ffi backend for wasm32 (WASI/web): a static import registry.
//
// There is no dlopen and no arbitrary host address to call: wasm function
// pointers are table indices and every imported symbol has a fixed wasm
// signature.  So instead of one generic trampoline this backend binds a name
// to an entry in a curated table (PLAN.md §6.2, §15.6) and dispatches on that
// entry's id.  The entries are wrappers with exactly the Lua-visible signature
// from src/stdlib/ffi.lua: a size_t or pointer parameter stays 64 bits on the
// Lua side and is narrowed to the wasm32 value inside the wrapper, which also
// range-checks it.  That keeps the signature contract identical on every
// target instead of quietly re-typing libc for wasm32.
//
// A call never crosses a host frame: the wrappers are compiled into this
// module, so an error raised by fail() still longjmps inside the instance.

#define _GNU_SOURCE 1

#include <ctype.h>
#include <math.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>
#include <unistd.h>

#include "cdata.h"
#include "error.h"
#include "ffi.h"
#include "platform.h"

#if !LJ_HAS_FFI
#error "vm/ffi_wasm.c is not part of a build without FFI (LJ_HAS_FFI=0)"
#endif
#if !LJ_ARCH_WASM32
#error "vm/ffi_wasm.c is only for wasm32 targets"
#endif
#if LJ_HAS_DLOPEN
#error "vm/ffi_wasm.c must not be built with dlopen"
#endif

enum {
    W_FLOOR, W_CEIL, W_SQRT, W_SIN, W_COS, W_TAN, W_EXP, W_LOG, W_ATAN,
    W_RAND, W_FMOD, W_SRAND,
    W_CLOCK, W_TIME, W_EXIT, W_GETENV, W_REMOVE, W_RENAME, W_STRLEN,
    W_FOPEN, W_FDOPEN, W_FCLOSE, W_FREAD, W_FWRITE, W_FSEEK, W_FTELL,
    W_FFLUSH, W_FGETC, W_UNGETC, W_GETLINE, W_SETVBUF,
    W_MALLOC, W_REALLOC, W_FREE, W_MEMCPY, W_MEMMEM,
    // The rest of the curated allowlist, beyond what the stdlib binds eagerly.
    W_ABS, W_TOUPPER, W_TOLOWER, W_STRCMP, W_STRNCMP, W_POW,
    W_MEMSET, W_MEMMOVE, W_MEMCMP, W_ISATTY
};

typedef struct {
    const char *name;
    uint8_t ret, nargs;
    uint8_t args[4];
    uint8_t id;
} WasmSym;

#define S0(lname, id, ret) { lname, ret, 0, { 0 }, W_##id }
#define S(lname, id, ret, ...) \
    { lname, ret, (uint8_t)(sizeof((uint8_t[]){ __VA_ARGS__ })), \
      { __VA_ARGS__ }, W_##id }

// The curated subset.  Every entry's signature is the one src/stdlib/ffi.lua
// declares; ffiBindSig rejects a mismatched declaration at bind time instead
// of calling through a wrong signature at run time.
static const WasmSym SYMBOLS[] = {
    S("floor", FLOOR,  F_DOUBLE, F_DOUBLE),
    S("ceil", CEIL,   F_DOUBLE, F_DOUBLE),
    S("sqrt", SQRT,   F_DOUBLE, F_DOUBLE),
    S("sin", SIN,    F_DOUBLE, F_DOUBLE),
    S("cos", COS,    F_DOUBLE, F_DOUBLE),
    S("tan", TAN,    F_DOUBLE, F_DOUBLE),
    S("exp", EXP,    F_DOUBLE, F_DOUBLE),
    S("log", LOG,    F_DOUBLE, F_DOUBLE),
    S("atan", ATAN,   F_DOUBLE, F_DOUBLE),
    S0("rand", RAND,   F_INT),
    S("fmod", FMOD,   F_DOUBLE, F_DOUBLE, F_DOUBLE),
    S("srand", SRAND,  F_VOID, F_INT),
    S0("clock", CLOCK,  F_I64),
    S("time", TIME,   F_I64, F_PTR),
    S("exit", EXIT,   F_VOID, F_INT),
    S("getenv", GETENV, F_STR, F_STR),
    S("remove", REMOVE, F_INT, F_STR),
    S("rename", RENAME, F_INT, F_STR, F_STR),
    S("strlen", STRLEN, F_U64, F_STR),
    S("fopen", FOPEN,  F_PTR, F_STR, F_STR),
    S("fdopen", FDOPEN, F_PTR, F_INT, F_STR),
    S("fclose", FCLOSE, F_INT, F_PTR),
    S("fread", FREAD,  F_U64, F_PTR, F_U64, F_U64, F_PTR),
    S("fwrite", FWRITE, F_U64, F_PTR, F_U64, F_U64, F_PTR),
    S("fseek", FSEEK,  F_INT, F_PTR, F_I64, F_INT),
    S("ftell", FTELL,  F_I64, F_PTR),
    S("fflush", FFLUSH, F_INT, F_PTR),
    S("fgetc", FGETC,  F_INT, F_PTR),
    S("ungetc", UNGETC, F_INT, F_INT, F_PTR),
    S("getline", GETLINE, F_I64, F_PTR, F_PTR, F_PTR),
    S("setvbuf", SETVBUF, F_INT, F_PTR, F_PTR, F_INT, F_U64),
    S("malloc", MALLOC, F_PTR, F_U64),
    S("realloc", REALLOC, F_PTR, F_PTR, F_U64),
    S("free", FREE,   F_VOID, F_PTR),
    S("memcpy", MEMCPY, F_PTR, F_PTR, F_PTR, F_U64),
    S("memmem", MEMMEM, F_PTR, F_PTR, F_U64, F_PTR, F_U64),
    S("abs", ABS,    F_INT, F_INT),
    S("toupper", TOUPPER, F_INT, F_INT),
    S("tolower", TOLOWER, F_INT, F_INT),
    S("strcmp", STRCMP, F_INT, F_STR, F_STR),
    S("strncmp", STRNCMP, F_INT, F_STR, F_STR, F_U64),
    S("pow", POW,    F_DOUBLE, F_DOUBLE, F_DOUBLE),
    S("memset", MEMSET, F_PTR, F_PTR, F_INT, F_U64),
    S("memmove", MEMMOVE, F_PTR, F_PTR, F_PTR, F_U64),
    S("memcmp", MEMCMP, F_INT, F_PTR, F_PTR, F_U64),
    S("isatty", ISATTY, F_BOOL, F_INT),
};

#undef S

#define NSYMS ((int)(sizeof SYMBOLS / sizeof *SYMBOLS))


// Handles are namespace tags, not loaded objects.  "c", "m", and the WASI
// import module names all resolve against the same curated table; anything
// else is a deterministic bind-time error (PLAN.md §6.2).
enum { NS_C, NS_M, NS_ENV, NS_WASI };

static const struct { const char *name; int ns; } NAMESPACES[] = {
    { "c", NS_C },
    { "m", NS_M },
    { "libc", NS_C },
    { "libm", NS_M },
    { "env", NS_ENV },
    { "wasi_snapshot_preview1", NS_WASI },
};

static const WasmSym *findSym(const char *name) {
    for (int i = 0; i < NSYMS; i++)
        if (!strcmp(SYMBOLS[i].name, name)) return &SYMBOLS[i];
    return NULL;
}

// The canonical loader hook, implemented against the static registry.  The
// handle is the namespace id plus one, so 0 is never a valid handle.  An
// unknown library fails here with the wasm-specific reason instead of the
// core's generic "cannot open" message (the core accepts a backend fail()).
int ffiPlatformOpen(const char *name, void **handle) {
    int ns = -1;
    if (!name) {
        ns = NS_C;
    } else {
        for (int i = 0; i < (int)(sizeof NAMESPACES / sizeof *NAMESPACES); i++)
            if (!strcmp(name, NAMESPACES[i].name)) { ns = NAMESPACES[i].ns; break; }
    }
    if (ns < 0) {
        char msg[200];
        snprintf(msg, sizeof msg,
                 "ffi: library '%s' is not available on wasm (static registry: c, m, env, wasi_snapshot_preview1)",
                 name);
        fail(msg);
    }
    *handle = (void *)(uintptr_t)(ns + 1);
    return 0;
}

// A wasm symbol is a registry entry, never a host address, so it is as safe to
// carry as any other linear-memory pointer.  The declared signature must match
// the registry's exactly: a mismatched ffi.fn would call the wrapper through
// the wrong ABI, and the wrapper's narrowing checks would be meaningless.
void *ffiPlatformSym(void *handle, const char *name,
                     const uint8_t *sig, int nargs) {
    (void)handle;   // one registry; the namespace only gates which names are offered
    const WasmSym *sym = findSym(name);
    if (!sym) {
        char msg[200];
        snprintf(msg, sizeof msg, "ffi: symbol '%s' is not in the wasm import registry", name);
        fail(msg);
    }
    if (sym->ret != sig[0] || sym->nargs != nargs ||
        (nargs > 0 && memcmp(sym->args, sig + 1, (size_t)nargs) != 0)) {
        char msg[300];
        snprintf(msg, sizeof msg,
                 "ffi: '%s' is declared with a different signature than the wasm registry provides "
                 "(%d args, return %d)", name, sym->nargs, sym->ret);
        fail(msg);
    }
    return (void *)sym;
}

// --- narrowing helpers ------------------------------------------------------

static size_t argSize(uint64_t v, const char *what) {
    if (v > 0xFFFFFFFFu) {
        char msg[160];
        snprintf(msg, sizeof msg, "ffi: %s does not fit wasm32 size_t", what);
        fail(msg);
    }
    return (size_t)v;
}

static void *argPtr(uint64_t v) {
    if (v > 0xFFFFFFFFu)
        fail("ffi: pointer is outside the wasm32 linear-memory address space");
    return (void *)(uintptr_t)v;
}

static double bitsNum(uint64_t bits) { double d; memcpy(&d, &bits, 8); return d; }

static uint64_t retPtr(const void *p) { return (uint64_t)(uintptr_t)p; }
static uint64_t retI32(int32_t v) { return (uint64_t)(uint32_t)v; }
static uint64_t retI64(int64_t v) { return (uint64_t)v; }
static uint64_t retD(double d) { uint64_t bits; memcpy(&bits, &d, 8); return bits; }
static uint64_t retU64(uint64_t v) { return v; }

// The ABI unit entry point: dispatch one curated wrapper.  The positional
// CallArgs is re-split into the integer and FP classes the wrappers read; every
// registry signature is single-class or keeps class order, and ffiPlatformSym
// has already checked it against this entry.
void ffiCallWasm(void *fn, CallArgs *a) {
    const WasmSym *sym = (const WasmSym *)fn;
    uint64_t iargs[8] = { 0 };
    uint64_t dargs[8] = { 0 };
    long nd;
    ffiSplitArgs(a, 8, 8, iargs, dargs, &nd);
    (void)nd;

    // Each parameter class pulls from its own slot array, in source order.
    const uint64_t *I = iargs;
    const uint64_t *D = dargs;
    uint64_t *out = a->out;

    switch (sym->id) {
    case W_FLOOR:  out[1] = retD(floor(bitsNum(D[0]))); break;
    case W_CEIL:   out[1] = retD(ceil(bitsNum(D[0]))); break;
    case W_SQRT:   out[1] = retD(sqrt(bitsNum(D[0]))); break;
    case W_SIN:    out[1] = retD(sin(bitsNum(D[0]))); break;
    case W_COS:    out[1] = retD(cos(bitsNum(D[0]))); break;
    case W_TAN:    out[1] = retD(tan(bitsNum(D[0]))); break;
    case W_EXP:    out[1] = retD(exp(bitsNum(D[0]))); break;
    case W_LOG:    out[1] = retD(log(bitsNum(D[0]))); break;
    case W_ATAN:   out[1] = retD(atan(bitsNum(D[0]))); break;
    case W_RAND:   out[0] = retI32(rand()); break;
    case W_FMOD:   out[1] = retD(fmod(bitsNum(D[0]), bitsNum(D[1]))); break;
    case W_SRAND:  srand((unsigned)(uint32_t)I[0]); break;
    case W_CLOCK:  out[0] = retI64((int64_t)clock()); break;
    case W_TIME:   out[0] = retI64((int64_t)time((time_t *)argPtr(I[0]))); break;
    case W_EXIT:   exit((int)(int32_t)(uint32_t)I[0]); break;
    case W_GETENV: out[0] = retPtr(getenv((const char *)argPtr(I[0]))); break;
    case W_REMOVE: out[0] = retI32(remove((const char *)argPtr(I[0]))); break;
    case W_RENAME:
        out[0] = retI32(rename((const char *)argPtr(I[0]), (const char *)argPtr(I[1])));
        break;
    case W_STRLEN: out[0] = retU64((uint64_t)strlen((const char *)argPtr(I[0]))); break;
    case W_FOPEN:
        out[0] = retPtr(fopen((const char *)argPtr(I[0]), (const char *)argPtr(I[1])));
        break;
    case W_FDOPEN: out[0] = retPtr(fdopen((int)(int32_t)(uint32_t)I[0], (const char *)argPtr(I[1]))); break;
    case W_FCLOSE: out[0] = retI32(fclose((FILE *)argPtr(I[0]))); break;
    case W_FREAD:
        out[0] = retU64((uint64_t)fread(argPtr(I[0]), argSize(I[1], "fread size"),
                                        argSize(I[2], "fread count"), (FILE *)argPtr(I[3])));
        break;
    case W_FWRITE:
        out[0] = retU64((uint64_t)fwrite(argPtr(I[0]), argSize(I[1], "fwrite size"),
                                         argSize(I[2], "fwrite count"), (FILE *)argPtr(I[3])));
        break;
    case W_FSEEK:
        out[0] = retI32(fseek((FILE *)argPtr(I[0]), (long)I[1], (int)(int32_t)(uint32_t)I[2]));
        break;
    case W_FTELL:  out[0] = retI64((int64_t)ftell((FILE *)argPtr(I[0]))); break;
    case W_FFLUSH: out[0] = retI32(fflush((FILE *)argPtr(I[0]))); break;
    case W_FGETC:  out[0] = retI32(fgetc((FILE *)argPtr(I[0]))); break;
    case W_UNGETC: out[0] = retI32(ungetc((int)(int32_t)(uint32_t)I[0], (FILE *)argPtr(I[1]))); break;
    case W_GETLINE:
        out[0] = retI64((int64_t)getline((char **)argPtr(I[0]), (size_t *)argPtr(I[1]),
                                         (FILE *)argPtr(I[2])));
        break;
    case W_SETVBUF:
        out[0] = retI32(setvbuf((FILE *)argPtr(I[0]), (char *)argPtr(I[1]),
                                (int)(int32_t)(uint32_t)I[2], argSize(I[3], "setvbuf size")));
        break;
    case W_MALLOC:  out[0] = retPtr(malloc(argSize(I[0], "malloc size"))); break;
    case W_REALLOC: out[0] = retPtr(realloc(argPtr(I[0]), argSize(I[1], "realloc size"))); break;
    case W_FREE:    free(argPtr(I[0])); break;
    case W_MEMCPY:
        out[0] = retPtr(memcpy(argPtr(I[0]), argPtr(I[1]), argSize(I[2], "memcpy length")));
        break;
    case W_MEMMEM:
        out[0] = retPtr(memmem(argPtr(I[0]), argSize(I[1], "memmem length"),
                               argPtr(I[2]), argSize(I[3], "memmem needle length")));
        break;
    case W_ABS:     out[0] = retI32(abs((int)(int32_t)(uint32_t)I[0])); break;
    case W_TOUPPER: out[0] = retI32(toupper((int)(int32_t)(uint32_t)I[0])); break;
    case W_TOLOWER: out[0] = retI32(tolower((int)(int32_t)(uint32_t)I[0])); break;
    case W_STRCMP:  out[0] = retI32(strcmp((const char *)argPtr(I[0]), (const char *)argPtr(I[1]))); break;
    case W_STRNCMP:
        out[0] = retI32(strncmp((const char *)argPtr(I[0]), (const char *)argPtr(I[1]),
                                argSize(I[2], "strncmp length")));
        break;
    case W_POW:     out[1] = retD(pow(bitsNum(D[0]), bitsNum(D[1]))); break;
    case W_MEMSET:
        out[0] = retPtr(memset(argPtr(I[0]), (int)(int32_t)(uint32_t)I[1],
                               argSize(I[2], "memset length")));
        break;
    case W_MEMMOVE:
        out[0] = retPtr(memmove(argPtr(I[0]), argPtr(I[1]), argSize(I[2], "memmove length")));
        break;
    case W_MEMCMP:
        out[0] = retI32(memcmp(argPtr(I[0]), argPtr(I[1]), argSize(I[2], "memcmp length")));
        break;
    case W_ISATTY:
        out[0] = retI32(isatty((int)(int32_t)(uint32_t)I[0]));
        break;
    default:
        fail("ffi: unhandled wasm import");
    }
}
