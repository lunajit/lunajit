// lj — foreign function interface.
//
// Every signature type is either integer-class (up to 64 bits) or a double, so
// one hand-written trampoline per ABI is all the backend needs.  Types are
// parsed once at bind time.

#pragma once

#include "value.h"

// Canonical names only; void/bool/str are valid here but not as cdata (str is a
// borrowed char*, not a ctype).
enum {
    F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR
};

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
// itself; a bare name like "m" is expanded to libm.so / libm.dylib.
int ffiOpen(const char *name);

// Resolves `name` in library `h`, parses the types, and returns the function
// object.  argsT is an array of type specs (or NULL for none).
Value ffiBind(void *h, const char *name, Table *argsT, Value retSpec);

// One entry of a defs table: a function type from ffi.fn().
void ffiDefInto(void *h, Table *lib, Value key, Value def);

int callForeign(FFun *f, Value *args, int nargs, Value *ret, int nres);
