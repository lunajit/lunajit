// lj — value representation and object layouts.
//
// Values are NaN-boxed doubles: a QNAN bit pattern holds either a tag or, with
// the sign bit set, a 48-bit object pointer.  Strings are interned, so Value
// equality is string equality.  Every heap object starts with the Obj header,
// so the collector can dispatch on kind.

#pragma once

#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

#define REGS   256              // registers per frame
#define STACK  (REGS * 4096)    // total register slots
// Most results a native may return.  A native writes into the caller's result
// slots, so the limit is the frame itself rather than a fixed 64-value budget:
// `unpack(t, 1, 100)` and `pcall` must be able to fill the frame at the call
// site.  Variable-result natives read the physical capacity from
// nativeRetCap (vm/call.c) and raise "too many results" instead of writing past
// it; fixed-result natives return at most two values and the call paths reserve
// those two slots.
#define NRET   REGS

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
// A real object pointer is never NULL (gcAlloc fails rather than returning one)
// and the attribute is what keeps gcc's -Warray-bounds off bit-masked pointers.
#if defined(__GNUC__)
__attribute__((returns_nonnull))
#endif
static inline void *asObj(Value v)  { return (void *)(uintptr_t)(v & PAYL); }
static inline Value  obj(void *p)    { return SIGN | QNAN | (uint64_t)(uintptr_t)p; }

// The tag space and the NaN space overlap: a quiet NaN whose mantissa top bits
// are QNAN's is a tag, and the same NaN with SIGN set is an object pointer.
// No double carrying those bits may enter the Value domain, so every double
// from outside it (strtod, a foreign return, a cdata load) is canonicalised to
// this positive quiet NaN first.  It is an ordinary number: isNum() is true,
// type() says "number", tostring() says "nan", and it stays unordered under
// every comparison.
#define NUM_CANON_NAN 0x7FF8000000000000ULL

// A bit test, not `d != d`: comparing a signalling NaN raises FE_INVALID.
static inline bool ljIsNaN(double d) {
    union { double d; Value u; } c = { d };
    return (c.u & 0x7FF0000000000000ULL) == 0x7FF0000000000000ULL
        && (c.u & 0x000FFFFFFFFFFFFFULL) != 0;
}

// Every external double goes through one of these before num().  Non-NaNs keep
// their exact bits, so -0.0, infinities and finite values are untouched.
static inline double numCanonicalDouble(double d) {
    return ljIsNaN(d) ? asNum(NUM_CANON_NAN) : d;
}

// Boundary assertions are opt-in (-DLJ_VALUE_ASSERTS=1).  The release build
// does not define NDEBUG, so gating them on NDEBUG would put the check in
// every shipped binary; and every checked site is a conversion boundary, where
// a missed canonicalisation would otherwise be silent until type() dereferenced
// the forged pointer.
#ifndef LJ_VALUE_ASSERTS
#define LJ_VALUE_ASSERTS 0
#endif

// The shapes a canonicalised boundary value can have: a tag, an ordinary
// double (a NaN only in canonical form), or a non-null object pointer.  This is
// a boundary check, not a general Value validator: an arithmetic NaN may be any
// quiet NaN with a safe pattern (`0/0` is 0xFFF8... on x86).  It cannot tell a
// forged object pointer from a real one -- that is the representation's
// inherent limit; the point is to catch the shapes canonicalisation controls.
static inline bool ljValueValid(Value v) {
    if (isNum(v)) return !ljIsNaN(asNum(v)) || v == NUM_CANON_NAN;
    if (v == NIL || v == FALSE || v == TRUE) return true;
    return isObj(v) && asObj(v) != NULL;
}

#if LJ_VALUE_ASSERTS
#include <assert.h>
#define LJ_VALUE_ASSERT(v) assert(ljValueValid(v))
#else
#define LJ_VALUE_ASSERT(v) ((void)0)
#endif

static inline Value numCanonical(double d) {
    Value v = num(numCanonicalDouble(d));
    LJ_VALUE_ASSERT(v);
    return v;
}

// Object kinds.  O_FREE must stay 0 so that a zeroed slot (or a slot the sweep
// released) is a free slot.
enum {
    O_FREE = 0, // not an object: a free slot on a page's free list
    O_STR,      // interned string
    O_TAB,      // table
    O_CLO,      // closure
    O_NAT,      // native function
    O_PRO,      // compiled prototype
    O_UPV,      // upvalue (never stored in a Value)
    O_FFN,      // bound foreign function
    O_CT,       // ctype
    O_CD,       // cdata (owned payload inline)
    O_CDV,      // cdata reference: a typed view of someone else's memory
};

// Every GC-managed allocation starts with this 8-byte header.  There is no
// object link: a page enumerates its slots and the large-object array its
// entries.  `mark` is the sticky mark bit (0 = unmarked/young, G.epoch = old);
// `flags` holds GCF_REMEMBERED (barrier), GCF_LARGE (malloc'd large object)
// and GCF_STATIC (immortal object outside the heap).  `aux` stores the large
// object's requested size; nothing else currently uses it.
typedef struct {
    uint8_t kind, mark, flags, extra;
    uint32_t aux;
} GCHead;

_Static_assert(sizeof(GCHead) == 8, "GCHead is 8 bytes");
_Static_assert(offsetof(GCHead, aux) == 4, "GCHead.aux must sit at offset 4");

// GCHead.flags bits.
enum { GCF_REMEMBERED = 1, GCF_LARGE = 2, GCF_STATIC = 4, GCF_FINLIST = 8 };

static inline uint8_t kindOf(Value v) { return isObj(v) ? ((GCHead *)asObj(v))->kind : 0xFF; }
static inline bool isKind(Value v, uint8_t k) { return isObj(v) && ((GCHead *)asObj(v))->kind == k; }

typedef struct {
    GCHead gc;
    uint32_t len, hash;
    char *data;          // bytes; points at small[] for a short string
    char small[16];      // short strings keep their bytes here, data points at it
} Str;

typedef struct Table Table;
typedef struct { Value key, val; } Slot;

// Table.flags.  Both are enforced in tabSet, so every write path inherits them.
enum { TB_SEALED = 1, TB_FROZEN = 2 };

struct Table {
    GCHead gc;
    uint8_t flags;       // TB_SEALED | TB_FROZEN
    uint32_t n, cap;     // hash part; n counts occupied slots, including nil-valued ones
    uint32_t alen, acap; // array part: keys 1..alen used, capacity acap
    Value *arr;
    Slot *slots;
    Slot small[4];       // initial hash storage, kept with the table
    Table *meta;
};

// Layout facts, checked at compile time.  They are LP64 facts: wasm32 has
// 4-byte pointers, so the same fields do not land at the same offsets.
#if UINTPTR_MAX > 0xFFFFFFFFu
_Static_assert(offsetof(Table, flags) == 8, "Table.flags must sit at offset 8");
_Static_assert(offsetof(Table, n) == 12, "Table.n must sit at offset 12");
_Static_assert(offsetof(Table, alen) == 20, "Table.alen must sit at offset 20");
_Static_assert(offsetof(Table, acap) == 24, "Table.acap must sit at offset 24");
_Static_assert(offsetof(Table, arr) == 32, "Table.arr must sit at offset 32");
_Static_assert(offsetof(Table, meta) == 112, "Table.meta must sit at offset 112");
#endif
_Static_assert(TB_FROZEN == 2 && TB_SEALED == 1,
               "TB_SEALED and TB_FROZEN values are fixed");

typedef struct Proto {
    GCHead gc;
    uint8_t numParams, hasVararg;
    uint8_t numRegs;   // registers the chunk can touch; 0 = unknown (clear all)
    uint16_t numUpvals, numConsts, numOps;
    int16_t *upvals;   // >0: enclosing register, <0: enclosing upvalue index
    Value *consts;     // 1-based; consts[0] is nil
    uint8_t *code;
    uint32_t *lines, *cols;   // debug info: the source position of each op
    const char *srcName;      // debug info: the chunk's name, for tracebacks
} Proto;

typedef struct Upval {
    GCHead gc;
    Value *slot;       // points into the stack while open, at `closed` after
    Value closed;
    struct Upval *next;
} Upval;

typedef struct {
    GCHead gc;
    Proto *proto;
    Upval **upvals;
} Closure;

// Allocates the closure and its upvalue-pointer array as one GC object.
Closure *newClosure(Proto *proto);

typedef int (*NativeFn)(Value *args, int nargs, Value *ret);
// Variables-result natives read nativeRetCap (vm/call.h); the flag lets the
// dispatch fast path skip the global store for the fixed-result majority.
enum { NAT_RESULT_CAP = 1 };
typedef struct { GCHead gc; NativeFn fn; uint8_t flags; } Native;

// A bound foreign function: the symbol and its types are resolved at bind time,
// so a call does no parsing.  args[] holds one F_* type per parameter.
typedef struct {
    GCHead gc;
    uint8_t ret;
    uint16_t nargs;
    void *fn;
    uint8_t args[];
} FFun;

// Ctypes describe a C layout; cdata is a value of one.  Built-in ctypes are
// immortal statics, so pointer equality is type identity; struct, union and
// array types are created per constructor call.  A cdata carries its payload
// inline.

// The scalar kinds first, then the aggregate kinds.
enum { CT_F32, CT_F64, CT_I8, CT_U8, CT_I16, CT_U16, CT_I32, CT_U32,
       CT_I64, CT_U64, CT_PTR, CT_STRUCT, CT_VOID, CT_FN, CT_STR, CT_BOOL,
       CT_ARRAY, CT_UNION };

typedef struct CType CType;
typedef struct { Str *name; uint32_t offset; const CType *type; } CField;
struct CType {
    GCHead gc;
    uint8_t ct;        // CT_*
    uint16_t nfields;  // aggregate fields, or fn arguments
    uint32_t size, align;
    CField *fields;    // struct/union fields
    const CType *base; // pointers: pointed-to type; arrays: element type
    uint8_t *sig;      // CT_FN only: sig[0] is the return F_*, sig[1..] the args
    uint32_t n;        // CT_ARRAY only: fixed element count (never runtime data)
};

typedef struct {
    GCHead gc;
    const CType *ct;
    Value fin;       // ffi.gc finalizer: a callable, or NIL
    uint8_t data[];
} CData;

// A reference into another object's storage: an aggregate field, a pointer or
// array element.  It owns no payload; `ptr` addresses memory kept alive by
// `owner`.  A reference is a Value like any other cdata (type() == "cdata"),
// and every get/set/sizeof/cast path dispatches on the object kind.
enum {
    CDREF_READONLY = 1,     // const field or global
    CDREF_EXTERNAL = 2,     // memory not owned by `owner`
    CDREF_ARRAY     = 4,    // an array element
    CDREF_FIELD     = 8     // a struct/union field
};

typedef struct {
    GCHead gc;
    const CType *ct;
    Value owner;     // the object whose storage `ptr` points into, or NIL
    uint8_t *ptr;    // start of the referenced object
    uint8_t flags;
} CDataRef;

static inline bool isCdata(Value v) {
    return isObj(v) && (((GCHead *)asObj(v))->kind == O_CD ||
                        ((GCHead *)asObj(v))->kind == O_CDV);
}
