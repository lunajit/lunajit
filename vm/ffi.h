// lj — foreign function interface.
//
// A minimal ffi. Every argument type is either integer-class (up to 64
// bits) or a double, so a single hand-written trampoline per ABI is all the
// backend needs.  Types are parsed once at bind time; a bound FFun only
// converts Values and jumps.

#pragma once

#include "value.h"

// Signature types for ffi functions. Canonical names only; void/bool/str are
// valid here but not as cdata (str is a borrowed char*, not a ctype).
enum {
    F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR
};

// Resolves a type spec (a ctype value) to an F_* signature type.
// nil is F_VOID.
int ffiTypeSpec(Value v);

// Binds `name` in library `h` to a parsed signature (sig[0] = return,
// sig[1..nargs] = args) and returns the function object.
Value ffiBindSig(void *h, const char *name, const uint8_t *sig, int nargs);

// Open library handles, kept forever.
#define MAX_FFI_HANDLES 64
extern void *ffiHandles[MAX_FFI_HANDLES];
extern int ffiHandleCount;

// Opens a library and returns its handle index.  NULL or "c" names the
// process itself; a bare name like "m" is expanded to libm.so / libm.dylib.
int ffiOpen(const char *name);

// Binds `name` in library `h`: resolves the symbol, parses the types, and
// returns the function object.  argsT is an array of type specs (or NULL
// for none), retSpec the return type spec.
Value ffiBind(void *h, const char *name, Table *argsT, Value retSpec);

// One entry of a defs table: a function type from ffi.fn().
void ffiDefInto(void *h, Table *lib, Value key, Value def);

// Executes a bound foreign function.
int callForeign(FFun *f, Value *args, int nargs, Value *ret, int nres);
