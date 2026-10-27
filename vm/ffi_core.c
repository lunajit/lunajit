// lj — the ABI-neutral half of the foreign function interface.
//
// Signatures, marshalling, binding, and result conversion are shared.  The
// register model, the loader, and the actual call live in one unit per target:
//
//   ffi_sysv64.c   dlopen/dlsym + SysV AMD64 registers
//   ffi_aapcs64.c  dlopen/dlsym + AAPCS64 registers (Linux/macOS/Android)
//   ffi_riscv64.c  dlopen/dlsym + RISC-V LP64D registers (Linux)
//   ffi_win64.c    LoadLibraryA/GetProcAddress + Win64 position/register rules
//   ffi_wasm.c     static import registry + typed dispatcher
//
// The positional CallArgs contract is documented in ffi.h; this file fills it
// and calls the one ffiCall* the selected ABI provides (PLAN.md §15.1).

#include <stddef.h>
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
#error "vm/ffi_core.c is not part of a build without FFI (LJ_HAS_FFI=0)"
#endif

// The assembly offsets in ffi.h are part of the ABI units' contract.
_Static_assert(offsetof(CallArgs, arg) == FFI_ARG_OFF, "FFI_ARG_OFF is stale");
_Static_assert(offsetof(CallArgs, cls) == FFI_CLS_OFF, "FFI_CLS_OFF is stale");
_Static_assert(offsetof(CallArgs, nargs) == FFI_NARGS_OFF, "FFI_NARGS_OFF is stale");
_Static_assert(offsetof(CallArgs, out) == FFI_OUT_OFF, "FFI_OUT_OFF is stale");
_Static_assert(sizeof(CallArgs) == FFI_SIZEOF, "FFI_SIZEOF is stale");

// vm/platform.h names the ABI, never the register names; this is the single
// place the ABI macro becomes a function symbol.
#if LJ_ABI_SYSV64
#define ffiCallTarget ffiCallSysV64
#elif LJ_ABI_AAPCS64
#define ffiCallTarget ffiCallAAPCS64
#elif LJ_ABI_RISCV64_LP64D
#define ffiCallTarget ffiCallRiscV64
#elif LJ_ABI_WIN64
#define ffiCallTarget ffiCallWin64
#elif LJ_ABI_WASM32
#define ffiCallTarget ffiCallWasm
#else
#error "lj: no ffi trampoline for this ABI (vm/platform.h)"
#endif

int ffiTypeSpec(Value v) {
    if (isNil(v)) return F_VOID;
    if (isKind(v, O_CT)) {
        switch (((CType *)asObj(v))->ct) {
        case CT_F32: return F_F32;
        case CT_F64: return F_DOUBLE;
        case CT_I64: return F_I64;
        case CT_U64: return F_U64;
        case CT_PTR: case CT_STRUCT: case CT_UNION: case CT_ARRAY:
        case CT_FN: return F_PTR;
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

// A signature that outgrows the ABI's argument registers is a bind error, so
// the failure names the limit before any call is attempted.
static void checkCapacity(const uint8_t *sig, int nargs) {
    int ni = 0, nf = 0;
    for (int i = 1; i <= nargs; i++) {
        if (sig[i] == F_F32 || sig[i] == F_DOUBLE) nf++;
        else ni++;
    }
    if (ni > FFI_INT_ARGS_MAX) {
        char msg[128];
        snprintf(msg, sizeof msg,
                 "ffi: %d integer-class arguments exceed this ABI's %d argument registers",
                 ni, FFI_INT_ARGS_MAX);
        fail(msg);
    }
    if (nf > FFI_FP_ARGS_MAX) {
        char msg[128];
        snprintf(msg, sizeof msg,
                 "ffi: %d floating-point arguments exceed this ABI's %d argument registers",
                 nf, FFI_FP_ARGS_MAX);
        fail(msg);
    }
}

FFun *newFFun(void *fn, const uint8_t *sig, int nargs) {
    checkCapacity(sig, nargs);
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

void ffiSplitArgs(const CallArgs *a, int maxInt, int maxFp,
                  uint64_t *iargs, uint64_t *dargs, long *nd) {
    int ni = 0, nf = 0;
    for (int k = 0; k < a->nargs; k++) {
        if (a->cls[k] != FFI_CLS_INT) {
            if (nf == maxFp) {
                char msg[64];
                snprintf(msg, sizeof msg,
                         "ffi: too many floating-point arguments (max %d)",
                         maxFp);
                fail(msg);
            }
            // Raw bits: an f32 argument is staged in the low 32 bits and the
            // callee reads only the part its parameter type names.
            dargs[nf++] = a->arg[k];
        } else {
            if (ni == maxInt) {
                char msg[64];
                snprintf(msg, sizeof msg,
                         "ffi: too many integer-class arguments (max %d)",
                         maxInt);
                fail(msg);
            }
            iargs[ni++] = a->arg[k];
        }
    }
    *nd = (long)nf;
}

// Converts one Value into its positional slot.  The ABI unit decides which
// register or stack slot that position becomes.
//
// The scalar cases test the common Value shape inline before falling back to
// the converters.  toNum/toInt and valueToPtr live in another unit, so each one
// is a real call with its own argument checks; a memcpy through the ffi passes
// three of them per call and the benchmark's table.concat issues two calls per
// element.
static inline void ffiMarshal(Value v, int type, CallArgs *a, int index) {
    a->cls[index] = FFI_CLS_INT;
    switch (type) {
    case F_DOUBLE: {
        double d = isNum(v) ? asNum(v) : toNum(v, "ffi: a number argument expected");
        a->cls[index] = FFI_CLS_FP;
        memcpy(&a->arg[index], &d, 8);
        return;
    }
    case F_F32: {
        float f = (float)(isNum(v) ? asNum(v) : toNum(v, "ffi: a number argument expected"));
        uint64_t bits = 0;
        // Passed raw in the low 32 bits of the register; the callee ignores the
        // upper half for a float parameter.
        memcpy(&bits, &f, 4);
        a->cls[index] = FFI_CLS_FP32;
        a->arg[index] = bits;
        return;
    }
    case F_STR:
        if (isKind(v, O_STR))
            a->arg[index] = (uint64_t)(uintptr_t)((Str *)asObj(v))->data;
        else if (!isCdata(v))
            fail("ffi: a string argument expected");
        else
            a->arg[index] = (uint64_t)(uintptr_t)valueToPtr(v);
        return;
    case F_PTR:
        if (isNum(v))
            a->arg[index] = (uint64_t)(int64_t)asNum(v);
        else if (isKind(v, O_STR))
            a->arg[index] = (uint64_t)(uintptr_t)((Str *)asObj(v))->data;
        else
            a->arg[index] = (uint64_t)(uintptr_t)valueToPtr(v);
        return;
    case F_BOOL:
        a->arg[index] = isFalsy(v) ? 0 : 1;
        return;
    case F_I64:
        a->arg[index] = (uint64_t)cdataToI64(v, "ffi: a number argument expected");
        return;
    case F_U64:
        a->arg[index] = cdataToU64(v, "ffi: a number argument expected");
        return;
    default:
        // F_INT stays a 32-bit integer; cdata operands are read exactly before
        // the truncation, never through a double.
        a->arg[index] = isCdata(v) ? (uint64_t)cdataToI64(v, "ffi: a number argument expected")
                       : isNum(v) ? (uint64_t)(int64_t)asNum(v)
                                  : (uint64_t)toInt(v, "ffi: a number argument expected");
        return;
    }
}

int callForeign(FFun *f, Value *args, int nargs, Value *ret, int nres) {
    if (nargs != (int)f->nargs) fail("ffi: wrong number of arguments");
    if (nargs > FFI_MAX_ARGS) fail("ffi: too many arguments");
    // Every slot up to nargs is written by ffiMarshal, and every trampoline
    // stores both result registers unconditionally, so a full 2.3 KiB clear of
    // CallArgs would only add per-call cost.
    CallArgs a;
    a.nargs = nargs;
    for (int i = 0; i < nargs; i++) ffiMarshal(args[i], f->args[i], &a, i);

    ffiCallTarget(f->fn, &a);

    if (f->ret == F_VOID || nres == 0) return 0;
    switch (f->ret) {
    case F_BOOL:   ret[0] = boo(a.out[0] != 0); break;
    case F_INT:    ret[0] = num((double)(int32_t)(uint32_t)a.out[0]); break;
    case F_I64:    ret[0] = newScalarCdataCached(CT_I64, a.out[0]); break;
    case F_U64:    ret[0] = newScalarCdataCached(CT_U64, a.out[0]); break;
    case F_F32:    { uint32_t lo = (uint32_t)a.out[1]; float x; memcpy(&x, &lo, 4); ret[0] = numCanonical((double)x); break; }
    case F_DOUBLE: { union { uint64_t u; double d; } c = { a.out[1] }; ret[0] = numCanonical(c.d); break; }
    case F_STR:
        ret[0] = boxStr((const char *)(uintptr_t)a.out[0]);
        break;
    default:       ret[0] = boxPtr((void *)(uintptr_t)a.out[0]); break;  // F_PTR
    }
    return 1;
}

void *ffiHandles[MAX_FFI_HANDLES];
int ffiHandleCount;

int ffiOpen(const char *name) {
    void *h = NULL;
    if (ffiPlatformOpen(name, &h) != 0) {
        char msg[300];
        snprintf(msg, sizeof msg, "ffi: cannot open library '%s'", name ? name : "c");
        fail(msg);
    }
    if (ffiHandleCount == MAX_FFI_HANDLES) fail("ffi: too many open libraries");
    ffiHandles[ffiHandleCount] = h;
    return ffiHandleCount++;
}

Value ffiBindSig(void *h, const char *name, const uint8_t *sig, int nargs) {
    void *sym = ffiPlatformSym(h, name, sig, nargs);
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
