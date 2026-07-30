// lj — foreign function interface.
//
// A minimal ffi. Every argument type is either integer-class (up to 64
// bits) or a double, so a single hand-written trampoline per ABI is all the
// backend needs.  Types are parsed once at bind time; a bound FFun only
// converts Values and jumps.

#pragma once

#include "value.h"

// Open library handles, kept forever.
#define MAX_FFI_HANDLES 64
extern void *ffiHandles[MAX_FFI_HANDLES];
extern int ffiHandleCount;

// Opens a library and returns its handle index.  NULL or "c" names the
// process itself; a bare name like "m" is expanded to libm.so / libm.dylib.
int ffiOpen(const char *name);

// Binds `name` in library `h`: resolves the symbol, parses the types, and
// returns the function object.  argsT is an array of type-name strings (or
// NULL for none), retName the return type name.
Value ffiBind(void *h, const char *name, Table *argsT, const char *retName);

// One entry of a defs table: { args, ret } or { args = ..., ret = ... }.
void ffiDefInto(void *h, Table *lib, Value key, Table *def);

// Executes a bound foreign function.
int callForeign(FFun *f, Value *args, int nargs, Value *ret, int nres);
