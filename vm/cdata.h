// lj — ctypes and cdata (see value.h for the layouts).
//
// Built-in ctypes are immortal statics, so pointer equality is type
// identity and they never enter the GC's free path.  Struct ctypes and
// cdata values are ordinary GC objects.

#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "value.h"

// Shared metatable providing __call (construction) for every ctype.
extern Value ctypeMetaTab;

void ctInitBuiltins(void);
const CType *ctypeByName(const char *name);
const CType *ctypeOf(Value v);   // type name or ctype to ctype
bool ctypeNameExists(const char *name);

Value newCdata(const CType *ct);    // zero-initialized payload
Value newPtrCdata(void *p);

// Anything pointer-shaped: nil is NULL, strings are their bytes, ptr cdata
// is its payload, struct cdata decays to its address, numbers are raw
// addresses.
void *valueToPtr(Value v);

// Struct field access; each returns false when the field does not exist.
bool cdataGet(CData *c, Value k, Value *out);
bool cdataSet(CData *c, Value k, Value v);

// Arithmetic/bitwise results: plain numbers, or cdata of the result type
// when an operand was cdata (so u32 math wraps like C).
Value arithResult(Value xv, Value yv, double res);
Value bitResult(Value xv, Value yv, int64_t res);

// Initializes a scalar or pointer cdata from a Value at construction time.
void cdataInit(CData *c, Value v);

// Scalar payload access.
double scalarLoad(const uint8_t *p, int ct);
void scalarStore(uint8_t *p, int ct, double d);
void scalarStoreI64(uint8_t *p, int ct, int64_t x);
