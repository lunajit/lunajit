// lj — the tail-call interpreter: one preserve_none function per opcode, chained
// by musttail returns (PLAN.md "Interpreter").  base, pc, k, disp and ins stay in
// registers across a dispatch; every fallback that can raise, reenter or allocate
// lives in a cold out-of-line function (vm/rt.h) reached from a few instructions
// of fast path.  Frames live in G.stack; per-pc IC payloads in Proto.hint.

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"
#include "rt.h"  // the interpreter's out-of-line slow paths

// --- dispatch --------------------------------------------------------------
// A handler runs with the registers pinned by preserve_none; the next handler
// is entered with a musttail return, so a run never grows the C stack.  The
// table is a struct so its own address can be a parameter without a
// self-referential function type.

#define LJ_HANDLER __attribute__((preserve_none))

typedef struct Dispatch_ Dispatch;
typedef LJ_HANDLER void Handler(Value *base, const uint32_t *pc,
                                const Value *k, Dispatch *disp, uint32_t ins);
typedef Handler *HandlerP;

struct Dispatch_ { HandlerP fn[256]; };

// The recording table: every entry is h_REC.  Installed for one run when a hot
// loop starts recording (see h_REC and the loop handlers).
static Dispatch recDisp;
static Dispatch normalDisp;

// One instruction word: ABC = op a b c, AD = op a d (16-bit).
#define OP_A(i) ((uint32_t)(i) >> 8 & 0xFFu)
#define OP_B(i) ((uint32_t)(i) >> 16 & 0xFFu)
#define OP_C(i) ((uint32_t)(i) >> 24)
#define OP_D(i) ((uint32_t)(i) >> 16)

#define LIKELY(x) __builtin_expect(!!(x), 1)
#define UNLIKELY(x) __builtin_expect(!!(x), 0)

#define HANDLER(name) \
    static LJ_HANDLER void h_##name(Value *base, const uint32_t *pc, \
                                    const Value *k, Dispatch *disp, uint32_t ins)

// The canonical frame pointer is G.frame, read again after any call that can
// switch frames.  pc points at the instruction after `ins`; a saved frame pc
// names the instruction itself, so a suspended frame resumes at pc + 1.
#define SAVEPC() (G.frame->pc = pc - 1)

#define NEXT() do { \
        uint32_t i_ = *pc; \
        __attribute__((musttail)) \
        return disp->fn[i_ & 0xFF](base, pc + 1, k, disp, i_); \
    } while (0)

// Enter the frame G.frame from its first instruction (after pushFrame).
#define NEXT_FRAME() do { \
        Frame *fr_ = G.frame; \
        base = fr_->base; \
        pc = fr_->pc; \
        k = fr_->cl->p->k; \
        NEXT(); \
    } while (0)

// Resume the frame G.frame at the instruction after its saved pc (a call or
// tail call returned into it).
#define NEXT_RESUME() do { \
        Frame *fr_ = G.frame; \
        base = fr_->base; \
        pc = fr_->pc + 1; \
        k = fr_->cl->p->k; \
        NEXT(); \
    } while (0)

// A comparison's paired JMP.  A plain JMP (a == 0) is folded into the compare;
// one with a close register runs as its own instruction so upvalues close.
#define PAIR_ENTER() do { \
        uint32_t j_ = *pc; \
        if (LIKELY((j_ & 0xFF00u) == 0)) pc += 1 + (int32_t)(j_ >> 16) - 0x8000; \
    } while (0)

// --- per-run state ---------------------------------------------------------
// baseFrames is the frame count at the C-level run's entry: the returning
// frame of that run exits to C (`return;`) instead of continuing the chain.
// Nested runs (callRec from a slow path, finalizers) save and restore it.

static int runBaseFrames;
static int runResult;      // result count reported to ljRunFrame

int ljRunBase(void) { return runBaseFrames; }
void ljSetRunBase(int base) { runBaseFrames = base; }

void interpMarkRoots(void) {
    // Scan every live frame's window: G.top can sit below a caller's end.
    Value *end = G.top;
    for (int i = 0; i < G.nframes; i++) {
        Frame *fr = &G.frames[i];
        Value *fend = fr->base + fr->cl->p->framesize;
        if (fend > end) end = fend;
    }
    if (end > G.stack + LJ_STACK) end = G.stack + LJ_STACK;
    for (Value *v = G.stack; v < end; v++) gcMarkValue(*v);
    for (int i = 0; i < G.nframes; i++) gcMarkObj(G.frames[i].cl);
    gcMarkValue(G.globals);
    gcMarkValue(G.nextFn);
    gcMarkValue(G.ipairsAux);
    gcMarkValue(G.compilerFn);
    gcMarkValue(G.errValue);
    gcMarkValue(G.traceFn);
    gcMarkValue(G.traceStart);
    gcMarkValue(G.traceIns);
    for (Upval *u = G.openupval; u; u = u->next) gcMarkObj(u);
}

// Frame setup for a vararg callee or when a limit is hit; the hot non-vararg
// case stays inline in pushFrame.
static LJ_SLOW Value *pushFrameSlow(Closure *cl, Value *func, int nargs) {
    Proto *p = cl->p;
    Value *base;
    if (p->isvararg) {
        // PUC 5.1 vararg layout: actuals stay put, fixed params are copied
        // above them, and registers start after that.
        int actual = nargs;
        if (actual < p->numparams) {
            for (int i = actual; i < p->numparams; i++) func[1 + i] = NIL;
            actual = p->numparams;
        }
        base = func + 1 + actual;
        if (base + p->framesize > G.stack + LJ_STACK) fail("stack overflow");
        for (int i = 0; i < p->numparams; i++) base[i] = func[1 + i];
    } else {
        base = func + 1;
        for (int i = nargs; i < p->numparams; i++) base[i] = NIL;
    }
    if (base + p->framesize > G.stack + LJ_STACK) fail("stack overflow");
    return base;
}

// Missing actuals are filled with nil; the loop is out of line because a call
// with every parameter supplied (the common case) must not carry its code.
static LJ_SLOW void fillParams(Value *base, int nargs, uint32_t numparams) {
    for (int i = nargs; i < (int)numparams; i++) base[i] = NIL;
}

static LJ_INLINE void pushFrame(Closure *cl, Value *func, int nargs, int32_t nres) {
    Proto *p = cl->p;
    Value *base;
    if (UNLIKELY(p->isvararg || G.nframes >= LJ_MAXFRAMES ||
                 func + 1 + nargs + p->framesize > G.stack + LJ_STACK)) {
        if (G.nframes >= LJ_MAXFRAMES) fail("stack overflow");
        if (func + 1 + nargs + p->framesize > G.stack + LJ_STACK) fail("stack overflow");
        base = pushFrameSlow(cl, func, nargs);
    } else {
        base = func + 1;
        if (UNLIKELY(nargs < p->numparams)) fillParams(base, nargs, p->numparams);
    }
    Frame *f = &G.frames[G.nframes++];
    f->cl = cl;
    f->pc = p->code;
    f->base = base;
    f->func = func;
    f->nres = nres;
    G.frame = f;
    G.top = base + p->framesize;
}

// One sorted list, descending by stack address; one compare decides whether anything closes.
static LJ_INLINE void closeAt(Value *level) {
    if (G.openupval && G.openupval->v >= level) closeUpvals(level);
}

// Multi-result returns and result padding move out of line so the handlers
// stay small; one result and no padding are the common cases.
static LJ_NOINLINE void moveResults(Value *dst, const Value *src, int n) {
    memmove(dst, src, (size_t)n * sizeof(Value));
}

static LJ_SLOW void padResults(Value *func, int n, int want) {
    for (int i = n; i < want; i++) func[i] = NIL;
}

// Finish a returning frame: move n results to func, pad/truncate to the
// requested count, and make the caller current.  Returns 1 at the C entry.
static LJ_INLINE int finishFrame(Value *src, int n) {
    Frame *f = G.frame;
    Value *func = f->func;
    int32_t want = f->nres;
    if (n == 1) func[0] = src[0];
    else if (n > 1) moveResults(func, src, n);
    G.nframes--;
    if (UNLIKELY(G.nframes == runBaseFrames)) {
        G.frame = G.nframes ? &G.frames[G.nframes - 1] : NULL;
        if (want > n) padResults(func, n, want);
        G.top = func + (want >= 0 && n < want ? want : n);
        return 1;
    }
    Frame *caller = &G.frames[G.nframes - 1];
    G.frame = caller;
    if (want >= 0) {
        if (want > n) padResults(func, n, want);
        G.top = caller->base + caller->cl->p->framesize;
    } else {
        G.top = func + n;
    }
    return 0;
}

// --- cold paths ------------------------------------------------------------
// Everything below runs with the frame's pc already saved, and takes the state
// it touches as arguments; none of it is on the hot path.

static LJ_SLOW double foriSlow(Value *base, uint32_t a) {
    double init = toNum(base[a], "'for' initial value must be a number");
    double limit = toNum(base[a + 1], "'for' limit must be a number");
    double step = toNum(base[a + 2], "'for' step must be a number");
    // FORL reads R[a]/R[a+2] directly, so a string bound must not survive.
    base[a] = num(init);
    base[a + 1] = num(limit);
    base[a + 2] = num(step);
    return step;
}

static LJ_SLOW Value unmSlow(Value x) {
    double v;
    if (coerce(x, &v)) return arithResult(x, x, -1, -v);
    return metaBin(MM_UNM, x, x, "attempt to negate a non-number");
}

static LJ_SLOW Value bnotSlow(Value x) {
    return bitResult(x, x, ~cdataToI64(x, "attempt to complement a non-number"));
}

// The generic iterator path for a specialized ITERN/ITERI that no longer
// matches its shape.  Layout is ITERC's: R[a-3] f, R[a-2] state, R[a-1] ctrl.
static LJ_SLOW void genIterSlow(Value *base, uint32_t a, uint32_t b) {
    Value fn = base[a - 3];
    Value args[2] = { base[a - 2], base[a - 1] };
    int want = (int)b - 1;
    if (want < 0) want = 0;
    Proto *p = G.frame->cl->p;
    G.top = base + p->framesize;
    int got = callBound(fn, args, 2, base + a, want, want);
    for (int i = got; i < want; i++) base[a + i] = NIL;
    // ITERL skips the generic control copy for ITERN/ITERI, so the fallback
    // has to perform it here or the next iteration would reuse the old control
    // and call the iterator with the same arguments forever.
    base[a - 1] = base[a];
    G.top = base + p->framesize;
}

static LJ_SLOW const uint32_t *isnextSlow(Value *base, uint32_t a,
                                          const uint32_t *target, uint32_t framesize) {
    uint32_t *word = (uint32_t *)target;
    uint32_t tin = *word;
    uint32_t top_ = tin & 0xFF;
    int can = a >= 3 && a < framesize;
    Value iter = can ? base[a - 3] : NIL;
    if (can && top_ == OP_ITERC && iter == G.nextFn && isKind(base[a - 2], O_TAB) &&
        isNil(base[a - 1]) && (((tin >> 16) & 0xFF) <= 3)) {
        *word = (tin & 0xFFFFFF00u) | OP_ITERN;
        base[a - 1] = num(0);
    } else if (can && top_ == OP_ITERC && iter == G.ipairsAux) {
        *word = (tin & 0xFFFFFF00u) | OP_ITERI;
        if (isNil(base[a - 1])) base[a - 1] = num(0);
    } else if (can && top_ == OP_ITERN) {
        // A later entry keeps the specialization while the shape still matches
        // and restores the generic iterator only on a mismatch (src/ops.lua).
        if (iter != G.nextFn || !isKind(base[a - 2], O_TAB) || !isNil(base[a - 1]))
            *word = (tin & 0xFFFFFF00u) | OP_ITERC;
    } else if (can && top_ == OP_ITERI && iter != G.ipairsAux) {
        *word = (tin & 0xFFFFFF00u) | OP_ITERC;
    }
    return target;
}

static LJ_SLOW void fnewSlow(Value *base, uint32_t a, Value proto) {
    Proto *np = (Proto *)asObj(proto);
    Closure *parent = G.frame->cl;
    Closure *n = newClosure(np);
    // Root the closure in the register before anything can allocate.
    base[a] = obj(n);
    for (uint32_t j = 0; j < np->nupvals; j++) {
        int16_t desc = np->uvdesc[j];
        n->uv[j] = desc >= 0 ? findUpval(base + (uint32_t)desc)
                             : parent->uv[(uint32_t)(-desc - 1)];
    }
}

static LJ_SLOW void setListSlow(Value *base, const Value *k, uint32_t a,
                                uint32_t b, uint32_t c) {
    uint32_t n = b ? b - 1 : (uint32_t)(G.top - (base + a + 1));
    uint32_t start = (uint32_t)asNum(k[c]);
    Table *t = checkTab(base[a], "SETLIST expects a table");
    tabSetList(t, start, base + a + 1, (int)n, 1);
}

static LJ_SLOW void varargTSlow(Value *base, uint32_t a) {
    Frame *fr = G.frame;
    Proto *p = fr->cl->p;
    int nva = (int)(fr->base - fr->func) - 1 - (int)p->numparams;
    if (nva < 0) nva = 0;
    Value *src = fr->func + 1 + p->numparams;
    Table *t = newTablePrealloc((uint32_t)nva, 1);
    base[a] = obj(t);
    tabSetListPrefix(t, src, nva, 1);
    tabSet(t, str("n"), num((double)nva));
}

// A call to a native, a bound foreign function or a value with __call.  The
// callee writes its results at base[a], the call slot.
static LJ_SLOW void callSlow(Value *base, uint32_t a, int nargs, int32_t want) {
    Proto *p = G.frame->cl->p;
    Value fn = base[a];
    int cap = (int)(G.stack + LJ_STACK - (base + a));
    if (cap < 0) cap = 0;
    int got;
    // A native writes at R[a..]; its argument list (b=0 may pass framesize)
    // must stay below top for the native's own nested calls.
    Value *argEnd = base + a + 1 + nargs;
    Value *newTop = base + p->framesize;
    if (argEnd > newTop) newTop = argEnd;
    G.top = newTop;
    if (isKind(fn, O_NAT)) {
        G.nativeRetCap = cap;
        got = ((Native *)asObj(fn))->fn(base + a + 1, nargs, base + a);
    } else {
        got = callBound(fn, base + a + 1, nargs, base + a, want, cap);
    }
    if (got < 0) got = 0;
    if (want < 0) {
        G.top = base + a + got;
    } else {
        for (int i = got; i < want; i++) base[a + i] = NIL;
        G.top = base + p->framesize;
    }
}

// A tail call to a non-closure: the frame is already popped.  Returns true
// when that frame was the C entry's, so the handler must return to interpRun.
static LJ_SLOW bool callTailSlow(Value *base, uint32_t a, int nargs) {
    Frame *fr = G.frame;
    Proto *p = fr->cl->p;
    Value fn = base[a];
    int32_t want = fr->nres;
    Value *func = fr->func;
    Value *oldbase = base;
    closeAt(base);
    G.nframes--;
    G.frame = G.nframes ? &G.frames[G.nframes - 1] : NULL;
    int cap = (int)(G.stack + LJ_STACK - func);
    if (cap < 0) cap = 0;
    int got;
    // Same as callSlow: the native's args are in the abandoned window and must
    // stay below top, including a b=0 list past framesize.
    Value *argEnd = oldbase + a + 1 + nargs;
    Value *newTop = oldbase + p->framesize;
    if (argEnd > newTop) newTop = argEnd;
    G.top = newTop;
    if (isKind(fn, O_NAT)) {
        G.nativeRetCap = cap;
        got = ((Native *)asObj(fn))->fn(oldbase + a + 1, nargs, func);
    } else {
        got = callBound(fn, oldbase + a + 1, nargs, func, want, cap);
    }
    if (got < 0) got = 0;
    if (want >= 0) for (int i = got; i < want; i++) func[i] = NIL;
    if (G.nframes == runBaseFrames) {
        G.top = func + (want >= 0 && got < want ? want : got);
        runResult = got;
        return true;
    }
    Frame *caller = &G.frames[G.nframes - 1];
    G.frame = caller;
    G.top = want < 0 ? func + got : caller->base + caller->cl->p->framesize;
    return false;
}

// --- move / constants ------------------------------------------------------

HANDLER(MOV) {
    base[OP_A(ins)] = base[OP_D(ins)];
    NEXT();
}

HANDLER(KGET) {
    base[OP_A(ins)] = k[OP_D(ins)];
    NEXT();
}

HANDLER(KSHORT) {
    base[OP_A(ins)] = num((double)(int16_t)(uint16_t)OP_D(ins));
    NEXT();
}

HANDLER(KPRI) {
    uint32_t d = OP_D(ins);
    base[OP_A(ins)] = d == 0 ? NIL : d == 1 ? FALSE : TRUE;
    NEXT();
}

HANDLER(KNIL) {
    uint32_t a = OP_A(ins), d = OP_D(ins);
    for (uint32_t i = a; i <= d; i++) base[i] = NIL;
    NEXT();
}

HANDLER(FUNCF) {
    // Function entry marker; Phase 3 arms the hot counter here.
    (void)k;
    (void)ins;
    NEXT();
}

// --- unary -----------------------------------------------------------------

HANDLER(NOT) {
    (void)k;
    base[OP_A(ins)] = boo(isFalsy(base[OP_D(ins)]));
    NEXT();
}

HANDLER(UNM) {
    (void)k;
    uint32_t a = OP_A(ins);
    Value x = base[OP_D(ins)];
    if (LIKELY(isNum(x))) {
        base[a] = num(-asNum(x));
        NEXT();
    }
    SAVEPC();
    base[a] = unmSlow(x);
    NEXT();
}

HANDLER(LEN) {
    (void)k;
    uint32_t a = OP_A(ins);
    Value x = base[OP_D(ins)];
    if (LIKELY(isKind(x, O_STR))) {
        base[a] = num(((Str *)asObj(x))->len);
        NEXT();
    }
    SAVEPC();
    base[a] = lenValue(x);
    NEXT();
}

HANDLER(BNOT) {
    (void)k;
    uint32_t a = OP_A(ins);
    Value x = base[OP_D(ins)];
    if (LIKELY(isNum(x))) {
        base[a] = bitResult(x, x, ~(int64_t)asNum(x));
        NEXT();
    }
    SAVEPC();
    base[a] = bnotSlow(x);
    NEXT();
}

// --- arithmetic ------------------------------------------------------------
// VV takes both operands from registers; VK has the constant on the right and
// KV on the left (src/ops.lua).

#define ARITH_VV(name, kind, EXPR) \
    HANDLER(name) { \
        (void)k; \
        uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins); \
        Value x = base[b], y = base[c]; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            base[a] = num(EXPR); \
            NEXT(); \
        } \
        SAVEPC(); \
        base[a] = arithSlow(kind, x, y); \
        NEXT(); \
    }

#define ARITH_VK(name, kind, EXPR) \
    HANDLER(name) { \
        uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins); \
        Value x = base[b], y = k[c]; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            base[a] = num(EXPR); \
            NEXT(); \
        } \
        SAVEPC(); \
        base[a] = arithSlow(kind, x, y); \
        NEXT(); \
    }

#define ARITH_KV(name, kind, EXPR) \
    HANDLER(name) { \
        uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins); \
        Value x = k[b], y = base[c]; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            base[a] = num(EXPR); \
            NEXT(); \
        } \
        SAVEPC(); \
        base[a] = arithSlow(kind, x, y); \
        NEXT(); \
    }

ARITH_VV(ADDVV, A_ADD, asNum(x) + asNum(y))
ARITH_VV(SUBVV, A_SUB, asNum(x) - asNum(y))
ARITH_VV(MULVV, A_MUL, asNum(x) * asNum(y))
ARITH_VV(DIVVV, A_DIV, asNum(x) / asNum(y))
ARITH_VV(MODVV, A_MOD, modDouble(asNum(x), asNum(y)))
ARITH_VV(POWVV, A_POW, pow(asNum(x), asNum(y)))
ARITH_VV(IDIVVV, A_IDIV, floor(asNum(x) / asNum(y)))
ARITH_VK(ADDVK, A_ADD, asNum(x) + asNum(y))
ARITH_VK(SUBVK, A_SUB, asNum(x) - asNum(y))
ARITH_VK(MULVK, A_MUL, asNum(x) * asNum(y))
ARITH_VK(DIVVK, A_DIV, asNum(x) / asNum(y))
ARITH_VK(MODVK, A_MOD, modDouble(asNum(x), asNum(y)))
ARITH_VK(POWVK, A_POW, pow(asNum(x), asNum(y)))
ARITH_VK(IDIVVK, A_IDIV, floor(asNum(x) / asNum(y)))
ARITH_KV(SUBKV, A_SUB, asNum(x) - asNum(y))
ARITH_KV(DIVKV, A_DIV, asNum(x) / asNum(y))

// --- bitwise ---------------------------------------------------------------
// Operands convert to int64 (truncating numbers); the result is a double.

#define BIT_VV(name, bitop, EXPR) \
    HANDLER(name) { \
        (void)k; \
        uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins); \
        Value x = base[b], y = base[c]; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            int64_t ix_ = (int64_t)asNum(x), iy_ = (int64_t)asNum(y); \
            base[a] = bitResult(x, y, EXPR); \
            NEXT(); \
        } \
        SAVEPC(); \
        base[a] = bitSlow(bitop, x, y); \
        NEXT(); \
    }

#define BIT_VK(name, bitop, EXPR) \
    HANDLER(name) { \
        uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins); \
        Value x = base[b], y = k[c]; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            int64_t ix_ = (int64_t)asNum(x), iy_ = (int64_t)asNum(y); \
            base[a] = bitResult(x, y, EXPR); \
            NEXT(); \
        } \
        SAVEPC(); \
        base[a] = bitSlow(bitop, x, y); \
        NEXT(); \
    }

BIT_VV(BANDVV, BIT_BAND, ix_ & iy_)
BIT_VV(BORVV, BIT_BOR, ix_ | iy_)
BIT_VV(BXORVV, BIT_BXOR, ix_ ^ iy_)
BIT_VV(SHLVV, BIT_SHL, (int64_t)((uint64_t)ix_ << (iy_ & 63)))
BIT_VV(SHRVV, BIT_SHR, (int64_t)((uint64_t)ix_ >> (iy_ & 63)))
BIT_VV(SARVV, BIT_SAR, ix_ >> (iy_ & 63))
BIT_VK(BANDVK, BIT_BAND, ix_ & iy_)
BIT_VK(BORVK, BIT_BOR, ix_ | iy_)
BIT_VK(BXORVK, BIT_BXOR, ix_ ^ iy_)
BIT_VK(SHLVK, BIT_SHL, (int64_t)((uint64_t)ix_ << (iy_ & 63)))
BIT_VK(SHRVK, BIT_SHR, (int64_t)((uint64_t)ix_ >> (iy_ & 63)))
BIT_VK(SARVK, BIT_SAR, ix_ >> (iy_ & 63))

// --- concat ----------------------------------------------------------------

HANDLER(CAT) {
    (void)k;
    uint32_t a = OP_A(ins);
    SAVEPC();
    base[a] = concatRange(base, OP_B(ins), OP_C(ins));
    NEXT();
}

// --- comparisons -----------------------------------------------------------
// Each compare is followed by its JMP (src/ops.lua): true enters the JMP pair.

#define CMP_VV(name, cmp, EXPR) \
    HANDLER(name) { \
        (void)k; \
        Value x = base[OP_A(ins)], y = base[OP_D(ins)]; \
        int cond_; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            cond_ = (EXPR); \
        } else { \
            SAVEPC(); \
            cond_ = cmpSlow(cmp, x, y); \
        } \
        if (cond_) PAIR_ENTER(); else pc += 1; \
        NEXT(); \
    }

// The negated compares (ISGE/ISGT) enter the JMP when the base compare is false.
#define CMP_VV_NOT(name, cmp, EXPR) \
    HANDLER(name) { \
        (void)k; \
        Value x = base[OP_A(ins)], y = base[OP_D(ins)]; \
        int skip_; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            skip_ = (EXPR); \
        } else { \
            SAVEPC(); \
            skip_ = cmpSlow(cmp, x, y); \
        } \
        if (!skip_) PAIR_ENTER(); else pc += 1; \
        NEXT(); \
    }

#define CMP_VK(name, cmp, EXPR) \
    HANDLER(name) { \
        Value x = base[OP_A(ins)], y = k[OP_D(ins)]; \
        int cond_; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            cond_ = (EXPR); \
        } else { \
            SAVEPC(); \
            cond_ = cmpSlow(cmp, x, y); \
        } \
        if (cond_) PAIR_ENTER(); else pc += 1; \
        NEXT(); \
    }

#define CMP_VK_NOT(name, cmp, EXPR) \
    HANDLER(name) { \
        Value x = base[OP_A(ins)], y = k[OP_D(ins)]; \
        int skip_; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            skip_ = (EXPR); \
        } else { \
            SAVEPC(); \
            skip_ = cmpSlow(cmp, x, y); \
        } \
        if (!skip_) PAIR_ENTER(); else pc += 1; \
        NEXT(); \
    }

CMP_VV(ISLT, CMP_LT, asNum(x) < asNum(y))
CMP_VV_NOT(ISGE, CMP_LT, asNum(x) < asNum(y))
CMP_VV(ISLE, CMP_LE, asNum(x) <= asNum(y))
CMP_VV_NOT(ISGT, CMP_LE, asNum(x) <= asNum(y))
CMP_VV(ISEQV, CMP_EQ, asNum(x) == asNum(y))
CMP_VV(ISNEV, CMP_NE, asNum(x) != asNum(y))
CMP_VK(ISLTK, CMP_LT, asNum(x) < asNum(y))
CMP_VK_NOT(ISGEK, CMP_LT, asNum(x) < asNum(y))
CMP_VK(ISLEK, CMP_LE, asNum(x) <= asNum(y))
CMP_VK_NOT(ISGTK, CMP_LE, asNum(x) <= asNum(y))

HANDLER(ISEQK) {
    Value x = base[OP_A(ins)], y = k[OP_D(ins)];
    int cond_;
    if (LIKELY(isNum(x) && isNum(y))) cond_ = asNum(x) == asNum(y);
    else {
        SAVEPC();
        cond_ = (isCdata(x) || isCdata(y)) ? valueEq(x, y) : (x == y);
    }
    if (!cond_) pc += 1;
    NEXT();
}

HANDLER(ISNEK) {
    Value x = base[OP_A(ins)], y = k[OP_D(ins)];
    int cond_;
    if (LIKELY(isNum(x) && isNum(y))) cond_ = asNum(x) != asNum(y);
    else {
        SAVEPC();
        cond_ = (isCdata(x) || isCdata(y)) ? !valueEq(x, y) : (x != y);
    }
    if (!cond_) pc += 1;
    NEXT();
}

HANDLER(ISEQP) {
    (void)k;
    uint32_t d = OP_D(ins);
    Value want = d == 0 ? NIL : d == 1 ? FALSE : TRUE;
    Value x = base[OP_A(ins)];
    int cond_ = isCdata(x) ? valueEq(x, want) : (x == want);
    if (!cond_) pc += 1;
    NEXT();
}

HANDLER(ISNEP) {
    (void)k;
    uint32_t d = OP_D(ins);
    Value want = d == 0 ? NIL : d == 1 ? FALSE : TRUE;
    Value x = base[OP_A(ins)];
    int cond_ = isCdata(x) ? !valueEq(x, want) : (x != want);
    if (!cond_) pc += 1;
    NEXT();
}

HANDLER(IST) {
    (void)k;
    if (isFalsy(base[OP_D(ins)])) pc += 1;
    NEXT();
}

HANDLER(ISF) {
    (void)k;
    if (!isFalsy(base[OP_D(ins)])) pc += 1;
    NEXT();
}

HANDLER(ISTC) {
    (void)k;
    Value v = base[OP_D(ins)];
    base[OP_A(ins)] = v;
    if (isFalsy(v)) pc += 1;
    NEXT();
}

HANDLER(ISFC) {
    (void)k;
    Value v = base[OP_D(ins)];
    base[OP_A(ins)] = v;
    if (!isFalsy(v)) pc += 1;
    NEXT();
}

// --- jumps and loops -------------------------------------------------------

HANDLER(JMP) {
    (void)k;
    uint32_t a = OP_A(ins);
    if (a) closeAt(base + a);
    pc += (int32_t)(ins >> 16) - 0x8000;
    NEXT();
}

// The three loop ops exist twice: the counting handlers of normalDisp, and a
// counter-free copy in intDisp, which a run uses when LJ_JIT=0.  Hot counting
// must cost a pure interpreter run nothing, so the non-counting copies are
// separate functions with the counting block folded away, not a flag test per
// iteration.
//
// Entry at HOT() only happens on the loop-back path, so the counter period is
// exactly the iteration count.
#define HOTCOUNT(lp_) do { \
        if (UNLIKELY(--G.hotcount[((uintptr_t)(lp_) >> 2) & 63] == 0)) { \
            if (traceHotloop(lp_)) disp = &recDisp; \
        } \
    } while (0)

#define DEFINE_LOOPS(suffix, HOT) \
HANDLER(LOOP##suffix) { \
    /* Loop-header marker; d is the extent, never taken.  Re-executed by the */ \
    /* latch JMP, so the counter fires once per iteration. */ \
    (void)k; \
    (void)ins; \
    if (HOT) { const uint32_t *lp_ = pc; HOTCOUNT(lp_); } \
    NEXT(); \
} \
HANDLER(FORL##suffix) { \
    (void)k; \
    uint32_t a = OP_A(ins); \
    const uint32_t *lp_ = pc;   /* the loop op is lp_ - 1 */ \
    double step = asNum(base[a + 2]); \
    double idx = asNum(base[a]) + step; \
    double limit = asNum(base[a + 1]); \
    base[a] = num(idx); \
    if (step > 0) { \
        if (UNLIKELY(idx > limit)) NEXT(); \
    } else { \
        if (UNLIKELY(idx < limit)) NEXT(); \
    } \
    base[a + 3] = num(idx); \
    pc += (int32_t)(ins >> 16) - 0x8000; \
    if (HOT) HOTCOUNT(lp_); else (void)lp_; \
    NEXT(); \
} \
HANDLER(ITERL##suffix) { \
    (void)k; \
    uint32_t a = OP_A(ins); \
    const uint32_t *lp_ = pc; \
    if (!isNil(base[a])) { \
        /* ITERN/ITERI keep their own control slot; only generic ITERC copies */ \
        /* the first result back as the next control. */ \
        uint32_t prevop = pc[-2] & 0xFF; \
        if (prevop != OP_ITERN && prevop != OP_ITERI) base[a - 1] = base[a]; \
        pc += (int32_t)(ins >> 16) - 0x8000; \
        if (HOT) HOTCOUNT(lp_); else (void)lp_; \
    } \
    NEXT(); \
}

DEFINE_LOOPS(, 1)
DEFINE_LOOPS(_NC, 0)

HANDLER(FORI) {
    (void)k;
    uint32_t a = OP_A(ins);
    Value vi = base[a], vl = base[a + 1], vs = base[a + 2];
    if (LIKELY(isNum(vi) && isNum(vl) && isNum(vs))) {
        double init = asNum(vi), limit = asNum(vl), step = asNum(vs);
        if (step > 0 ? init <= limit : init >= limit) base[a + 3] = num(init);
        else pc += (int32_t)(ins >> 16) - 0x8000;
        NEXT();
    }
    SAVEPC();
    double step = foriSlow(base, a);
    double init = asNum(base[a]), limit = asNum(base[a + 1]);
    if (step > 0 ? init <= limit : init >= limit) base[a + 3] = num(init);
    else pc += (int32_t)(ins >> 16) - 0x8000;
    NEXT();
}

HANDLER(ISNEXT) {
    (void)k;
    const uint32_t *target = pc + ((int32_t)(ins >> 16) - 0x8000);
    pc = isnextSlow(base, OP_A(ins), target, G.frame->cl->p->framesize);
    NEXT();
}

HANDLER(ITERC) {
    (void)k;
    uint32_t a = OP_A(ins);
    base[a] = base[a - 3];
    base[a + 1] = base[a - 2];
    base[a + 2] = base[a - 1];
    int32_t want = (int32_t)OP_B(ins) - 1;
    Value fn = base[a];
    if (LIKELY(isKind(fn, O_CLO))) {
        SAVEPC();
        pushFrame((Closure *)asObj(fn), base + a, 2, want);
        NEXT_FRAME();
    }
    SAVEPC();
    callSlow(base, a, 2, want);
    NEXT();
}

// --- tables ----------------------------------------------------------------

HANDLER(TNEW) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    SAVEPC();
    base[a] = obj(newTablePrealloc(b, c ? (1u << c) : 0));
    NEXT();
}

HANDLER(GGET) {
    uint32_t a = OP_A(ins);
    Proto *p = G.frame->cl->p;
    uint32_t i = (uint32_t)(pc - 1 - p->code);
    Value v;
    if (LIKELY(getStrHintFast(p->hint, i, G.globals, k[OP_D(ins)], &v))) {
        base[a] = v;
        NEXT();
    }
    SAVEPC();
    base[a] = getStrHintSlow(p->hint, i, G.globals, k[OP_D(ins)]);
    NEXT();
}

HANDLER(GSET) {
    Proto *p = G.frame->cl->p;
    uint32_t i = (uint32_t)(pc - 1 - p->code);
    uint32_t a = OP_A(ins);
    if (LIKELY(setStrHintFast(p->hint, i, G.globals, k[OP_D(ins)], base[a]))) NEXT();
    SAVEPC();
    setStrHintSlow(p->hint, i, G.globals, k[OP_D(ins)], base[a]);
    NEXT();
}

HANDLER(TGETV) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    Value t = base[b], key = base[c], v;
    if (LIKELY(tabGetFast(t, key, &v))) {
        base[a] = v;
        NEXT();
    }
    SAVEPC();
    base[a] = getIndex(t, key);
    NEXT();
}

HANDLER(TGETS) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    Proto *p = G.frame->cl->p;
    uint32_t i = (uint32_t)(pc - 1 - p->code);
    Value v;
    if (LIKELY(getStrHintFast(p->hint, i, base[b], k[c], &v))) {
        base[a] = v;
        NEXT();
    }
    SAVEPC();
    base[a] = getStrHintSlow(p->hint, i, base[b], k[c]);
    NEXT();
}

HANDLER(TGETI) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins), idx = OP_C(ins);
    Value t = base[b];
    if (LIKELY(isKind(t, O_TAB))) {
        Table *tab = (Table *)asObj(t);
        // 1..asize is a complete answer: the array part shadows the hash.
        if (idx - 1u < tab->asize) {
            base[a] = tab->arr[idx - 1];
            NEXT();
        }
    }
    SAVEPC();
    base[a] = getIndex(t, num((double)idx));
    NEXT();
}

HANDLER(TSETV) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    Value t = base[b], key = base[c], v = base[a];
    if (LIKELY(setIndexFast(t, key, v))) NEXT();
    SAVEPC();
    setIndex(t, key, v);
    NEXT();
}

HANDLER(TSETS) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    Proto *p = G.frame->cl->p;
    uint32_t i = (uint32_t)(pc - 1 - p->code);
    Value t = base[b], v = base[a];
    if (LIKELY(setStrHintFast(p->hint, i, t, k[c], v))) NEXT();
    SAVEPC();
    setStrHintSlow(p->hint, i, t, k[c], v);
    NEXT();
}

HANDLER(TSETI) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins), idx = OP_C(ins);
    Value t = base[b], v = base[a];
    Value key = num((double)idx);
    if (LIKELY(setIndexFast(t, key, v))) NEXT();
    SAVEPC();
    setIndex(t, key, v);
    NEXT();
}

HANDLER(SELF) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    Proto *p = G.frame->cl->p;
    uint32_t i = (uint32_t)(pc - 1 - p->code);
    Value receiver = base[b], fn;
    if (LIKELY(getStrHintFast(p->hint, i, receiver, k[c], &fn))) {
        base[a] = fn;
        base[a + 1] = receiver;
        NEXT();
    }
    SAVEPC();
    base[a] = getStrHintSlow(p->hint, i, receiver, k[c]);
    base[a + 1] = receiver;
    NEXT();
}

HANDLER(SETLIST) {
    uint32_t a = OP_A(ins);
    SAVEPC();
    setListSlow(base, k, a, OP_B(ins), OP_C(ins));
    NEXT();
}

// --- upvalues and closures -------------------------------------------------

HANDLER(UGET) {
    (void)k;
    base[OP_A(ins)] = *G.frame->cl->uv[OP_D(ins)]->v;
    NEXT();
}

HANDLER(USET) {
    (void)k;
    Upval *u = G.frame->cl->uv[OP_D(ins)];
    Value v = base[OP_A(ins)];
    if (u->v == &u->closed) gcBarrier(&u->head, v);
    *u->v = v;
    NEXT();
}

HANDLER(UCLO) {
    (void)k;
    closeAt(base + OP_A(ins));
    NEXT();
}

HANDLER(FNEW) {
    uint32_t a = OP_A(ins);
    SAVEPC();
    fnewSlow(base, a, k[OP_D(ins)]);
    NEXT();
}

// --- calls and returns -----------------------------------------------------

HANDLER(CALL) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins);
    int nargs = b ? (int)b - 1 : (int)(G.top - (base + a + 1));
    int32_t want = OP_C(ins) ? (int32_t)OP_C(ins) - 1 : -1;
    Value fn = base[a];
    if (LIKELY(isKind(fn, O_CLO))) {
        SAVEPC();
        pushFrame((Closure *)asObj(fn), base + a, nargs, want);
        NEXT_FRAME();
    }
    SAVEPC();
    callSlow(base, a, nargs, want);
    NEXT();
}

HANDLER(CALLT) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins);
    int nargs = b ? (int)b - 1 : (int)(G.top - (base + a + 1));
    Value fn = base[a];
    if (LIKELY(isKind(fn, O_CLO))) {
        Frame *fr = G.frame;
        Value *func = fr->func;
        int32_t want = fr->nres;
        closeAt(base);
        G.nframes--;
        G.frame = G.nframes ? &G.frames[G.nframes - 1] : NULL;
        // The replaced frame's call slot is func; the callee's arguments must
        // sit at func+1, so move them down out of the abandoned window.
        if (nargs > 0) memmove(func + 1, base + a + 1, (size_t)nargs * sizeof(Value));
        *func = fn;
        pushFrame((Closure *)asObj(fn), func, nargs, want);
        NEXT_FRAME();
    }
    if (callTailSlow(base, a, nargs)) return;
    NEXT_RESUME();
}

HANDLER(RET) {
    (void)k;
    uint32_t a = OP_A(ins), d = OP_D(ins);
    int n = d ? (int)d - 1 : (int)(G.top - (base + a));
    closeAt(base);
    if (UNLIKELY(finishFrame(base + a, n))) {
        runResult = n;
        return;
    }
    NEXT_RESUME();
}

HANDLER(RET0) {
    (void)k;
    (void)ins;
    closeAt(base);
    if (UNLIKELY(finishFrame(base, 0))) {
        runResult = 0;
        return;
    }
    NEXT_RESUME();
}

HANDLER(RET1) {
    (void)k;
    closeAt(base);
    if (UNLIKELY(finishFrame(base + OP_A(ins), 1))) {
        runResult = 1;
        return;
    }
    NEXT_RESUME();
}

HANDLER(VARG) {
    (void)k;
    Frame *fr = G.frame;
    Proto *p = fr->cl->p;
    uint32_t a = OP_A(ins), b = OP_B(ins);
    int nva = (int)(fr->base - fr->func) - 1 - (int)p->numparams;
    if (nva < 0) nva = 0;
    // The extra actuals sit just above the fixed parameter slots.
    Value *src = fr->func + 1 + p->numparams;
    uint32_t want = b ? b - 1 : (uint32_t)nva;
    uint32_t n = want < (uint32_t)nva ? want : (uint32_t)nva;
    for (uint32_t i = 0; i < n; i++) base[a + i] = src[i];
    if (!b) {
        G.top = base + a + nva;
    } else {
        for (uint32_t i = n; i < want; i++) base[a + i] = NIL;
    }
    NEXT();
}

HANDLER(VARGT) {
    (void)k;
    uint32_t a = OP_A(ins);
    SAVEPC();
    varargTSlow(base, a);
    NEXT();
}

// --- specialized iterators -------------------------------------------------

HANDLER(ITERN) {
    (void)k;
    uint32_t a = OP_A(ins);
    if (LIKELY(iterN(base, a) != 0)) NEXT();
    SAVEPC();
    genIterSlow(base, a, OP_B(ins));
    NEXT();
}

HANDLER(ITERI) {
    (void)k;
    uint32_t a = OP_A(ins);
    SAVEPC();
    if (LIKELY(iterI(base, a) != 0)) NEXT();
    genIterSlow(base, a, OP_B(ins));
    NEXT();
}

// --- traces ----------------------------------------------------------------
// A J* op runs the original loop semantics and, when the loop jumps back,
// enters the compiled trace.  traceExit restores the frame's slots and pc, so
// the handler reloads base/pc/k and continues in the normal table.

#define TRACE_RESUME(no_) do { \
        Frame *fr_ = G.frame; \
        fr_->pc = pc;                 /* the pc the trace entry expects */ \
        traceEnter(no_, base); \
        base = fr_->base; \
        pc = fr_->pc;                 /* NEXT() reads *pc */ \
        k = fr_->cl->p->k; \
        disp = &normalDisp; \
        NEXT(); \
    } while (0)

#define TRACE_CHECK(no_) \
    if (UNLIKELY((no_) == 0 || (no_) >= LJ_MAXTRACE || !G.traces[no_].used)) \
        fail("bad trace opcode")

HANDLER(JFORL) {
    uint32_t a = OP_A(ins), no = OP_D(ins);
    TRACE_CHECK(no);
    double step = asNum(base[a + 2]);
    double idx = asNum(base[a]) + step;
    double limit = asNum(base[a + 1]);
    base[a] = num(idx);
    if (step > 0 ? idx > limit : idx < limit) NEXT();
    base[a + 3] = num(idx);
    pc += (int32_t)(G.traces[no].origIns >> 16) - 0x8000;
    TRACE_RESUME(no);
}

HANDLER(JLOOP) {
    uint32_t no = OP_D(ins);
    TRACE_CHECK(no);
    TRACE_RESUME(no);
}

HANDLER(JITERL) {
    uint32_t a = OP_A(ins), no = OP_D(ins);
    TRACE_CHECK(no);
    if (!isNil(base[a])) {
        uint32_t prevop = pc[-2] & 0xFF;
        if (prevop != OP_ITERN && prevop != OP_ITERI) base[a - 1] = base[a];
        pc += (int32_t)(G.traces[no].origIns >> 16) - 0x8000;
        TRACE_RESUME(no);
    }
    NEXT();
}

// --- recording dispatch ----------------------------------------------------
// Every entry of recDisp is this handler: save the pc so an error in the
// recorder names the right instruction, record it through the Lua hook, then
// run the instruction itself with the table the hook asked for.  The hook runs
// in its own interpreter run with normalDisp, so the recorder is never
// recorded.
HANDLER(REC) {
    (void)disp;
    Frame *fr = G.frame;
    SAVEPC();
    uint32_t pci = (uint32_t)((pc - 1) - fr->cl->p->code);
    uint32_t op = ins & 0xFF;
    int r = traceRecordIns(pci);
    Dispatch *nd = r == 0 ? &recDisp : &normalDisp;
    // Always execute the real handler; `nd` is the table its NEXT() must use.
    __attribute__((musttail)) return normalDisp.fn[op](base, pc, k, nd, ins);
}

HANDLER(BAD) {
    (void)base;
    (void)pc;
    (void)k;
    (void)disp;
    (void)ins;
    fail("bad opcode");
}

// --- the table and the C entry ---------------------------------------------

static Dispatch normalDisp = {
    .fn = {
        [OP__MAX ... 255] = h_BAD,
#define HENTRY(name, ...) [OP_##name] = h_##name,
        LJ_OPS(HENTRY)
#undef HENTRY
    },
};

static Dispatch recDisp = {
    .fn = {
        [0 ... 255] = h_REC,
    },
};

// The run table for LJ_JIT=0: normalDisp with the three loop ops replaced by
// their counter-free copies.
static Dispatch intDisp;

static void initIntDisp(void) {
    intDisp = normalDisp;
    intDisp.fn[OP_FORL] = h_FORL_NC;
    intDisp.fn[OP_LOOP] = h_LOOP_NC;
    intDisp.fn[OP_ITERL] = h_ITERL_NC;
}

// The table a fresh run starts with.  G.jitOn never changes after main().
static Dispatch *runDisp(void) {
    static Dispatch *pick;
    if (UNLIKELY(!pick)) {
        initIntDisp();
        pick = G.jitOn ? &normalDisp : &intDisp;
    }
    return pick;
}

static void interpRun(int baseFrames) {
    int savedBase = runBaseFrames;
    runBaseFrames = baseFrames;
    Frame *f = G.frame;
    Dispatch *d = runDisp();
    const uint32_t *pc = f->pc;
    uint32_t ins = *pc;
    d->fn[ins & 0xFF](f->base, pc + 1, f->cl->p->k, d, ins);
    runBaseFrames = savedBase;
}

int ljRunFrame(Closure *cl, Value *func, int nargs, int32_t nres) {
    int baseFrames = G.nframes;
    pushFrame(cl, func, nargs, nres);
    interpRun(baseFrames);
    int n = runResult;
    if (G.nframes == 0) gcDrainFinalizers();
    return n;
}
