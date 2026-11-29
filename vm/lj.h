// lj — the VM contract: NaN-boxed values, object layouts, frames, and the
// interfaces between interpreter, collector, loader, natives and FFI (PLAN.md).

#pragma once

#include <setjmp.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

#include "platform.h"

#define LJ_STACK      (1u << 20)   // total register stack slots
#define LJ_MAXFRAMES  65536        // interpreted frames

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

static inline Value numCanonical(double d) {
    return num(numCanonicalDouble(d));
}

enum {
    // Interned string, table, closure, native, prototype, upvalue, bound
    // foreign function, ctype, owned cdata, cdata reference, value struct;
    // 0 is a free slot.
    O_FREE = 0, O_STR, O_TAB, O_CLO, O_NAT, O_PRO, O_UPV, O_FFN,
    O_CT, O_CD, O_CDV, O_VSTRUCT
};

typedef struct GCHead {
    uint8_t kind;      // O_*
    uint8_t mark;      // sticky epoch mark (0 = young, gcEpoch = old)
    uint8_t flags;     // GCF_*
    uint32_t aux;      // large-object requested size
} GCHead;

_Static_assert(sizeof(GCHead) == 8, "GCHead is 8 bytes");

// The union promotes the header fields into each object, so `s->kind` works,
// and `&o->head` is the GCHead the collector takes.
#define OBJ_HEADER \
    union { \
        GCHead head; \
        GCHead gc; \
        struct { \
            uint8_t kind, mark, flags; \
            uint32_t aux; \
        }; \
    }

enum { GCF_REMEMBERED = 1, GCF_LARGE = 2, GCF_STATIC = 4, GCF_FINLIST = 8 };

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
    Value mmindex;     // cached __index value; maintained by every store
};

enum { TB_SEALED = 1, TB_FROZEN = 2 };
enum {
    MMB_INDEX = 1, MMB_NEWINDEX = 2, MMB_CALL = 4, MMB_EQ = 8,
    MMB_LEN = 16, MMB_ARITH = 32, MMB_CONCAT = 64, MMB_CMP = 128
};

// Helper-kind arguments: arithSlow's kind, bitSlow's op and cmpSlow's op are
// these numbers.
enum { A_ADD, A_SUB, A_MUL, A_DIV, A_IDIV, A_MOD, A_POW };
enum { CMP_LT, CMP_GE, CMP_LE, CMP_GT, CMP_EQ, CMP_NE };
enum { BIT_BAND, BIT_BOR, BIT_BXOR, BIT_SHL, BIT_SHR, BIT_SAR };

typedef struct Proto {
    OBJ_HEADER;
    uint8_t numparams, isvararg, framesize;
    uint16_t nupvals;
    uint32_t nk, ncode;
    int16_t *uvdesc;           // local slot >= 0, parent upvalue -n-1
    Value *k;
    uint32_t *code, *hint, *lines, *cols;
    Str *name;
    uint32_t jtrace;           // installed function-entry root trace, 0 = none
} Proto;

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

typedef struct { OBJ_HEADER; NativeFn fn; } Native;

typedef struct CType CType;

// A bound foreign function: resolved at bind time.  fnct is the CT_FN ctype it
// was bound from: it keeps the per-argument ctypes a signature byte cannot
// express (a ffi.ptr(value struct) parameter marshals, a plain F_PTR does not).
typedef struct {
    OBJ_HEADER;
    uint8_t ret;
    uint16_t nargs;
    void *fn;
    const CType *fnct;
    uint8_t args[];
} FFun;

// Ctypes describe C layouts; cdata is a value of one.  CT_VSTRUCT is the value
// struct's private packed layout: sizeof/alignof/offsetof and any address are
// errors (PLAN.md §FFI).
enum { CT_F32, CT_F64, CT_I8, CT_U8, CT_I16, CT_U16, CT_I32, CT_U32,
       CT_I64, CT_U64, CT_PTR, CT_STRUCT, CT_VOID, CT_FN, CT_STR, CT_BOOL,
       CT_ARRAY, CT_UNION, CT_VSTRUCT };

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

typedef struct {
    OBJ_HEADER;
    const CType *ct;
    Value owner;
    uint8_t *ptr;
} CDataRef;

// A value struct (PLAN.md §FFI): identity, mutable, fields packed in
// declaration order with no padding.  An owning object stores its bytes inline
// after the header; a view (a nested field read) points into its owner's
// storage and keeps owner alive.
typedef struct {
    OBJ_HEADER;
    const CType *ct;   // CT_VSTRUCT
    Value owner;       // NIL for an owner, the root object for a view
    uint8_t *data;     // packed field bytes
} VStruct;

static inline bool isCdata(Value v) {
    return isObj(v) && (((GCHead *)asObj(v))->kind == O_CD ||
                        ((GCHead *)asObj(v))->kind == O_CDV);
}

// One interpreted frame: registers at base[r], results at func[0..].  For a
// vararg callee base sits above the actuals (PUC 5.1 scheme), so
// base - func - 1 is the live vararg count.  pc is the instruction being
// executed; a suspended frame resumes at pc + 1.  end and hb are copies of
// base + framesize and hint - code - 4 so a return and a hint access do not
// chase cl->p.  The interpreter is a musttail chain of per-op handlers
// (vm/interp.c), so the frame holds no resume information beyond this.
typedef struct Frame {
    Closure *cl;
    const uint32_t *pc;
    Value *base;
    Value *func;       // the call slot: results land at func[0..]
    Value *end;        // base + cl->p->framesize, the frame's G.top
    uintptr_t hb;      // hint - code - 4: hint[i] = *(uint32_t *)(hb + pc + 4)
    int32_t nres;      // requested results; -1 = all
} Frame;

// A compiled trace (PLAN.md "Trace runtime").  Not a GC object: the collector
// marks the constants and the patched prototype through traceMarkGC.
#define LJ_MAXTRACE 4096

// A trace with this pc is a function-entry root trace: it is not patched into
// the bytecode, it is entered from the CALL handler for its recorded closure.
#define LJ_TRACE_ROOT 0xFFFFFFFFu

typedef struct Trace {
    uint8_t *mcode;         // executable code, page aligned
    uint32_t mcsize;
    Proto *proto;           // prototype whose loop op is patched (marked)
    uint32_t pc;            // patched instruction index, or LJ_TRACE_ROOT
    uint32_t origIns;       // the original loop op word
    uint32_t *snap;         // snapshot blob, ABI words
    uint32_t *snapOff;      // per-exit offset into snap
    uint32_t nsnap, nexit;
    uint32_t *exits;        // per-exit counters
    uint32_t *exitOff;      // per-exit stub offsets (patchable jmp sites)
    uint32_t *sides;        // side trace installed for each exit (0 = none)
    uint32_t entries;       // times the trace was entered
    uint32_t exitsTotal;    // times it exited (any exit)
    uint32_t nconst;
    Value *consts;
    Value rootClo;          // root trace: the closure it was recorded for
    uint16_t rootNargs;     // root trace: the call arity it was recorded with
    uint32_t entryOff;      // C entry (prologue) offset in mcode
    uint32_t bodyOff;       // body entry: LINK target (no prologue)
    uint32_t ssize;         // fixed frame bytes the prologue reserves
    uint32_t nlinkers;      // traces with a LINK into this one (pin it)
    uint32_t parent, pexit; // side trace: parent trace and its exit
    uint8_t isSide;
    uint8_t used;
} Trace;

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
    int nativeRetCap;                // result capacity at the current native call

    // --- tracing (vm/trace.c) ---
    uint16_t hotcount[64];      // loop hot counters, keyed by (pc >> 2) & 63
    uint16_t hotcallCount[64];  // call hot counters, keyed by proto code
    uint16_t hotloop;           // LJ_HOTLOOP: iterations between hot events
    uint16_t hotcall;           // LJ_HOTCALL: calls between function hot events
    int traceBaseFrame;         // frame index a running trace started from
    uint8_t jitOn;              // LJ_JIT: 0 = never record
    uint8_t jitPaused;          // nonzero while an embedded image is loading
    uint8_t jitlog;             // LJ_JITLOG: 1 events, 2 also IR dumps
    uint8_t recording;          // a recorder session is active
    uint8_t inRecorder;         // inside a recorder hook (never record it)
    int traceDepth;             // traces live on the C stack
    uint32_t curTrace;          // trace being executed (for traceExit)
    Value traceFn;              // TRACE bundle table (rooted)
    Value traceStart, traceIns; // its start/ins hooks (rooted)
    Trace traces[LJ_MAXTRACE];
} GState;

extern GState G;

// Generated from src/ops.lua by `genops` (see the ISA contract there).
#include "target/ops.h"

typedef enum {
#define OP(name, a, b, c, f) OP_##name,
    LJ_OPS(OP)
#undef OP
    OP__MAX = OP_COUNT
} OpCode;

// The whole FFI contract lives in vm/ffi.h; including it here keeps every VM
// unit on one header without a second layout definition.
#include "ffi.h"

void gcInit(void *stackBottom);
void *gcAlloc(size_t size, uint8_t kind);
void *gcAllocZeroed(size_t size, uint8_t kind);
void gcCollect(void);
size_t gcTotalBytes(void);
extern size_t gcDebt, gcSideBytes;
extern uint8_t gcEpoch;
void gcSideOwnerAdd(void *obj);

static inline bool gcMarked(const GCHead *o) { return o->mark == gcEpoch; }
static inline void gcSideAlloc(size_t bytes) { gcSideBytes += bytes; gcDebt += bytes; }
static inline void gcSideFree(size_t bytes) {
    if (gcSideBytes > bytes) gcSideBytes -= bytes; else gcSideBytes = 0;
}
static inline void gcSideRealloc(size_t oldBytes, size_t newBytes) {
    if (newBytes > oldBytes) gcSideAlloc(newBytes - oldBytes);
    else gcSideFree(oldBytes - newBytes);
}

// Generational barrier: an old parent that starts pointing at a young child.
void gcBarrier(GCHead *parent, Value child);
static inline void gcSet(GCHead *parent, Value *slot, Value v) {
    *slot = v;
    if (isObj(v) && __builtin_expect(parent->mark == gcEpoch, 0))
        gcBarrier(parent, v);
}

void gcMarkValue(Value v);
void gcMarkObj(void *p);

void gcRoot(Value *slot);
void gcAtMark(void (*fn)(void));
void gcAtSweep(void (*fn)(void));
void gcAtShutdown(void (*fn)(void));
void gcFinalizerArm(CData *c, bool armed);
void gcDrainFinalizers(void);
void gcShutdown(void);
void interpMarkRoots(void);

// Table stores funnel through this so the barrier has one home.
static inline void tableStore(Table *t, Value *slot, Value v) {
    gcSet(&t->head, slot, v);
}

Value newStr(const char *s, uint32_t len);   // interns/copies
Value str(const char *z);
void strInternOOM(void);                     // interns "out of memory" early

static inline Str *asStr(Value v) { return (Str *)asObj(v); }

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
    // One double->integer conversion is enough: small positive integers are the
    // overwhelmingly common key, and a 64-bit conversion covers the range test.
    int64_t i = (int64_t)d;
    if ((double)i != d || i < 1 || i > UINT32_MAX) return false;
    *out = (uint32_t)i;
    return true;
}

// True when the array part owns `k`; a hash node with that key is stale.
static inline bool shadowedHashKey(Table *t, Value k) {
    uint32_t ai;
    return arrayKey(k, &ai) && ai <= t->asize;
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
    if (arrayKey(k, &i) && i <= t->asize) return t->arr[i - 1];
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
int ljRunFrame(Closure *cl, Value *func, int nargs, int32_t nres);

// interp.c: the frame count at the active C-level interpreter run's entry.  A
// longjmp skips interpRun's epilogue, so a setjmp-based error handler that
// resumes inside an interpreter run saves and restores this around its call.
int ljRunBase(void);
void ljSetRunBase(int base);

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
extern Value ljObjTypeName[O_VSTRUCT + 1];
extern NativeFn ljTypeNativeFn;
static inline Value ljTypeName(Value v) {
    if (isObj(v)) return ljObjTypeName[((GCHead *)asObj(v))->kind];
    if (isNum(v)) return ljTypeStrs[1];
    if (v == NIL) return ljTypeStrs[0];
    return ljTypeStrs[2];
}

// main.c: runs the embedded compiler bundle on demand and installs G.compilerFn.
void loadCompilerBundle(void);
// main.c: loads the embedded TRACE bundle on the first hot loop.
void loadTraceBundle(void);

// --- trace runtime (vm/trace.c) -------------------------------------------

void traceInit(void);                    // env-dependent state, GC mark hook
bool traceHotloop(const uint32_t *pc);   // loop hot counter fired; pc = op + 1
int traceRecordIns(uint32_t pcIndex);    // call TRACE.ins: 0 continue, 1 stop, 2 abort
uint32_t traceEnter(uint32_t traceno, Value *base);
Frame *traceRecordedFrame(void);
void traceFlushAll(void);
Value traceVmTable(void);                // the private `vm` table for the bundle

// func.c: the pooled scratch depth pcall checkpoints across a longjmp.
size_t ljScratchDepth(void);
void ljScratchRestore(size_t depth);

// A native implementation macro, used by lib.c and ffi.c.
#define NAT(name) static int name(Value *args, int nargs, Value *ret)
#define NAT_PUB(name) int name(Value *args, int nargs, Value *ret)
#define ARG(i) ((i) < nargs ? args[i] : NIL)
#define RET(i, v) ret[i] = (v)

static inline Native *newNative(NativeFn fn) {
    Native *n = gcAlloc(sizeof(Native), O_NAT);
    n->fn = fn;
    return n;
}
