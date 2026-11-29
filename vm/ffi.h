// lj — the FFI: ctypes, cdata and foreign calls; the full contract is in PLAN.md.

#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "platform.h"
#include "lj.h"

// Signature kinds.  F_STR is a borrowed `char *`, valid in a signature only.
enum { F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR };

#define FFI_MAX_FIELDS 64

// Call a bound function or a function-pointer cdata; `ret` NULL discards the
// result.  Returns 0 or 1.
int ffiCall(FFun *f, Value *args, int n, Value *ret);
int ffiCallCode(const CType *fnct, void *code, Value *args, int n, Value *ret);

// Shared metatable providing __call (construction) for every ctype.
extern Value ctypeMetaTab;

void ctInitBuiltins(void);
int ctBuiltinCount(void);
const CType *ctBuiltin(int i);
const char *ctBuiltinName(int i);
const char *ctKindName(int ct);
const CType *ctypeOf(Value v);

Value newCdata(const CType *ct);             // zero-initialized payload
Value newPtrCdata(void *p);
Value newPtrCdataOf(const CType *ct, void *p);
Value newScalarCdata(int ct, uint64_t bits); // exact bits of a builtin scalar
Value newCdataRef(const CType *ct, Value owner, uint8_t *ptr);

const CType *cdataType(Value v);             // cdata/cdata-ref type, or NULL
uint8_t *cdataPtr(Value v);                  // storage start, or NULL
void *valueToPtr(Value v);                   // nil/strings/pointers/aggregates
bool cdataGet(CData *c, Value k, Value *out); // false: not a field/index
bool cdataSet(CData *c, Value k, Value v);

// Value structs: private packed layout, identity, no C address (PLAN.md §FFI).
bool vstructGet(VStruct *v, Value k, Value *out);   // false: not a field
bool vstructSet(VStruct *v, Value k, Value val);
Value vstructMeta(int mm);                          // __tostring, else NIL

// Arithmetic/bitwise results: plain numbers, or cdata when an operand was.
#define ARITH_ADD 0
#define ARITH_SUB 1
#define ARITH_UNM -1
Value arithResult(Value xv, Value yv, int op, double res);
Value bitResult(Value xv, Value yv, int64_t res);

// Comparison: 0 ==, 1 <, 2 <=; -1 when not a cdata comparison we handle.
#define CDATA_CMP_EQ 0
#define CDATA_CMP_LT 1
#define CDATA_CMP_LE 2
int cdataCompare(Value x, Value y, int mode);

// Exact cdata conversions; ffiNumTo* implement the reference double rules.
int64_t cdataToI64(Value v, const char *what);
uint64_t cdataToU64(Value v, const char *what);
int64_t ffiNumToI64(double d);
uint64_t ffiNumToU64(double d);

void cdataInit(CData *c, Value v);

// Exact scalar payload access; scalarLoad/scalarStore are the lossy paths.
double scalarLoad(const uint8_t *p, int ct);
int64_t scalarLoadI64(const uint8_t *p, int ct);
uint64_t scalarLoadU64(const uint8_t *p, int ct);
void scalarStore(uint8_t *p, int ct, double d);
void scalarStoreU64(uint8_t *p, int ct, uint64_t x);

static inline bool ctIsInt(int ct) { return ct >= CT_I8 && ct <= CT_U64; }
static inline bool ctIsUnsigned(int ct) {
    return ct >= CT_U8 && ct <= CT_U64 && ((ct - CT_I8) & 1) != 0;
}


// --- trace-side support (vm/trace_ffi.c) -----------------------------------
// A callback error is caught by cbDispatch and left pending for the enclosing
// FFI call; a traced CALLXS cannot rethrow there, so it checks this byte and
// traceExit rethrows the value.  The C-layout value-struct conversion is
// shared with the interpreter's pointer-argument marshalling.
uint8_t *ffiCbFlagRef(void);
int ffiCbHasError(void);
Value ffiCbTakeError(void);
uint32_t ffiVsCSize(const CType *t);
void ffiVsToC(const CType *vs, const uint8_t *packed, uint8_t *c);
void ffiVsFromC(const CType *vs, const uint8_t *c, uint8_t *packed);

// The native table entries vm/lib.c publishes under ffi.*.
int nativeNewCdata(Value *args, int nargs, Value *ret);
int nativeFfiLib(Value *args, int nargs, Value *ret);
int nativeFfiCopy(Value *args, int nargs, Value *ret);
int nativeFfiFill(Value *args, int nargs, Value *ret);
int nativeFfiFn(Value *args, int nargs, Value *ret);
int nativeFfiCStruct(Value *args, int nargs, Value *ret);
int nativeFfiVStruct(Value *args, int nargs, Value *ret);
int nativeFfiUnion(Value *args, int nargs, Value *ret);
int nativeFfiArray(Value *args, int nargs, Value *ret);
int nativeFfiCast(Value *args, int nargs, Value *ret);
int nativeFfiCallback(Value *args, int nargs, Value *ret);
int nativeFfiFreeCallback(Value *args, int nargs, Value *ret);
int nativeFfiGc(Value *args, int nargs, Value *ret);
int nativeFfiSizeof(Value *args, int nargs, Value *ret);
int nativeFfiAlignof(Value *args, int nargs, Value *ret);
int nativeFfiOffsetof(Value *args, int nargs, Value *ret);
int nativeFfiTypeof(Value *args, int nargs, Value *ret);
int nativeFfiString(Value *args, int nargs, Value *ret);
int nativeFfiAddr(Value *args, int nargs, Value *ret);
