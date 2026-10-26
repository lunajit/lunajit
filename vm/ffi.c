#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "ffi.h"
#include "gc.h"
#include "platform.h"
#include "strings.h"
#include "tables.h"

#if !LJ_HAS_FFI
#error "vm/ffi.c is not part of a build without FFI (LJ_HAS_FFI=0)"
#endif
#if !LJ_ARCH_X86_64 || !LJ_ABI_SYSV64
#error "lj's ffi currently requires x86-64 with the SysV ABI (linux or macos)"
#endif
#if !LJ_HAS_DLOPEN
#error "vm/ffi.c needs LJ_HAS_DLOPEN"
#endif

// ffiCall(fn, iargs, dargs, out, nd): calls fn with the SysV AMD64 ABI,
// loading the integer-class argument registers from iargs[0..5] and xmm0-7
// from dargs[0..7]. rax comes back in out[0], xmm0 in out[1]. al is set to nd
// so variadic callees (printf & co) know how many vector registers are live.
extern void ffiCall(void *fn, const uint64_t *iargs, const double *dargs,
                    uint64_t *out, long nd);

#if LJ_OS_MACOS
#define FFICALL_SYM "_ffiCall"
#else
#define FFICALL_SYM "ffiCall"
#endif

__asm__(
    ".text\n"
    ".globl " FFICALL_SYM "\n"
    FFICALL_SYM ":\n"
    "movq %rdi, %r10\n"        // fn
    "movq %r8, %rax\n"         // al = number of vector registers used
    "movq %rcx, %r11\n"        // out (kept on the stack across the call)
    // movq, not movsd: f32 arguments arrive as raw bits in the low 32.
    "movq 0(%rdx), %xmm0\n"
    "movq 8(%rdx), %xmm1\n"
    "movq 16(%rdx), %xmm2\n"
    "movq 24(%rdx), %xmm3\n"
    "movq 32(%rdx), %xmm4\n"
    "movq 40(%rdx), %xmm5\n"
    "movq 48(%rdx), %xmm6\n"
    "movq 56(%rdx), %xmm7\n"
    "movq 0(%rsi), %rdi\n"
    "movq 16(%rsi), %rdx\n"
    "movq 32(%rsi), %r8\n"
    "movq 40(%rsi), %r9\n"
    "movq 24(%rsi), %rcx\n"
    "movq 8(%rsi), %rsi\n"
    "pushq %r11\n"              // also aligns rsp to 16 for the call
    "call *%r10\n"
    "popq %r11\n"
    "movq %rax, 0(%r11)\n"
    "movsd %xmm0, 8(%r11)\n"
    "ret\n"
#if LJ_OS_LINUX || LJ_OS_ANDROID
    ".section .note.GNU-stack,\"\",@progbits\n"
    ".previous\n"   // back to .text: leaving the assembler in the note
                    // section corrupts everything compiled after this block
#endif
);

int ffiTypeSpec(Value v) {
    if (isNil(v)) return F_VOID;
    if (isKind(v, O_CT)) {
        switch (((CType *)asObj(v))->ct) {
        case CT_F32: return F_F32;
        case CT_F64: return F_DOUBLE;
        case CT_I64: return F_I64;
        case CT_U64: return F_U64;
        case CT_PTR: case CT_STRUCT: case CT_FN: return F_PTR;
        case CT_VOID: return F_VOID;
        case CT_STR: return F_STR;
        case CT_BOOL: return F_BOOL;
        default: return F_INT;   // i8-u32
        }
    }
    fail("ffi: a type must be a ctype (ffi.u64, ffi.ptr, ...)");
    return 0;
}

// F_PTR and F_STR return kinds: a null pointer is nil.
Value boxPtr(void *p) { return p ? newPtrCdata(p) : NIL; }
Value boxStr(const char *p) { return p ? newStr(p, (uint32_t)strlen(p)) : NIL; }

FFun *newFFun(void *fn, const uint8_t *sig, int nargs) {
    FFun *f = gcAllocZeroed(sizeof(FFun) + (size_t)nargs, O_FFN);
    f->fn = fn;
    f->ret = sig[0];
    f->nargs = (uint16_t)nargs;
    memcpy(f->args, sig + 1, (size_t)nargs);
    return f;
}

int sigFromTable(Value retSpec, Table *argsT, uint8_t *sig) {
    int nargs = argsT ? (int)tabLen(argsT) : 0;
    sig[0] = (uint8_t)ffiTypeSpec(retSpec);
    for (int i = 0; i < nargs; i++)
        sig[i + 1] = (uint8_t)ffiTypeSpec(tabGet(argsT, num(i + 1)));
    return nargs;
}

static void pushInt(uint64_t *iargs, int *ni, uint64_t x) {
    if (*ni == 6) fail("ffi: too many integer-class arguments (max 6)");
    iargs[(*ni)++] = x;
}

static void pushFloat(uint64_t *dargs, int *nd, uint64_t bits) {
    if (*nd == 8) fail("ffi: too many floating-point arguments (max 8)");
    dargs[(*nd)++] = bits;
}

// Converts one Value into the next free integer or double argument slot.
static void ffiMarshal(Value v, int type, uint64_t *iargs, int *ni, uint64_t *dargs, int *nd) {
    switch (type) {
    case F_DOUBLE: {
        double d = toNum(v, "ffi: a number argument expected");
        uint64_t bits;
        memcpy(&bits, &d, 8);
        pushFloat(dargs, nd, bits);
        return;
    }
    case F_F32: {
        float f = (float)toNum(v, "ffi: a number argument expected");
        uint64_t bits = 0;
        memcpy(&bits, &f, 4);   // passed raw in the low 32 bits of the xmm
        pushFloat(dargs, nd, bits);
        return;
    }
    case F_STR:
        if (!isKind(v, O_STR) && !isKind(v, O_CD)) fail("ffi: a string argument expected");
        pushInt(iargs, ni, (uint64_t)(uintptr_t)valueToPtr(v));
        return;
    case F_PTR:
        pushInt(iargs, ni, (uint64_t)(uintptr_t)valueToPtr(v));
        return;
    case F_BOOL:
        pushInt(iargs, ni, isFalsy(v) ? 0 : 1);
        return;
    default:
        pushInt(iargs, ni, (uint64_t)toInt(v, "ffi: a number argument expected"));
        return;
    }
}

int callForeign(FFun *f, Value *args, int nargs, Value *ret, int nres) {
    if (nargs != (int)f->nargs) fail("ffi: wrong number of arguments");
    uint64_t iargs[6] = { 0 };
    uint64_t dargs[8] = { 0 };
    int ni = 0, nd = 0;
    for (int i = 0; i < nargs; i++) ffiMarshal(args[i], f->args[i], iargs, &ni, dargs, &nd);

    uint64_t out[2] = { 0, 0 };
    ffiCall(f->fn, iargs, (const double *)dargs, out, nd);

    if (f->ret == F_VOID || nres == 0) return 0;
    switch (f->ret) {
    case F_BOOL:   ret[0] = boo(out[0] != 0); break;
    case F_INT:    ret[0] = num((double)(int32_t)(uint32_t)out[0]); break;
    case F_I64:    ret[0] = num((double)(int64_t)out[0]); break;
    case F_U64:    ret[0] = num((double)out[0]); break;
    case F_F32:    { uint32_t lo = (uint32_t)out[1]; float x; memcpy(&x, &lo, 4); ret[0] = num((double)x); break; }
    case F_DOUBLE: { union { uint64_t u; double d; } c = { out[1] }; ret[0] = num(c.d); break; }
    case F_STR:
        ret[0] = boxStr((const char *)(uintptr_t)out[0]);
        break;
    default:       ret[0] = boxPtr((void *)(uintptr_t)out[0]); break;  // F_PTR
    }
    return 1;
}

void *ffiHandles[MAX_FFI_HANDLES];
int ffiHandleCount;

int ffiOpen(const char *name) {
    void *h = NULL;
    if (!name || !strcmp(name, "c")) h = dlopen(NULL, RTLD_LAZY | RTLD_GLOBAL);
    if (!h && name) {
        h = dlopen(name, RTLD_LAZY | RTLD_GLOBAL);
        // A bare name like "m" is expanded to libm.so / libm.dylib; anything
        // with a path or an extension ("libm.so.6", "./x.dll") is used as-is.
        if (!h && !strchr(name, '/') && !strchr(name, '.')) {
            static const char *FORMS[] = { "lib%s.so", "lib%s.dylib", "%s.dll" };
            char buf[256];
            for (int i = 0; i < 3 && !h; i++) {
                snprintf(buf, sizeof buf, FORMS[i], name);
                h = dlopen(buf, RTLD_LAZY | RTLD_GLOBAL);
            }
        }
    }
    if (!h) {
        char msg[300];
        snprintf(msg, sizeof msg, "ffi: cannot open library '%s'", name ? name : "c");
        fail(msg);
    }
    if (ffiHandleCount == MAX_FFI_HANDLES) fail("ffi: too many open libraries");
    ffiHandles[ffiHandleCount] = h;
    return ffiHandleCount++;
}

Value ffiBindSig(void *h, const char *name, const uint8_t *sig, int nargs) {
    void *sym = dlsym(h, name);
    if (!sym) {
        char msg[300];
        snprintf(msg, sizeof msg, "ffi: symbol '%s' not found", name);
        fail(msg);
    }
    return obj(newFFun(sym, sig, nargs));
}

Value ffiBind(void *h, const char *name, Table *argsT, Value retSpec) {
    int nargs = argsT ? (int)tabLen(argsT) : 0;
    if (nargs > 255) fail("ffi: too many arguments");
    uint8_t sig[256];
    sigFromTable(retSpec, argsT, sig);
    return ffiBindSig(h, name, sig, nargs);
}

void ffiDefInto(void *h, Table *lib, Value key, Value def) {
    const char *name = ((Str *)asObj(key))->data;
    if (!isKind(def, O_CT) || ((CType *)asObj(def))->ct != CT_FN)
        fail("ffi: a def must be a function type (ffi.fn)");
    CType *ct = asObj(def);
    tabSet(lib, key, ffiBindSig(h, name, ct->sig, ct->nfields));
}
