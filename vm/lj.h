// lj — the whole VM contract: values, object layouts, global state, and the
// interfaces between the interpreter, collector, loader, natives and FFI.
//
// Values are NaN-boxed doubles (PLAN.md "Values and objects"): a QNAN pattern
// holds a tag, or with the sign bit set a 48-bit object pointer.  All numbers
// are doubles; there is no integer subtype.  Strings are interned, so Value
// equality is string equality after kind checks.
//
// Every heap object starts with a GCHead.  The current collector also needs a
// size class and a heap-list link; phase 3 replaces gc.c/gc_mark.c and shrinks
// this header to the 8-byte form in PLAN.md.  O_FREE is 0 so a zeroed slot is a
// free slot.

#pragma once

#include <setjmp.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "platform.h"

// Boundary asserts are opt-in (-DLJ_VALUE_ASSERTS=1); default off.
#ifndef LJ_VALUE_ASSERTS
#define LJ_VALUE_ASSERTS 0
#endif

// --- configuration ---------------------------------------------------------

#define LJ_STACK      (1u << 20)   // total register stack slots
#define LJ_MAXFRAMES  65536        // interpreted frames
#define LJ_HOT_DEFAULT  200
#define LJ_HOT2_DEFAULT 2000

// The JIT is x86-64 SysV only.  Phase 2 has no machine-code backend; the macro
// exists so tierUp and the stdlib can ask.
#if defined(__x86_64__) && (defined(__linux__) || defined(__APPLE__))
#define LJ_JIT 1
#else
#define LJ_JIT 0
#endif

// --- values ----------------------------------------------------------------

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

#if defined(__GNUC__)
__attribute__((returns_nonnull))
#endif
static inline void *asObj(Value v)  { return (void *)(uintptr_t)(v & PAYL); }
static inline Value  obj(void *p)    { return SIGN | QNAN | (uint64_t)(uintptr_t)p; }

// No double carrying QNAN's pattern may enter the Value domain, so every double
// from outside (strtod, a foreign return, a cdata load) is canonicalised first.
#define NUM_CANON_NAN 0x7FF8000000000000ULL

static inline bool ljIsNaN(double d) {
    union { double d; Value u; } c = { d };
    return (c.u & 0x7FF0000000000000ULL) == 0x7FF0000000000000ULL
        && (c.u & 0x000FFFFFFFFFFFFFULL) != 0;
}

static inline double numCanonicalDouble(double d) {
    return ljIsNaN(d) ? asNum(NUM_CANON_NAN) : d;
}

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

// --- objects ---------------------------------------------------------------

enum {
    O_FREE = 0,   // must stay 0
    O_STR,        // interned string
    O_TAB,        // table
    O_CLO,        // closure
    O_NAT,        // native function
    O_PRO,        // compiled prototype
    O_UPV,        // upvalue (never stored in a Value)
    O_FFN,        // bound foreign function
    O_CT,         // ctype
    O_CD,         // cdata with inline payload
    O_CDV         // cdata reference (typed view of other storage)
};

typedef struct GCHead {
    uint8_t kind;      // O_*
    uint8_t mark;      // collector mark bit
    uint8_t flags;     // object flags (GCF_* in phase 3)
    uint8_t gcClass;   // collector size class; phase 3 removes
    uint32_t aux;      // spare; phase 3 uses it
    struct GCHead *gcNext;   // heap-list link; phase 3 removes
} GCHead;

// The anonymous union promotes the header fields into each object, so `s->kind`
// works, and `&o->head` is the GCHead the collector takes.
#define OBJ_HEADER \
    union { \
        GCHead head; \
        struct { \
            uint8_t kind, mark, flags, gcClass; \
            uint32_t aux; \
            struct GCHead *gcNext; \
        }; \
    }

// Object flags (phase 3 will define GCF_REMEMBERED etc. here).
#define GCF_REMEMBERED 1

static inline uint8_t kindOf(Value v) { return isObj(v) ? ((GCHead *)asObj(v))->kind : 0xFF; }
static inline bool isKind(Value v, uint8_t k) { return isObj(v) && ((GCHead *)asObj(v))->kind == k; }

typedef struct {
    OBJ_HEADER;
    uint32_t len, hash;
    char data[];       // inline bytes; not NUL-terminated
} Str;

typedef struct Node { Value key, val; } Node;
typedef struct Table Table;

struct Table {
    OBJ_HEADER;
    uint8_t tflags;    // TB_SEALED | TB_FROZEN
    uint8_t mmabsent;  // MMB_*: cached "no such metamethod"
    uint32_t asize;    // array border: keys 1..asize are in arr
    uint32_t acap;     // array capacity
    uint32_t hmask;    // hash capacity - 1 (node == NULL when absent)
    uint32_t hcount;   // occupied hash nodes, including nil-valued ones
    Value *arr;
    Node *node;
    struct Table *meta;
};

enum { TB_SEALED = 1, TB_FROZEN = 2 };
enum {
    MMB_INDEX = 1, MMB_NEWINDEX = 2, MMB_CALL = 4, MMB_EQ = 8,
    MMB_LEN = 16, MMB_ARITH = 32, MMB_CONCAT = 64, MMB_CMP = 128
};

typedef struct Rbo Rbo;   // phase 5; declared so Proto can name it

typedef struct Proto {
    OBJ_HEADER;
    uint8_t numparams, isvararg, framesize, pflags;
    uint16_t nupvals;
    uint32_t nk, ncode, ncallsites;
    int16_t *uvdesc;           // local slot >= 0, parent upvalue -n-1
    Value *k;
    uint32_t *code, *hint, *lines, *cols;
    Str *name;
    Value *cfb;                // one callee observation per call site
    int32_t hot;
    uint8_t recompiles;
    struct Rbo *rbo, *rboOld;
} Proto;

enum { PF_NOOPT = 1, PF_HASFNEW = 2 };

typedef struct Upval {
    OBJ_HEADER;
    Value *v;         // stack slot while open, &closed after
    Value closed;
    struct Upval *next;
} Upval;

typedef struct Closure {
    OBJ_HEADER;
    Proto *p;
    Upval *uv[];
} Closure;

typedef int (*NativeFn)(Value *args, int nargs, Value *ret);

typedef struct { OBJ_HEADER; NativeFn fn; uint8_t nflags; } Native;

// A bound foreign function: resolved at bind time.
typedef struct {
    OBJ_HEADER;
    uint8_t ret;
    uint16_t nargs;
    void *fn;
    uint8_t args[];
} FFun;

// Ctypes describe C layouts; cdata is a value of one.  Phase 4 canonicalizes
// aggregate ctypes; phase 2 keeps the current allocation scheme.
enum { CT_F32, CT_F64, CT_I8, CT_U8, CT_I16, CT_U16, CT_I32, CT_U32,
       CT_I64, CT_U64, CT_PTR, CT_STRUCT, CT_VOID, CT_FN, CT_STR, CT_BOOL,
       CT_ARRAY, CT_UNION };

typedef struct CType CType;
typedef struct { Str *name; uint32_t offset; const CType *type; } CField;
struct CType {
    OBJ_HEADER;
    uint8_t ct;
    uint16_t nfields;
    uint32_t size, align;
    CField *fields;
    const CType *base;
    uint8_t *sig;
    uint32_t n;
};

typedef struct {
    OBJ_HEADER;
    const CType *ct;
    Value fin;         // ffi.gc finalizer, or NIL
    uint8_t data[];
} CData;

enum {
    CDREF_READONLY = 1,
    CDREF_EXTERNAL = 2,
    CDREF_ARRAY    = 4,
    CDREF_FIELD    = 8
};

typedef struct {
    OBJ_HEADER;
    const CType *ct;
    Value owner;
    uint8_t *ptr;
    uint8_t rflags;
} CDataRef;

static inline bool isCdata(Value v) {
    return isObj(v) && (((GCHead *)asObj(v))->kind == O_CD ||
                        ((GCHead *)asObj(v))->kind == O_CDV);
}

// --- frames and global state ----------------------------------------------

// One interpreted frame.  Registers live in G.stack at base[r].  The call site
// slot is func (the caller's R[a]); results are written to func+1.  For a
// vararg callee, base is shifted above the actuals (PUC 5.1 scheme), so
// base - func - 1 is the live vararg count.  pc is the instruction being
// executed (for tracebacks and deopt); a suspended frame resumes at pc + 1.
typedef struct Frame {
    Closure *cl;
    const uint32_t *pc;
    Value *base;
    Value *func;
    int32_t nres;      // requested results; -1 = all
    uint8_t inrbo;
} Frame;

typedef struct GState {
    Value stack[LJ_STACK];
    Value *top;                  // first live slot above the current frame
    Frame frames[LJ_MAXFRAMES];
    int nframes;
    Frame *frame;                // &frames[nframes-1], or NULL

    Value globals;
    Upval *openupval;            // sorted by stack address, descending
    Value nextFn, ipairsAux, compilerFn;

    jmp_buf *errJmp;
    Value errValue;

    int callDepth;
    int nativeRetCap;            // result capacity at the current native call
    int tier, hot, hot2, jitLog;
    int tierBusy;
} GState;

extern GState G;

// --- opcodes ---------------------------------------------------------------

// Generated from src/ops.lua by `genops` (see the ISA contract there).
#include "target/ops.h"

typedef enum {
#define OP(name, a, b, c, f) OP_##name,
    LJ_OPS(OP)
#undef OP
    OP__MAX = OP_COUNT
} OpCode;

// --- FFI -----------------------------------------------------------------

int callForeign(FFun *f, Value *args, int nargs, Value *ret, int nres);

// Shared metatable providing __call (construction) for every ctype; rooted by
// openLibs.  Phase 4 replaces this with the canonical ctype registry.
extern Value ctypeMetaTab;

// --- collector interface (phase 3 replaces gc.c/gc_mark.c) -----------------

void gcInit(void *stackBottom);
void *gcAlloc(size_t size, uint8_t kind);
void *gcAllocZeroed(size_t size, uint8_t kind);
void gcCollect(void);
extern size_t heapCount, gcThreshold;
extern size_t gcSideBytes, gcSideThreshold;
size_t gcTotalBytes(void);

static inline void gcSideAlloc(size_t bytes) { gcSideBytes += bytes; }
static inline void gcSideFree(size_t bytes) {
    if (gcSideBytes > bytes) gcSideBytes -= bytes; else gcSideBytes = 0;
}
static inline void gcSideRealloc(size_t oldBytes, size_t newBytes) {
    if (newBytes > oldBytes) gcSideAlloc(newBytes - oldBytes);
    else gcSideFree(oldBytes - newBytes);
}
void gcSideOwnerAdd(void *obj);

static inline void gcReserve(void) {
    if (heapCount >= gcThreshold || gcSideBytes >= gcSideThreshold) gcCollect();
}

static inline void gcSet(Value *slot, Value v) { *slot = v; }

// The write barrier: a plain store under mark-sweep.  Phase 3 implements it.
static inline void gcBarrier(GCHead *parent, Value child) {
    (void)parent;
    (void)child;
}

// Table stores funnel through this so the barrier has one home.
static inline void tableStore(Table *t, Value *slot, Value v) {
    gcBarrier(&t->head, v);
    *slot = v;
}

void gcRoot(Value *slot);
void gcPushRoot(void *obj);
void gcPopRoot(void);
size_t gcRootDepth(void);
void gcRootSetDepth(size_t depth);
void gcAtMark(void (*fn)(void));
void gcAtSweep(void (*fn)(void));
void gcAtShutdown(void (*fn)(void));
void gcMark(Value v);
void gcMarkObj(void *p);
void gcDrainFinalizers(void);
void gcShutdown(void);

// --- strings ---------------------------------------------------------------

Value newStr(const char *s, uint32_t len);   // interns/copies
Value str(const char *z);
void strInternOOM(void);                     // interns "out of memory" early

static inline Str *asStr(Value v) { return (Str *)asObj(v); }

// --- tables ----------------------------------------------------------------

Table *newTable(void);
Table *newTablePrealloc(uint32_t arrayHint, uint32_t hashHint);
void tabSet(Table *t, Value key, Value v);
Value tabGet(Table *t, Value key);
double tabLen(Table *t);
void tabSetListPrefix(Table *t, const Value *src, int n, int stride);
void tabSetList(Table *t, uint32_t start, const Value *src, int n, int stride);

static inline Value normKey(Value k) { return isNum(k) && asNum(k) == 0 ? num(0) : k; }

static inline bool arrayKey(Value k, uint32_t *out) {
    if (!isNum(k)) return false;
    double d = asNum(k);
    if (d < 1 || d > UINT32_MAX) return false;
    uint32_t i = (uint32_t)d;
    if ((double)i != d) return false;
    *out = i;
    return true;
}

static inline uint32_t hashValue(Value k) {
    if (isKind(k, O_STR)) return ((Str *)asObj(k))->hash;
    uint64_t x = k;
    x ^= x >> 33; x *= 0xFF51AFD7ED558CCDULL; x ^= x >> 33;
    return (uint32_t)x;
}

// The node for k: the one holding it, or the first free one.
static inline Node *findNode(Node *node, uint32_t hmask, Value k) {
    uint32_t i = hashValue(k) & hmask;
    while (!isNil(node[i].key) && node[i].key != k) i = (i + 1) & hmask;
    return &node[i];
}

static inline Value tabGetRaw(Table *t, Value k) {
    uint32_t i;
    if (arrayKey(k, &i) && i <= t->asize) {
        Value v = t->arr[i - 1];
        if (!isNil(v)) return v;
    }
    if (!t->node || isNil(k)) return NIL;
    return findNode(t->node, t->hmask, normKey(k))->val;
}

// --- metamethods and conversions ------------------------------------------

enum { MM_INDEX, MM_NEWINDEX, MM_CALL, MM_EQ, MM_LT, MM_LE, MM_LEN,
       MM_CONCAT, MM_UNM, MM_TOSTRING, MM_ADD, MM_SUB, MM_MUL, MM_DIV,
       MM_IDIV, MM_MOD, MM_POW };
#define NMM 17

extern Value mmName[NMM + 1];

void initMeta(void);
Value getmeta(Value v, int mm);
Value tableIndex(Value t, Value k);
void newindex(Value t, Value k, Value v);
Value metaBin(int mm, Value x, Value y, const char *what);
Value call1(Value fn, Value a, Value b);

bool coerce(Value v, double *out);
double toNum(Value v, const char *what);
int64_t toInt(Value v, const char *what);
const char *toStr(Value v, char *buf, uint32_t *len);
void writeValue(FILE *f, Value v);
Str *checkStr(Value v, const char *what);
Table *checkTab(Value v, const char *what);

// --- calls, errors, frames ------------------------------------------------

Closure *newClosure(Proto *proto);
Upval *findUpval(Value *slot);
void closeUpvals(Value *level);
void ljPushFrame(Closure *cl, Value *func, int nargs, int32_t nres);
int ljRunFrame(Closure *cl, Value *func, int nargs, int32_t nres);
int interpLoop(int baseFrames);
void interpMarkRoots(void);
void tierUp(Proto *p, const uint32_t *pc);

int call(Value fn, Value *args, int nargs, Value *ret, int nres);
int callBound(Value fn, Value *args, int nargs, Value *ret, int nres, int cap);
void callDepthEnter(void);
void callDepthLeave(void);

__attribute__((noreturn)) void throwValue(Value v);
__attribute__((noreturn)) void fail(const char *msg);

// --- loader ---------------------------------------------------------------

Proto *readImage(const uint8_t *data, size_t size);
void tagProto(Proto *p, const char *name);
Value toBytecode(Value src, Value name, Value *err);
int nativeLoad(Value *args, int nargs, Value *ret);
int nativeLoadBc(Value *args, int nargs, Value *ret);

// --- natives --------------------------------------------------------------

Value openLibs(void);

// The seven interned type() names and the per-kind table; only openLibs writes
// them, and it roots every name.
extern Value ljTypeStrs[7];
extern Value ljObjTypeName[O_CDV + 1];
extern NativeFn ljTypeNativeFn;
static inline Value ljTypeName(Value v) {
    if (isObj(v)) return ljObjTypeName[((GCHead *)asObj(v))->kind];
    if (isNum(v)) return ljTypeStrs[1];
    if (v == NIL) return ljTypeStrs[0];
    return ljTypeStrs[2];
}

// main.c: runs the embedded compiler bundle on demand and installs G.compilerFn.
void loadCompilerBundle(void);

// func.c: the pooled scratch depth pcall checkpoints across a longjmp.
size_t ljScratchDepth(void);
void ljScratchRestore(size_t depth);

// FFI natives live in ffi_natives.c; phase 4 consolidates them.
int nativeFfiLib(Value *args, int nargs, Value *ret);
int nativeFfiCopy(Value *args, int nargs, Value *ret);
int nativeFfiFill(Value *args, int nargs, Value *ret);
int nativeFfiFn(Value *args, int nargs, Value *ret);
int nativeFfiStruct(Value *args, int nargs, Value *ret);
int nativeFfiGc(Value *args, int nargs, Value *ret);
int nativeFfiSizeof(Value *args, int nargs, Value *ret);
int nativeFfiString(Value *args, int nargs, Value *ret);
int nativeFfiAddr(Value *args, int nargs, Value *ret);
int nativeNewCdata(Value *args, int nargs, Value *ret);
#if LJ_FFI_COMPAT
int nativeFfiCTypeof(Value *args, int nargs, Value *ret);
int nativeFfiCTypeInfo(Value *args, int nargs, Value *ret);
int nativeFfiFieldOffset(Value *args, int nargs, Value *ret);
#endif

// A native implementation macro, used by lib.c and ffi_natives.c.
#define NAT(name) static int name(Value *args, int nargs, Value *ret)
#define NAT_PUB(name) int name(Value *args, int nargs, Value *ret)
#define ARG(i) ((i) < nargs ? args[i] : NIL)
#define RET(i, v) ret[i] = (v)

static inline Native *newNative(NativeFn fn) {
    Native *n = gcAlloc(sizeof(Native), O_NAT);
    n->fn = fn;
    n->nflags = 0;
    return n;
}
