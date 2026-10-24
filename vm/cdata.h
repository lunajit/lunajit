// lj — ctypes and cdata (see value.h for the layouts).

#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "value.h"

// Shared metatable providing __call (construction) for every ctype.
extern Value ctypeMetaTab;

void ctInitBuiltins(void);

int ctBuiltinCount(void);
const CType *ctBuiltin(int i);
const char *ctBuiltinName(int i);
const char *ctKindName(int ct);

const CType *ctypeOf(Value v);

Value newCdata(const CType *ct);    // zero-initialized payload
Value newPtrCdata(void *p);

// Anything pointer-shaped: nil is NULL, strings are their bytes, ptr cdata is
// its payload, struct cdata decays to its address, numbers are raw addresses.
void *valueToPtr(Value v);

// Structs take string keys; a refined pointer (ffi.ptr(T)) takes numeric ones
// and indexes like C, with no bounds check.  Each returns false when the field
// does not exist.
bool cdataGet(CData *c, Value k, Value *out);
bool cdataSet(CData *c, Value k, Value v);

// `X { a = 1, b = 2 }`: names[i] is the interned field name of the i'th entry
// and vals[i * stride] its value, where the stride is +1 for the interpreter's
// ascending registers and -1 for generated code's descending frame slots.
Value newRecord(Value fn, const Value *vals, int stride, int n, const Value *names);

// Arithmetic/bitwise results: plain numbers, or cdata of the result type when
// an operand was cdata (so u32 math wraps like C).  op is the opcode minus ADD,
// or ARITH_UNM for unary minus.
#define ARITH_ADD 0
#define ARITH_SUB 1
#define ARITH_UNM -1
Value arithResult(Value xv, Value yv, int op, double res);
Value bitResult(Value xv, Value yv, int64_t res);

void cdataInit(CData *c, Value v);

double scalarLoad(const uint8_t *p, int ct);
void scalarStore(uint8_t *p, int ct, double d);
void scalarStoreI64(uint8_t *p, int ct, int64_t x);
