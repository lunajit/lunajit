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
// A pointer cdata of the given refined pointer type (keeps `base`).
Value newPtrCdataOf(const CType *ct, void *p);
// A cdata of a builtin scalar type, boxed from exact bits.
Value newScalarCdata(int ct, uint64_t bits);
// Same, with a bounded cache for repeated FFI returns.  Numeric scalars are
// immutable and cannot take a finalizer, so sharing is safe; identity is not
// part of the cdata contract.
Value newScalarCdataCached(int ct, uint64_t bits);
// A typed view of `owner`'s storage.  `owner` may be NIL for external memory.
Value newCdataRef(const CType *ct, Value owner, uint8_t *ptr, uint8_t flags);

// The CType and storage a cdata or cdata reference names, or NULL for a value
// that is neither.
const CType *cdataType(Value v);
uint8_t *cdataPtr(Value v);
// Reads the bytes of cdata/ref storage when the value has `ct` (or a reference
// to it); NULL otherwise.  Used for whole-aggregate copies.
const uint8_t *cdataBytes(Value v, const CType *ct);
// The same, but also accepting a structurally compatible array type: separate
// ffi.arraytype() calls are distinct ctypes, so assignment compatibility for
// arrays compares the element type and count rather than the pointer.
const uint8_t *cdataCopySource(Value v, const CType *ct);

// Anything pointer-shaped: nil is NULL, strings are their bytes, ptr cdata is
// its payload, integer cdata its exact address, struct cdata decays to its
// address, numbers are raw addresses.
void *valueToPtr(Value v);

// Structs and unions take string keys; arrays and refined pointers
// (ffi.ptr(T)) take numeric ones and index like C, with no bounds check; a
// reference delegates through its target.  Each returns false when the field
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

// Comparison helpers: `mode` is 0 (==), 1 (<) or 2 (<=).  Returns -1 when the
// pair is not a cdata comparison this function handles (the caller falls back
// to coercion/metamethods), else 0 or 1 for the result.
#define CDATA_CMP_EQ 0
#define CDATA_CMP_LT 1
#define CDATA_CMP_LE 2
int cdataCompare(Value x, Value y, int mode);

// Exact conversions.  `cdataToI64` sign/zero-extends integer cdata, converts
// floating cdata through the C double conversion, and reads a pointer's
// address.  `ffiNumToI64`/`ffiNumToU64` implement the reference double
// conversion rules (out-of-range/NaN to INT64_MIN; uint64 wraps the same way).
int64_t cdataToI64(Value v, const char *what);
uint64_t cdataToU64(Value v, const char *what);
int64_t ffiNumToI64(double d);
uint64_t ffiNumToU64(double d);

void cdataInit(CData *c, Value v);

// Exact scalar payload access; scalarLoad/scalarStore remain the lossy double
// paths used by tonumber and float fields.
double scalarLoad(const uint8_t *p, int ct);
int64_t scalarLoadI64(const uint8_t *p, int ct);
uint64_t scalarLoadU64(const uint8_t *p, int ct);
void scalarStore(uint8_t *p, int ct, double d);
void scalarStoreI64(uint8_t *p, int ct, int64_t x);
void scalarStoreU64(uint8_t *p, int ct, uint64_t x);

static inline bool ctIsInt(int ct) { return ct >= CT_I8 && ct <= CT_U64; }
static inline bool ctIsUnsigned(int ct) {
    return ct >= CT_U8 && ct <= CT_U64 && ((ct - CT_I8) & 1) != 0;
}
