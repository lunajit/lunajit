// lj — shared value representation and object layouts.
//
// Values are NaN-boxed doubles.  A quiet NaN with one extra mantissa bit set
// (QNAN) never occurs in hardware, so any Value matching it is not a number;
// the low bits then hold either a tag or, with the sign bit set, a 48-bit
// object pointer.  Strings are interned, so equality and table hashing are
// always a comparison of the 64-bit value.
//
// Every heap object starts with the Obj header, so the GC can dispatch on
// kind without knowing the concrete type.

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define REGS   256              // registers per frame
#define STACK  (REGS * 4096)    // total register slots
#define NRET   64               // most results a native can return

typedef uint64_t Value;

#define QNAN 0x7FFC000000000000ULL
#define SIGN 0x8000000000000000ULL
#define PAYL 0x0000FFFFFFFFFFFFULL

#define NIL   (QNAN | 1)
#define FALSE (QNAN | 2)
#define TRUE  (QNAN | 3)

static inline Value  num(double d)   { union { double d; Value v; } c = { d }; return c.v; }
static inline double asNum(Value v)  { union { Value v; double d; } c = { v }; return c.d; }
static inline bool   isNum(Value v)  { return (v & QNAN) != QNAN; }
static inline Value  boo(bool b)     { return b ? TRUE : FALSE; }
static inline bool   isNil(Value v)  { return v == NIL; }
static inline bool   isFalsy(Value v){ return v == NIL || v == FALSE; }
static inline bool   isObj(Value v)  { return (v & (SIGN | QNAN)) == (SIGN | QNAN); }
// gcAlloc aborts on failure, so a real object pointer is never NULL — the
// attribute keeps gcc's -Warray-bounds from flagging bit-masked pointers.
#if defined(__GNUC__)
__attribute__((returns_nonnull))
#endif
static inline void *asObj(Value v)  { return (void *)(uintptr_t)(v & PAYL); }
static inline Value  obj(void *p)    { return SIGN | QNAN | (uint64_t)(uintptr_t)p; }

enum {
    O_STR,   // interned string
    O_TAB,   // table
    O_CLO,   // closure
    O_NAT,   // native function
    O_PRO,   // compiled prototype
    O_FFN,   // bound foreign function
    O_CT,    // ctype
    O_CD,    // cdata
    O_UPV,   // upvalue (never stored in a Value)
};

// Every GC-managed allocation starts with this header: a mark bit and a
// link in the singly-linked heap list the sweep walks.
#define OBJ_HEADER uint8_t kind; uint8_t gcMark; void *gcNext
typedef struct { OBJ_HEADER; } Obj;

static inline uint8_t kindOf(Value v) { return isObj(v) ? ((Obj *)asObj(v))->kind : 0xFF; }
static inline bool isKind(Value v, uint8_t k) { return isObj(v) && ((Obj *)asObj(v))->kind == k; }

typedef struct {
    OBJ_HEADER;
    uint32_t len, hash;
    char *data;
    // Short strings store their bytes inline (data points here), so a string
    // allocation is a single gcAlloc with no separate byte malloc.  Long
    // strings keep a separately-malloc'd buffer.  The data pointer stays at
    // offset 24 either way, so the JIT's reflection layout is unchanged.
    char small[16];
} Str;

typedef struct Table Table;
typedef struct { Value key, val; } Slot;

// Immutability flags (Table.flags).  Sealed tables reject new keys — the
// shape is fixed, which is what a future JIT needs to promote a table to a
// statically-sized object.  Frozen tables reject every store.  Both are
// enforced in tabSet, so every write path (settabFast, newindex, rawset,
// SETLIST) inherits them.
enum { TB_SEALED = 1, TB_FROZEN = 2 };

struct Table {
    // The header is spelled out, not OBJ_HEADER, so the flags byte can sit in
    // the padding after gcMark: kind@0, gcMark@1, flags@2, gcNext@8.  Every
    // field after keeps OBJ_HEADER's offsets (n@16, alen@24, acap@28, arr@32,
    // meta@112), which the JIT's hardcoded table layout relies on — and a
    // gcNext at offset 8 keeps Obj*-typed views (the GC's list walk) intact.
    uint8_t kind;
    uint8_t gcMark;
    uint8_t flags;    // TB_SEALED | TB_FROZEN, above
    uint8_t pad;
    void *gcNext;
    uint32_t n, cap;     // hash part; n counts occupied slots, including nil-valued ones
    uint32_t alen, acap; // array part: keys 1..alen used, capacity acap
    Value *arr;
    Slot *slots;
    // Most object literals have only a handful of named fields. Keep their
    // initial hash storage with the table to avoid a separate malloc/free.
    Slot small[4];
    Table *meta;
};

// The JIT (src/jit/codegen.lua) compiles table access against hardcoded
// offsets; a field reordering here must update it in the same commit.
_Static_assert(offsetof(Table, flags) == 2, "Table.flags must sit at offset 2 (JIT layout)");
_Static_assert(offsetof(Table, n) == 16, "Table.n must sit at offset 16 (JIT layout)");
_Static_assert(offsetof(Table, alen) == 24, "Table.alen must sit at offset 24 (JIT layout)");
_Static_assert(offsetof(Table, acap) == 28, "Table.acap must sit at offset 28 (JIT layout)");
_Static_assert(offsetof(Table, arr) == 32, "Table.arr must sit at offset 32 (JIT layout)");
_Static_assert(offsetof(Table, meta) == 112, "Table.meta must sit at offset 112 (JIT layout)");

typedef struct Proto {
    OBJ_HEADER;
    uint8_t numParams, hasVararg;
    uint8_t numRegs;   // registers the chunk can touch; 0 = unknown (clear all)
    uint16_t numUpvals, numConsts, numOps;
    int16_t *upvals;   // >0: enclosing register, <0: enclosing upvalue index
    Value *consts;     // 1-based; consts[0] is nil
    uint8_t *code;
    uint32_t *lines, *cols;   // debug info: the source position of each op
    const char *srcName;      // debug info: the chunk's name, for tracebacks
    // The JIT's hot-compilation state (see jitHot in interp.c).  Machine
    // code is shared by every closure of the proto — the generated code
    // receives the calling closure and reads upvalues through it — so the
    // compiled code and the hot counter live here, not on the Closure.
    // Field order after srcName is free to change; the Lua-side reflection
    // (src/jit) reads these offsets.
    Value jit;         // NIL: not compiled; FALSE: blacklisted; else the jit struct cdata
    Value region;      // the hot-loop region (see jitHotLoop), same encoding
    int32_t calls;     // the hot counter: calls and loop back-edges until compilation
    int32_t regionPc;  // the region's FLOOP op (0-based), -1 when none
    // A second hot-loop region: one region per proto left the second hot
    // loop of a function permanently interpreted, so two loops per proto can
    // now compile.  Field order after srcName is free to change; the Lua-side
    // reflection (src/jit) reads jit/region at their fixed offsets only.
    Value region2;
    int32_t regionPc2;
} Proto;

typedef struct Upval {
    OBJ_HEADER;
    Value *slot;       // points into the stack while open, at `closed` after
    Value closed;
    struct Upval *next;
} Upval;

typedef struct {
    OBJ_HEADER;
    Proto *proto;
    Upval **upvals;
    // The JIT's hot-compilation state (see jitHot in interp.c). The Lua-side
    // reflection in src/jit mirrors this layout; the field order must not
    // change.
    Value jit;         // NIL: not compiled; FALSE: blacklisted; else the jit struct cdata
    int32_t calls;     // the hot counter: calls and loop back-edges until compilation triggers
    // The hot-loop region (see jitHotLoop in interp.c): machine code for one
    // numeric for-loop, entered from the interpreter on the back-edge.
    Value region;      // NIL: none; FALSE: blacklisted; else the jit struct cdata
    int32_t regionPc;  // the region's FLOOP op (0-based), -1 when none
} Closure;

typedef int (*NativeFn)(Value *args, int nargs, Value *ret);
typedef struct { OBJ_HEADER; NativeFn fn; } Native;

// A bound foreign function: symbol and argument/return types are resolved
// once at bind time, so calls do no parsing. args[] holds one F_* type per
// parameter.
typedef struct {
    OBJ_HEADER;
    uint8_t ret;
    uint16_t nargs;
    void *fn;
    uint8_t args[];
} FFun;

// ---------------------------------------------------------------- cdata
//
// Ctypes describe a C layout; cdata is a value of one. Built-in ctypes are
// immortal (one static instance each, so pointer equality is type identity);
// struct types are created per ffi.struct() call. A cdata object carries its
// payload inline: 8 bytes for scalars and pointers, ctype size for structs.

enum { CT_F32, CT_F64, CT_I8, CT_U8, CT_I16, CT_U16, CT_I32, CT_U32,
       CT_I64, CT_U64, CT_PTR, CT_STRUCT, CT_VOID, CT_FN, CT_STR, CT_BOOL };

typedef struct CType CType;
typedef struct { Str *name; uint32_t offset; const CType *type; } CField;
// Ctypes have no names: identity is value (pointer) equality. Built-in
// types are statics exposed in the ffi table; struct, fn, and refined ptr
// types are heap objects.
struct CType {
    OBJ_HEADER;
    uint8_t ct;        // CT_*
    uint16_t nfields;  // struct fields, or fn arguments
    uint32_t size, align;
    CField *fields;    // structs only
    const CType *base; // refined pointers only: the pointed-to type
    uint8_t *sig;      // CT_FN only: sig[0] is the return F_*, sig[1..] the args
};

typedef struct {
    OBJ_HEADER;
    const CType *ct;
    Value fin;       // ffi.gc finalizer: a callable, or NIL
    uint8_t data[];
} CData;
