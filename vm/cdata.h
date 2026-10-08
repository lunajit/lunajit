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

// The built-in types, for registering them in the ffi table and for
// tostring labels.
int ctBuiltinCount(void);
const CType *ctBuiltin(int i);
const char *ctBuiltinName(int i);
const char *ctKindName(int ct);

const CType *ctypeOf(Value v);   // ctype value to ctype

Value newCdata(const CType *ct);    // zero-initialized payload
Value newPtrCdata(void *p);

// Anything pointer-shaped: nil is NULL, strings are their bytes, ptr cdata
// is its payload, struct cdata decays to its address, numbers are raw
// addresses.
void *valueToPtr(Value v);

// Element access. Structs take string keys; a refined pointer (ffi.ptr(T))
// takes numeric ones and indexes like C, with no bounds check. Each
// returns false when the field does not exist.
bool cdataGet(CData *c, Value k, Value *out);
bool cdataSet(CData *c, Value k, Value v);

// The record literal of a constructor call, `X { a = 1, b = 2 }` (NEWREC).
// `names[i]` is the interned field name of the i'th entry and `vals[i * stride]`
// its value -- the stride is +1 for the interpreter's ascending register file
// and -1 for generated code, whose frame slots descend as the register number
// rises.  The names are compile-time constants that are already interned, so
// building a record never hashes or interns anything.
// A struct ctype gets its fields filled in place, so no Lua table exists at any
// point; anything else gets the table the call would have built anyway.
Value newRecord(Value fn, const Value *vals, int stride, int n, const Value *names);

// Arithmetic/bitwise results: plain numbers, or cdata of the result type
// when an operand was cdata (so u32 math wraps like C).  op is the ARITH
// group index (the opcode minus ADD) or ARITH_UNM for unary minus; the
// pointer paths shift exactly for + and - only.
#define ARITH_ADD 0
#define ARITH_SUB 1
#define ARITH_UNM -1
Value arithResult(Value xv, Value yv, int op, double res);
Value bitResult(Value xv, Value yv, int64_t res);

// Initializes a scalar or pointer cdata from a Value at construction time.
void cdataInit(CData *c, Value v);

// Scalar payload access.
double scalarLoad(const uint8_t *p, int ct);
void scalarStore(uint8_t *p, int ct, double d);
void scalarStoreI64(uint8_t *p, int ct, int64_t x);
