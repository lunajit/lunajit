// lj — foreign function interface.
//
// Every signature type is either integer-class (up to 64 bits) or a
// floating-point value, so one hand-written trampoline per ABI is all a native
// backend needs.  Types are parsed once at bind time.
//
// ONE canonical backend interface (PLAN.md §15.1).  The ABI-neutral core
// (vm/ffi_core.c) marshals every call into a positional CallArgs:
//
//   arg[0..nargs-1]  raw 64-bit argument bits, in declaration order
//   cls[0..nargs-1]  FFI_CLS_INT or FFI_CLS_FP for the same position
//   nargs            argument count
//   out[0..1]        integer result register, FP result register bits
//
// Positional, not separate i[]/d[] files, because Win64 assigns the first four
// argument *positions* to rcx/rdx/r8/r9 or xmm0-3: the class of an argument
// does not shift where a later argument goes.  The SysV and AAPCS64 units
// re-split the list into their independent integer/FP register files with
// ffiSplitArgs (which is exactly how those ABIs differ); RISC-V does its own
// pass so it can NaN-box float arguments; the Win64 unit reads positions
// directly.  Each unit then calls fn and stores both result registers in
// a->out.
//
// The other half of the contract is the loader, which keeps the core free of
// dlopen/LoadLibrary/wasm-registry differences:
//
//   ffiPlatformOpen  open a library, or set *handle = NULL for the process
//   ffiPlatformSym   resolve a symbol (the wasm registry also validates the
//                    declared signature here)
//
// Exactly one ABI unit is linked per build; vm/platform.h selects it and
// vm/ffi_core.c maps the ABI macro to the ffiCall* entry point.

#pragma once

#include <stdint.h>

#include "platform.h"
#include "value.h"

// Canonical names only; void/bool/str are valid here but not as cdata (str is a
// borrowed char*, not a ctype).
enum {
    F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR
};

// The most arguments a signature can carry (the binder caps the count at 255).
#define FFI_MAX_ARGS 256

// Argument classes, in declaration order.  FFI_CLS_FP32 is a floating-point
// argument narrower than the FP register: RISC-V LP64D requires such a value to
// be NaN-boxed in fa0-fa7, while SysV/AAPCS64/Win64 treat it as any other FP
// argument.  Every ABI unit must therefore treat a nonzero class as FP; only
// the RISC-V unit makes the width distinction.
enum {
    FFI_CLS_INT,
    FFI_CLS_FP,
    FFI_CLS_FP32
};

typedef struct {
    uint64_t arg[FFI_MAX_ARGS];   // raw 64-bit argument bits, declaration order
    uint8_t cls[FFI_MAX_ARGS];    // FFI_CLS_INT or FFI_CLS_FP, same order
    int32_t nargs;
    // The call result: out[0] is the integer register, out[1] the raw bits of
    // the floating-point return register.
    uint64_t out[2];
} CallArgs;

// Offset constants for the ABI units' assembly.  Plain decimals so they can be
// stringified into assembler text; ffi_core.c static-asserts them against the
// struct above, so a layout change fails the build instead of corrupting calls.
#define FFI_ARG_OFF   0
#define FFI_CLS_OFF   2048
#define FFI_NARGS_OFF 2304
#define FFI_OUT_OFF   2312
#define FFI_SIZEOF    2328

// Bind-time argument capacity of the selected ABI.  A signature that cannot
// fit is rejected when the function is bound, not when it is called (PLAN.md
// §2).  Win64 places positions 5+ on the stack and wasm's registry re-types
// names, so only the register-file ABIs have a hard limit.
#if LJ_ABI_SYSV64
#define FFI_INT_ARGS_MAX 6
#define FFI_FP_ARGS_MAX  8
#elif LJ_ABI_AAPCS64 || LJ_ABI_RISCV64_LP64D
#define FFI_INT_ARGS_MAX 8
#define FFI_FP_ARGS_MAX  8
#elif LJ_ABI_WIN64 || LJ_ABI_WASM32
#define FFI_INT_ARGS_MAX FFI_MAX_ARGS
#define FFI_FP_ARGS_MAX  FFI_MAX_ARGS
#endif

// One trampoline per ABI, selected by vm/platform.h in ffi_core.c.  The unit
// owns register placement, stack arguments, and any ABI-specific binding
// limits; the result is returned through `a`.
void ffiCallSysV64(void *fn, CallArgs *a);
void ffiCallAAPCS64(void *fn, CallArgs *a);
void ffiCallRiscV64(void *fn, CallArgs *a);
void ffiCallWin64(void *fn, CallArgs *a);
void ffiCallWasm(void *fn, CallArgs *a);

// Splits the positional list into the independent integer and FP register
// files SysV and AAPCS64 use.  Iargs/dargs must hold at least maxInt
// and maxFp entries; dargs receives raw 64-bit FP bits (an f32 occupies the low
// 32) so a caller can hand it to a register loader without a type pun.  *nd
// receives the FP-argument count (SysV's `al`).  An argument beyond either
// capacity fails at call time until that ABI's stack arguments land, so an
// unsupported call is loud, not silently wrong.
void ffiSplitArgs(const CallArgs *a, int maxInt, int maxFp,
                  uint64_t *iargs, uint64_t *dargs, long *nd);

// Resolves a type spec (a ctype value) to an F_* signature type; nil is F_VOID.
int ffiTypeSpec(Value v);

// F_PTR and F_STR return kinds.  A null pointer becomes nil, so a foreign
// function's null result is not a dangling cdata or string.
Value boxPtr(void *p);
Value boxStr(const char *p);

// Allocates a bound function from a packed signature: sig[0] is the return
// type, sig[1..nargs] the parameters.  The caller bounds nargs (max 255).
FFun *newFFun(void *fn, const uint8_t *sig, int nargs);

// Fills sig[0..nargs] from a return spec and an argument-type table, and
// returns nargs.  The caller owns the argument-count check and its message.
int sigFromTable(Value retSpec, Table *argsT, uint8_t *sig);

// Binds `name` in library `h` to a parsed signature (sig[0] = return,
// sig[1..nargs] = args) and returns the function object.
Value ffiBindSig(void *h, const char *name, const uint8_t *sig, int nargs);

// Open library handles, kept forever.
#define MAX_FFI_HANDLES 64
extern void *ffiHandles[MAX_FFI_HANDLES];
extern int ffiHandleCount;

// Opens a library and returns its handle index.  NULL or "c" names the process
// itself; a bare name like "m" is expanded by the platform unit.
int ffiOpen(const char *name);

// Resolves `name` in library `h`, parses the types, and returns the function
// object.  argsT is an array of type specs (or NULL for none).
Value ffiBind(void *h, const char *name, Table *argsT, Value retSpec);

// One entry of a defs table: a function type from ffi.fn().
void ffiDefInto(void *h, Table *lib, Value key, Value def);

int callForeign(FFun *f, Value *args, int nargs, Value *ret, int nres);

// --- the platform loader ----------------------------------------------------
//
// The FFI core is ABI- and loader-neutral: the POSIX units use dlopen/dlsym,
// ffi_win64.c uses LoadLibraryA/GetProcAddress plus its CRT wrapper registry,
// and ffi_wasm.c resolves against a static import registry.  ffiPlatformOpen
// returns 0 on success and fills *handle (NULL is the process namespace); it
// returns -1 when the library cannot be opened, or fails with a target-specific
// message when the reason needs more than a yes/no (wasm's registry).
// ffiPlatformSym returns the symbol or NULL; the wasm registry validates the
// declared signature here and fails with its own message on a mismatch.

int ffiPlatformOpen(const char *name, void **handle);
void *ffiPlatformSym(void *handle, const char *name,
                     const uint8_t *sig, int nargs);
