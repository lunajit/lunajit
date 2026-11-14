// lj — the foreign function interface: ctypes, cdata and foreign calls.
//
// One unit (PLAN.md "FFI"): vm/ffi.c replaces ffi_core.c, ffi_natives.c,
// ffi_sysv64.c, cdata.c, ctype.c and cdata.h.
//
// ## CTypes
//
// A CType (vm/lj.h) describes a C type.  Builtin scalars are immortal
// statics; every derived type is interned in the `ctRegistry` Lua table, which
// is a GC root, so pointer equality means type identity:
//
//   CT_PTR      base            pointer to base (ffi.ptr)
//   CT_ARRAY    base, n         fixed T[n] (ffi.array)
//   CT_STRUCT   field list      ffi.struct
//   CT_UNION    field list      ffi.union
//   CT_FN       sig[0..nargs]   return kind then one F_* per parameter (ffi.fn)
//
// The identity of an aggregate is its field list: for each field the interned
// name Str* (`fields[i].name`), its byte offset and its CType.  The
// interpreter's cdata field cache tests exactly
//
//     field < ct->nfields && ct->fields[field].name == key
//
// so those three members are part of the VM/FFI contract, not private data.
// `nfields` is also the parameter count of a CT_FN.  `base` is the
// pointee/element type, `n` the fixed array count, and `sig` a malloc'd byte
// string owned by the ctype.  A cdata carries its payload inline; a CDataRef
// is a typed view into another object's storage.
//
// ## Calls
//
// ffiCall() fills six integer and eight floating register slots and calls
// through a `uint64_t (*)(uint64_t × 6, double × 8)` function pointer (the
// return is read through the matching prototype).  This is correct where the
// two register files are allocated independently: SysV x86-64, AAPCS64 and
// RISC-V LP64D.  Signatures that do not fit are rejected at bind time, and the
// single `_WIN32 || __wasm__` branch in ffi.c rejects the call itself.

#pragma once

#include <stdbool.h>
#include <stdint.h>

#include "platform.h"
#include "lj.h"

// Signature kinds.  F_STR is a borrowed `char *`; it is valid in a signature
// but is not a C object type (there is no ctype cdata of it).
enum { F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR };

// The most fields an aggregate (and parameters a signature) can carry.
#define FFI_MAX_FIELDS 64

// Calls a bound function: `args` holds f->nargs values, `ret` receives the
// single result when the return type is not void (NULL discards it, so a
// result the caller drops is never boxed).  Returns 0 or 1.
int ffiCall(FFun *f, Value *args, int n, Value *ret);

// --- ctypes and cdata -------------------------------------------------------

// Shared metatable providing __call (construction) for every ctype.
extern Value ctypeMetaTab;

void ctInitBuiltins(void);
int ctBuiltinCount(void);
const CType *ctBuiltin(int i);
const char *ctBuiltinName(int i);
const char *ctKindName(int ct);
const CType *ctypeOf(Value v);

Value newCdata(const CType *ct);            // zero-initialized payload
Value newPtrCdata(void *p);
Value newPtrCdataOf(const CType *ct, void *p);
Value newScalarCdata(int ct, uint64_t bits); // exact bits of a builtin scalar
// A typed view of `owner`'s storage; `owner` is NIL for external memory.
Value newCdataRef(const CType *ct, Value owner, uint8_t *ptr, uint8_t flags);

// The CType and storage a cdata or cdata reference names, or NULL.
const CType *cdataType(Value v);
uint8_t *cdataPtr(Value v);

// Anything pointer-shaped: nil is NULL, strings are their bytes, ptr cdata is
// its payload, integer cdata its exact address, aggregates their address.
void *valueToPtr(Value v);

// Structs and unions take string keys; arrays and refined pointers take
// numeric ones and index like C, with no bounds check.  Returns false when the
// key is not a field of this value.
bool cdataGet(CData *c, Value k, Value *out);
bool cdataSet(CData *c, Value k, Value v);

// Arithmetic/bitwise results: plain numbers, or cdata of the result type when
// an operand was cdata.  op is the opcode minus ADD, or ARITH_UNM.
#define ARITH_ADD 0
#define ARITH_SUB 1
#define ARITH_UNM -1
Value arithResult(Value xv, Value yv, int op, double res);
Value bitResult(Value xv, Value yv, int64_t res);

// Comparison helpers: `mode` is 0 (==), 1 (<) or 2 (<=).  Returns -1 when the
// pair is not a cdata comparison this function handles.
#define CDATA_CMP_EQ 0
#define CDATA_CMP_LT 1
#define CDATA_CMP_LE 2
int cdataCompare(Value x, Value y, int mode);

// Exact conversions.  cdataToI64 sign/zero-extends integer cdata, converts
// floating cdata through the C double conversion, and reads a pointer's
// address.  ffiNumToI64/ffiNumToU64 implement the reference double rules
// (out-of-range/NaN to INT64_MIN; uint64 wraps the same way).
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

// The native table entries vm/lib.c publishes under ffi.*.
int nativeNewCdata(Value *args, int nargs, Value *ret);
int nativeFfiLib(Value *args, int nargs, Value *ret);
int nativeFfiCopy(Value *args, int nargs, Value *ret);
int nativeFfiFill(Value *args, int nargs, Value *ret);
int nativeFfiFn(Value *args, int nargs, Value *ret);
int nativeFfiStruct(Value *args, int nargs, Value *ret);
int nativeFfiUnion(Value *args, int nargs, Value *ret);
int nativeFfiArray(Value *args, int nargs, Value *ret);
int nativeFfiGc(Value *args, int nargs, Value *ret);
int nativeFfiSizeof(Value *args, int nargs, Value *ret);
int nativeFfiAlignof(Value *args, int nargs, Value *ret);
int nativeFfiOffsetof(Value *args, int nargs, Value *ret);
int nativeFfiTypeof(Value *args, int nargs, Value *ret);
int nativeFfiString(Value *args, int nargs, Value *ret);
int nativeFfiAddr(Value *args, int nargs, Value *ret);
