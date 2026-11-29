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
#include "trace_call.h"

// --- dispatch --------------------------------------------------------------
// A handler runs with the registers pinned by preserve_none; the next handler
// is entered with a musttail return, so a run never grows the C stack.  The
// table is a struct so its own address can be a parameter without a
// self-referential function type.

#define LJ_HANDLER __attribute__((preserve_none))

typedef struct Dispatch_ Dispatch;
// hb is the byte delta that turns a pc into its hint word: hint - code - 4, so
// `*(uint32_t *)(hb + pc)` is the IC payload of the instruction at pc - 1.
// Pinned because every string/global access needs it and the alternative
// (G.frame->cl->p->hint with p->code) is four dependent loads.
typedef LJ_HANDLER void Handler(Value *base, const uint32_t *pc,
                                const Value *k, Dispatch *disp, uint32_t ins,
                                uintptr_t hb, Frame *fp);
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
                                    const Value *k, Dispatch *disp, uint32_t ins, \
                                    uintptr_t hb __attribute__((unused)), \
                                    Frame *fp __attribute__((unused)))

// A slow path entered by a musttail call: the same pinned arguments, never
// inlined, and placed with the other cold code.
#define SLOW_HANDLER(name) \
    static LJ_SLOW LJ_HANDLER void name(Value *base, const uint32_t *pc, \
                                        const Value *k, Dispatch *disp, \
                                        uint32_t ins, uintptr_t hb, Frame *fp)

// The canonical frame pointer is G.frame, read again after any call that can
// switch frames.  pc points at the instruction after `ins`; a saved frame pc
// names the instruction itself, so a suspended frame resumes at pc + 1.
#define SAVEPC() (fp->pc = pc - 1)

#define NEXT() do { \
        uint32_t i_ = *pc; \
        __attribute__((musttail)) \
        return disp->fn[i_ & 0xFF](base, pc + 1, k, disp, i_, hb, fp); \
    } while (0)

// Enter the frame G.frame from its first instruction (after pushFrame).
#define NEXT_FRAME() NEXT_ENTER(G.frame)
// Enter a just-pushed frame held in a register: no reload of G.frame, and
// base/pc/k/hb/fp all come from the caller's own knowledge of the new frame.
#define NEXT_ENTER(f_) do { \
        Frame *fr_ = (f_); \
        base = fr_->base; \
        pc = fr_->pc; \
        k = fr_->cl->p->k; \
        hb = fr_->hb; \
        fp = fr_; \
        NEXT(); \
    } while (0)

// Resume the frame G.frame at the instruction after its saved pc (a call or
// tail call returned into it).
#define NEXT_RESUME() do { \
        Frame *fr_ = G.frame; \
        base = fr_->base; \
        pc = fr_->pc + 1; \
        k = fr_->cl->p->k; \
        hb = fr_->hb; \
        fp = fr_; \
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
        if (fr->end > end) end = fr->end;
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

// Layout a frame whose bounds the caller checked and whose parameters are in
// place.  The FUNCF prologue at code[0] is a no-op, so execution enters past it
// (hand-built images need not have one); a frame resumes at pc + 1 either way.
static LJ_INLINE Frame *pushFrameFast(Closure *cl, Proto *p, Value *func,
                                      Value *base, uint32_t fs, int32_t nres) {
    Frame *f = &G.frames[G.nframes++];
    f->cl = cl;
    f->pc = (p->code[0] & 0xFF) == OP_FUNCF ? p->code + 1 : p->code;
    f->base = base;
    f->func = func;
    f->end = base + fs;
    f->hb = (uintptr_t)p->hint - (uintptr_t)p->code - 4;
    f->nres = nres;
    G.frame = f;
    G.top = f->end;
    return f;
}

static LJ_INLINE Frame *pushFrame(Closure *cl, Value *func, int nargs, int32_t nres) {
    Proto *p = cl->p;
    uint32_t fs = p->framesize;
    Value *base = func + 1;
    if (UNLIKELY(p->isvararg | (G.nframes >= LJ_MAXFRAMES) |
                 ((size_t)(base - G.stack) + fs > LJ_STACK))) {
        if (G.nframes >= LJ_MAXFRAMES) fail("stack overflow");
        // pushFrameSlow lays out a vararg frame and re-validates the bound.
        base = pushFrameSlow(cl, func, nargs);
    } else if (UNLIKELY(nargs < p->numparams)) {
        fillParams(base, nargs, p->numparams);
    }
    return pushFrameFast(cl, p, func, base, fs, nres);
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

// Finish the returning frame `f`: move n results to func, pad/truncate to the
// requested count, and make the caller current.  Returns the caller frame, or
// NULL when f was the C entry's frame.
static LJ_INLINE Frame *finishFrame(Frame *f, Value *src, int n) {
    Value *func = f->func;
    int32_t want = f->nres;
    if (n == 1) func[0] = src[0];
    else if (n > 1) moveResults(func, src, n);
    int nf = G.nframes - 1;
    G.nframes = nf;
    if (UNLIKELY(nf == runBaseFrames)) {
        G.frame = nf ? f - 1 : NULL;
        if (want > n) padResults(func, n, want);
        G.top = func + (want >= 0 && n < want ? want : n);
        return NULL;
    }
    Frame *caller = f - 1;
    G.frame = caller;
    if (want >= 0) {
        if (want > n) padResults(func, n, want);
        G.top = caller->end;
    } else {
        G.top = func + n;
    }
    return caller;
}

// Resume the caller frame returned by finishFrame; RET handlers use this so
// the frame they return into never comes back through G.frame.
#define NEXT_CALLER(c_) do { \
        Frame *fr_ = (c_); \
        base = fr_->base; \
        pc = fr_->pc + 1; \
        k = fr_->cl->p->k; \
        hb = fr_->hb; \
        fp = fr_; \
        NEXT(); \
    } while (0)

// --- trace entry from the interpreter --------------------------------------
// A J* op runs the original loop semantics and, when the loop jumps back,
// enters the compiled trace.  traceExit restores the frames and the pc (the
// exit may land inside a call the trace inlined), so the handler reloads
// base/pc/k from the restored frame and continues in the normal table.

#define TRACE_RESUME(no_) do { \
        Frame *fr_ = G.frame; \
        fr_->pc = pc;                 /* the pc the trace entry expects */ \
        traceEnter(no_, base); \
        fr_ = G.frame;                /* traceExit may have added frames */ \
        base = fr_->base; \
        pc = fr_->pc;                 /* NEXT() reads *pc */ \
        k = fr_->cl->p->k; \
        hb = fr_->hb; \
        fp = fr_; \
        /* A hot exit may have started a side trace at the restored pc. */ \
        disp = G.recording ? &recDisp : &normalDisp; \
        NEXT(); \
    } while (0)

#define TRACE_CHECK(no_) \
    if (UNLIKELY((no_) == 0 || (no_) >= LJ_MAXTRACE || !G.traces[no_].used)) \
        fail("bad trace opcode")

// A call to a Lua closure from interpreted code: enter its function-entry
// root trace when one is installed for this closure and arity, otherwise
// count the call and start recording when its proto is hot.  `disp` is
// switched to the recording table when a session starts; the caller's NEXT()
// then records the callee's first instruction.
#define CALL_TRACE(fr0_, cl_, nargs_) do { \
        Proto *p_ = (cl_)->p; \
        uint32_t no_ = p_->jtrace; \
        if (UNLIKELY(no_ != 0)) { \
            Trace *t_ = &G.traces[no_]; \
            if (!G.recording && G.traceDepth == 0 && t_->used && \
                t_->pc == LJ_TRACE_ROOT && t_->rootClo == obj(cl_) && \
                t_->rootNargs == (uint16_t)(nargs_)) { \
                Frame *fx_ = (fr0_); \
                base = fx_->base; pc = fx_->pc; k = fx_->cl->p->k; \
                hb = fx_->hb; fp = fx_; \
                TRACE_RESUME(no_); \
            } \
        } else if (UNLIKELY(--G.hotcallCount[((uintptr_t)p_->code >> 2) & 63] == 0)) { \
            if (traceHotcall(cl_, (int)(nargs_))) disp = &recDisp; \
        } \
    } while (0)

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

// A native called from bytecode: results land at base[a].  Inline, because a
// library call in a loop would otherwise pay a cold-path round trip.
static LJ_INLINE void callNative(Frame *fr, Value *base, uint32_t a, int nargs, int32_t want) {
    Value *end = fr->end;
    Value *slot = base + a;
    Value *argEnd = slot + 1 + nargs;
    if (argEnd > end) end = argEnd;
    G.top = end;
    G.nativeRetCap = (int)(G.stack + LJ_STACK - slot);
    int got = ((Native *)asObj(slot[0]))->fn(slot + 1, nargs, slot);
    if (got < 0) got = 0;
    if (want >= 0) {
        if (got < want) padResults(slot, got, want);
        G.top = fr->end;
    } else {
        G.top = slot + got;
    }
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
    base[OP_A(ins)] = kpVal[OP_D(ins)];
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

SLOW_HANDLER(h_UNM_SLOW) {
    uint32_t a = OP_A(ins);
    SAVEPC();
    base[a] = unmSlow(base[OP_D(ins)]);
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
    __attribute__((musttail)) return h_UNM_SLOW(base, pc, k, disp, ins, hb, fp);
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

// Both operands are numbers: the plain mask test beats the shifted-range form
// here because clang shares one 64-bit mask register between the two tests.
#define ISNUM(v) (((v) & QNAN) != QNAN)

// Every arithmetic and bitwise handler hands its non-number case to one cold
// handler by a musttail call, so the hot path keeps nothing live across a call
// and needs no prologue to preserve the pinned arguments.
enum { AR_FORM_VV, AR_FORM_VK, AR_FORM_KV };

typedef struct { uint8_t form, kind; } ArOpInfo;

#define AR(f, k) { AR_FORM_##f, k }
static const ArOpInfo arithInfo[] = {
    AR(VV, A_ADD), AR(VV, A_SUB), AR(VV, A_MUL), AR(VV, A_DIV),
    AR(VV, A_MOD), AR(VV, A_POW), AR(VV, A_IDIV),
    AR(VK, A_ADD), AR(VK, A_SUB), AR(VK, A_MUL), AR(VK, A_DIV),
    AR(VK, A_MOD), AR(VK, A_POW), AR(VK, A_IDIV),
    AR(KV, A_SUB), AR(KV, A_DIV),
};

static const ArOpInfo bitInfo[] = {
    AR(VV, BIT_BAND), AR(VV, BIT_BOR), AR(VV, BIT_BXOR),
    AR(VV, BIT_SHL), AR(VV, BIT_SHR), AR(VV, BIT_SAR),
    AR(VK, BIT_BAND), AR(VK, BIT_BOR), AR(VK, BIT_BXOR),
    AR(VK, BIT_SHL), AR(VK, BIT_SHR), AR(VK, BIT_SAR),
};
#undef AR

SLOW_HANDLER(h_ARITH_SLOW) {
    uint32_t op = ins & 0xFF, a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    int isBit = op >= OP_BANDVV;
    uint32_t i = isBit ? (uint32_t)(op - OP_BANDVV) : (uint32_t)(op - OP_ADDVV);
    const ArOpInfo *info = &(isBit ? bitInfo : arithInfo)[i];
    Value x = info->form == AR_FORM_KV ? k[b] : base[b];
    Value y = info->form == AR_FORM_VK ? k[c] : base[c];
    SAVEPC();
    base[a] = isBit ? bitSlow(info->kind, x, y) : arithSlow(info->kind, x, y);
    NEXT();
}

#define ARITH_VV(name, kind, EXPR) \
    HANDLER(name) { \
        (void)k; \
        uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins); \
        Value x = base[b], y = base[c]; \
        if (LIKELY(ISNUM(x) && ISNUM(y))) { \
            base[a] = num(EXPR); \
            NEXT(); \
        } \
        __attribute__((musttail)) \
        return h_ARITH_SLOW(base, pc, k, disp, ins, hb, fp); \
    }

// The K operand of a VK/KV form is verified to be a number at load time, so
// only the register side needs a type test.
#define ARITH_VK(name, kind, EXPR) \
    HANDLER(name) { \
        uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins); \
        Value x = base[b], y = k[c]; \
        if (LIKELY(ISNUM(x))) { \
            base[a] = num(EXPR); \
            NEXT(); \
        } \
        __attribute__((musttail)) \
        return h_ARITH_SLOW(base, pc, k, disp, ins, hb, fp); \
    }

#define ARITH_KV(name, kind, EXPR) \
    HANDLER(name) { \
        uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins); \
        Value x = k[b], y = base[c]; \
        if (LIKELY(ISNUM(y))) { \
            base[a] = num(EXPR); \
            NEXT(); \
        } \
        __attribute__((musttail)) \
        return h_ARITH_SLOW(base, pc, k, disp, ins, hb, fp); \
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
        if (LIKELY(ISNUM(x) && ISNUM(y))) { \
            int64_t ix_ = (int64_t)asNum(x), iy_ = (int64_t)asNum(y); \
            base[a] = bitResult(x, y, EXPR); \
            NEXT(); \
        } \
        __attribute__((musttail)) \
        return h_ARITH_SLOW(base, pc, k, disp, ins, hb, fp); \
    }

#define BIT_VK(name, bitop, EXPR) \
    HANDLER(name) { \
        uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins); \
        Value x = base[b], y = k[c]; \
        if (LIKELY(ISNUM(x))) { \
            int64_t ix_ = (int64_t)asNum(x), iy_ = (int64_t)asNum(y); \
            base[a] = bitResult(x, y, EXPR); \
            NEXT(); \
        } \
        __attribute__((musttail)) \
        return h_ARITH_SLOW(base, pc, k, disp, ins, hb, fp); \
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

// The non-number compare runs entirely cold (compare, branch, dispatch).
SLOW_HANDLER(h_CMP_SLOW) {
    uint32_t op = ins & 0xFF, a = OP_A(ins), d = OP_D(ins);
    int isK = op >= OP_ISLTK && op <= OP_ISGTK;
    Value x = base[a], y = isK ? k[d] : base[d];
    int cmp, neg = 0, cond;
    switch (op) {
    case OP_ISLT: case OP_ISLTK: cmp = CMP_LT; break;
    case OP_ISGE: case OP_ISGEK: cmp = CMP_LT; neg = 1; break;
    case OP_ISLE: case OP_ISLEK: cmp = CMP_LE; break;
    case OP_ISGT: case OP_ISGTK: cmp = CMP_LE; neg = 1; break;
    case OP_ISNEV: cmp = CMP_NE; break;
    default: cmp = CMP_EQ; break;
    }
    SAVEPC();
    cond = cmpSlow(cmp, x, y) ^ neg;
    if (cond) PAIR_ENTER(); else pc += 1;
    NEXT();
}

// The negated compares (ISGE/ISGT) enter the JMP when the base compare is false.
#define CMP_VV(name, cmp, EXPR) \
    HANDLER(name) { \
        (void)k; \
        Value x = base[OP_A(ins)], y = base[OP_D(ins)]; \
        if (LIKELY(ISNUM(x) && ISNUM(y))) { \
            if (EXPR) PAIR_ENTER(); else pc += 1; \
            NEXT(); \
        } \
        __attribute__((musttail)) return h_CMP_SLOW(base, pc, k, disp, ins, hb, fp); \
    }

#define CMP_VV_NOT(name, cmp, EXPR) \
    HANDLER(name) { \
        (void)k; \
        Value x = base[OP_A(ins)], y = base[OP_D(ins)]; \
        if (LIKELY(ISNUM(x) && ISNUM(y))) { \
            if (!(EXPR)) PAIR_ENTER(); else pc += 1; \
            NEXT(); \
        } \
        __attribute__((musttail)) return h_CMP_SLOW(base, pc, k, disp, ins, hb, fp); \
    }

#define CMP_VK(name, cmp, EXPR) \
    HANDLER(name) { \
        Value x = base[OP_A(ins)], y = k[OP_D(ins)]; \
        if (LIKELY(ISNUM(x))) { \
            if (EXPR) PAIR_ENTER(); else pc += 1; \
            NEXT(); \
        } \
        __attribute__((musttail)) return h_CMP_SLOW(base, pc, k, disp, ins, hb, fp); \
    }

#define CMP_VK_NOT(name, cmp, EXPR) \
    HANDLER(name) { \
        Value x = base[OP_A(ins)], y = k[OP_D(ins)]; \
        if (LIKELY(ISNUM(x))) { \
            if (!(EXPR)) PAIR_ENTER(); else pc += 1; \
            NEXT(); \
        } \
        __attribute__((musttail)) return h_CMP_SLOW(base, pc, k, disp, ins, hb, fp); \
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

// Every comparison falls into or skips its paired JMP; a plain JMP (a == 0) is
// folded here by PAIR_ENTER, so the common taken branch never dispatches it.

// The cdata comparison runs cold: the string/number paths hold nothing across.
SLOW_HANDLER(h_CMPK_SLOW) {
    uint32_t op = ins & 0xFF;
    SAVEPC();
    int eq = valueEq(base[OP_A(ins)], k[OP_D(ins)]);
    if (op == OP_ISNEK) eq = !eq;
    if (eq) PAIR_ENTER(); else pc += 1;
    NEXT();
}

// K[d] is a number or an interned string, so outside the cdata case a numeric
// compare or a bit compare is exact (strings are interned).
#define CMPK(name, CMP) \
    HANDLER(name) { \
        Value x = base[OP_A(ins)], y = k[OP_D(ins)]; \
        if (LIKELY(isNum(x) && isNum(y))) { \
            if (asNum(x) CMP asNum(y)) PAIR_ENTER(); else pc += 1; \
            NEXT(); \
        } \
        if (UNLIKELY(isCdata(x))) \
            __attribute__((musttail)) return h_CMPK_SLOW(base, pc, k, disp, ins, hb, fp); \
        if (x CMP y) PAIR_ENTER(); else pc += 1; \
        NEXT(); \
    }

CMPK(ISEQK, ==)
CMPK(ISNEK, !=)

// A null pointer cdata equals nil even though the bits differ, so a
// not-bit-equal cdata with a nil primitive needs the full test (nil is the only
// primitive a cdata can equal).
SLOW_HANDLER(h_CMPP_SLOW) {
    uint32_t op = ins & 0xFF;
    SAVEPC();
    int eq = valueEq(base[OP_A(ins)], kpVal[OP_D(ins)]);
    if (op == OP_ISNEP) eq = !eq;
    if (eq) PAIR_ENTER(); else pc += 1;
    NEXT();
}

// A cdata can only equal nil, so it needs the full test only when the bits
// differ and d names nil; the JMP is entered when the comparison holds.
HANDLER(ISEQP) {
    (void)k;
    Value x = base[OP_A(ins)];
    uint32_t d = OP_D(ins);
    if (LIKELY(x != kpVal[d])) {
        if (UNLIKELY(d == 0 && isCdata(x)))
            __attribute__((musttail)) return h_CMPP_SLOW(base, pc, k, disp, ins, hb, fp);
        pc += 1;
        NEXT();
    }
    PAIR_ENTER();
    NEXT();
}

HANDLER(ISNEP) {
    (void)k;
    Value x = base[OP_A(ins)];
    uint32_t d = OP_D(ins);
    if (LIKELY(x != kpVal[d])) {
        if (UNLIKELY(d == 0 && isCdata(x)))
            __attribute__((musttail)) return h_CMPP_SLOW(base, pc, k, disp, ins, hb, fp);
        PAIR_ENTER();
        NEXT();
    }
    pc += 1;
    NEXT();
}

HANDLER(IST) {
    (void)k;
    if (!isFalsy(base[OP_D(ins)])) PAIR_ENTER(); else pc += 1;
    NEXT();
}

HANDLER(ISF) {
    (void)k;
    if (isFalsy(base[OP_D(ins)])) PAIR_ENTER(); else pc += 1;
    NEXT();
}

HANDLER(ISTC) {
    (void)k;
    Value v = base[OP_D(ins)];
    base[OP_A(ins)] = v;
    if (!isFalsy(v)) PAIR_ENTER(); else pc += 1;
    NEXT();
}

HANDLER(ISFC) {
    (void)k;
    Value v = base[OP_D(ins)];
    base[OP_A(ins)] = v;
    if (isFalsy(v)) PAIR_ENTER(); else pc += 1;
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
        Closure *cl = (Closure *)asObj(fn);
        Proto *p = cl->p;
        Value *nb = base + a + 1;
        uint32_t fs = p->framesize;
        if (LIKELY(!(p->isvararg | (2 < p->numparams) |
                     (G.nframes >= LJ_MAXFRAMES) |
                     ((size_t)(nb - G.stack) + fs > LJ_STACK)))) {
            SAVEPC();
            Frame *f = pushFrameFast(cl, p, base + a, nb, fs, want);
            base = nb;
            pc = f->pc;
            k = p->k;
            hb = f->hb;
            fp = f;
            NEXT();
        }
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

SLOW_HANDLER(h_GGET_SLOW) {
    SAVEPC();
    base[OP_A(ins)] = getStrHintSlow((uint32_t *)(hb + (uintptr_t)(pc - 1)),
                                     G.globals, k[OP_D(ins)]);
    NEXT();
}

HANDLER(GGET) {
    uint32_t a = OP_A(ins);
    uint32_t *hp = (uint32_t *)(hb + (uintptr_t)(pc - 1));
    Value v;
    if (LIKELY(getStrHintFast(*hp, G.globals, k[OP_D(ins)], &v))) {
        base[a] = v;
        NEXT();
    }
    __attribute__((musttail)) return h_GGET_SLOW(base, pc, k, disp, ins, hb, fp);
}

SLOW_HANDLER(h_GSET_SLOW) {
    SAVEPC();
    setStrHintSlow((uint32_t *)(hb + (uintptr_t)(pc - 1)), G.globals,
                   k[OP_D(ins)], base[OP_A(ins)]);
    NEXT();
}

HANDLER(GSET) {
    uint32_t a = OP_A(ins);
    uint32_t *hp = (uint32_t *)(hb + (uintptr_t)(pc - 1));
    if (LIKELY(setStrHintFast(*hp, G.globals, k[OP_D(ins)], base[a]))) NEXT();
    __attribute__((musttail)) return h_GSET_SLOW(base, pc, k, disp, ins, hb, fp);
}

SLOW_HANDLER(h_TGETV_SLOW) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    SAVEPC();
    base[a] = getIndex(base[b], base[c]);
    NEXT();
}

HANDLER(TGETV) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    Value t = base[b], key = base[c];
    if (LIKELY(isKind(t, O_TAB))) {
        Table *tab = (Table *)asObj(t);
        uint32_t ai;
        if (LIKELY(arrayKey(key, &ai) && ai <= tab->asize)) {
            base[a] = tab->arr[ai - 1];
            NEXT();
        }
        // No __index: the raw probe is the whole answer, so probe here rather
        // than take the call that would put a prologue on the array path.
        if (LIKELY(!tab->meta)) {
            if (!tab->node || isNil(key)) {
                base[a] = NIL;
                NEXT();
            }
            base[a] = findNode(tab->node, tab->hmask, normKey(key))->val;
            NEXT();
        }
    }
    __attribute__((musttail)) return h_TGETV_SLOW(base, pc, k, disp, ins, hb, fp);
}

SLOW_HANDLER(h_TGETS_SLOW) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    SAVEPC();
    base[a] = getStrHintSlow((uint32_t *)(hb + (uintptr_t)(pc - 1)), base[b], k[c]);
    NEXT();
}

HANDLER(TGETS) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    uint32_t *hp = (uint32_t *)(hb + (uintptr_t)(pc - 1));
    Value v;
    if (LIKELY(getStrHintFast(*hp, base[b], k[c], &v))) {
        base[a] = v;
        NEXT();
    }
    __attribute__((musttail)) return h_TGETS_SLOW(base, pc, k, disp, ins, hb, fp);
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

SLOW_HANDLER(h_TSETV_SLOW) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    SAVEPC();
    setIndex(base[b], base[c], base[a]);
    NEXT();
}

HANDLER(TSETV) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    Value t = base[b], key = base[c], v = base[a];
    if (LIKELY(setIndexFast(t, key, v))) NEXT();
    __attribute__((musttail)) return h_TSETV_SLOW(base, pc, k, disp, ins, hb, fp);
}

SLOW_HANDLER(h_TSETS_SLOW) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    SAVEPC();
    setStrHintSlow((uint32_t *)(hb + (uintptr_t)(pc - 1)), base[b], k[c], base[a]);
    NEXT();
}

HANDLER(TSETS) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    uint32_t *hp = (uint32_t *)(hb + (uintptr_t)(pc - 1));
    Value t = base[b], v = base[a];
    if (LIKELY(setStrHintFast(*hp, t, k[c], v))) NEXT();
    __attribute__((musttail)) return h_TSETS_SLOW(base, pc, k, disp, ins, hb, fp);
}

SLOW_HANDLER(h_TSETI_SLOW) {
    uint32_t a = OP_A(ins), b = OP_B(ins);
    SAVEPC();
    setIndex(base[b], num((double)OP_C(ins)), base[a]);
    NEXT();
}

HANDLER(TSETI) {
    (void)k;
    uint32_t a = OP_A(ins), b = OP_B(ins), idx = OP_C(ins);
    Value t = base[b], v = base[a];
    Value key = num((double)idx);
    if (LIKELY(setIndexFast(t, key, v))) NEXT();
    __attribute__((musttail)) return h_TSETI_SLOW(base, pc, k, disp, ins, hb, fp);
}

SLOW_HANDLER(h_SELF_SLOW) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    Value receiver = base[b];
    SAVEPC();
    base[a] = getStrHintSlow((uint32_t *)(hb + (uintptr_t)(pc - 1)), receiver, k[c]);
    base[a + 1] = receiver;
    NEXT();
}

HANDLER(SELF) {
    uint32_t a = OP_A(ins), b = OP_B(ins), c = OP_C(ins);
    uint32_t *hp = (uint32_t *)(hb + (uintptr_t)(pc - 1));
    Value receiver = base[b], fn;
    if (LIKELY(getStrHintFast(*hp, receiver, k[c], &fn))) {
        base[a] = fn;
        base[a + 1] = receiver;
        NEXT();
    }
    __attribute__((musttail)) return h_SELF_SLOW(base, pc, k, disp, ins, hb, fp);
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
    base[OP_A(ins)] = *fp->cl->uv[OP_D(ins)]->v;
    NEXT();
}

SLOW_HANDLER(h_USET_SLOW) {
    Upval *u = fp->cl->uv[OP_D(ins)];
    Value v = base[OP_A(ins)];
    gcBarrier(&u->head, v);
    *u->v = v;
    NEXT();
}

HANDLER(USET) {
    (void)k;
    Upval *u = fp->cl->uv[OP_D(ins)];
    Value v = base[OP_A(ins)];
    if (UNLIKELY(u->v == &u->closed))
        __attribute__((musttail)) return h_USET_SLOW(base, pc, k, disp, ins, hb, fp);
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

// Every call that is not a fixed-arity Lua closure -- open arguments, natives,
// foreign functions, __call, vararg layout, a missing parameter, a limit --
// runs here, so the hot handler has no slow path to keep arguments alive.
SLOW_HANDLER(h_CALL_SLOW) {
    uint32_t a = OP_A(ins), b = OP_B(ins);
    int nargs = b ? (int)b - 1 : (int)(G.top - (base + a + 1));
    int32_t want = OP_C(ins) ? (int32_t)OP_C(ins) - 1 : -1;
    Value fn = base[a];
    SAVEPC();
    if (isKind(fn, O_CLO)) {
        Closure *cl = (Closure *)asObj(fn);
        Frame *f = pushFrame(cl, base + a, nargs, want);
        if (G.jitOn) CALL_TRACE(f, cl, nargs);
        NEXT_ENTER(f);
    }
    if (isKind(fn, O_NAT)) {
        callNative(fp, base, a, nargs, want);
        NEXT();
    }
    callSlow(base, a, nargs, want);
    NEXT();
}

// The fixed-arity fast path is generated twice: h_CALL counts calls for the
// JIT, h_CALL_NC (used when LJ_JIT=0) has the counting block folded away, so
// a pure interpreter run carries none of it.
#define DEFINE_CALL(suffix, JIT) \
HANDLER(CALL##suffix) { \
    (void)k; \
    uint32_t a = OP_A(ins), b = OP_B(ins); \
    Value fn = base[a]; \
    if (UNLIKELY(b == 0)) { \
        __attribute__((musttail)) return h_CALL_SLOW(base, pc, k, disp, ins, hb, fp); \
    } \
    if (LIKELY(isKind(fn, O_CLO))) { \
        Closure *cl = (Closure *)asObj(fn); \
        Proto *p = cl->p; \
        Value *nb = base + a + 1; \
        uint32_t fs = p->framesize, nargs = b - 1; \
        if (LIKELY(!(p->isvararg | (nargs < p->numparams) | \
                     (G.nframes >= LJ_MAXFRAMES) | \
                     ((size_t)(nb - G.stack) + fs > LJ_STACK)))) { \
            SAVEPC(); \
            Frame *f = pushFrameFast(cl, p, base + a, nb, fs, \
                                     OP_C(ins) ? (int32_t)OP_C(ins) - 1 : -1); \
            if (JIT) CALL_TRACE(f, cl, nargs); \
            base = nb; \
            pc = f->pc; \
            k = p->k; \
            hb = f->hb; \
            fp = f; \
            NEXT(); \
        } \
    } \
    __attribute__((musttail)) return h_CALL_SLOW(base, pc, k, disp, ins, hb, fp); \
}
DEFINE_CALL(, 1)
DEFINE_CALL(_NC, 0)

#define DEFINE_CALLT(suffix, JIT) \
HANDLER(CALLT##suffix) { \
    (void)k; \
    uint32_t a = OP_A(ins), b = OP_B(ins); \
    int nargs = b ? (int)b - 1 : (int)(G.top - (base + a + 1)); \
    Value fn = base[a]; \
    if (LIKELY(isKind(fn, O_CLO))) { \
        Closure *cl = (Closure *)asObj(fn); \
        Frame *fr = G.frame; \
        Value *func = fr->func; \
        int32_t want = fr->nres; \
        closeAt(base); \
        G.nframes--; \
        G.frame = G.nframes ? &G.frames[G.nframes - 1] : NULL; \
        /* The replaced frame's call slot is func; the callee's arguments must */ \
        /* sit at func+1, so move them down out of the abandoned window. */ \
        if (nargs > 0) memmove(func + 1, base + a + 1, (size_t)nargs * sizeof(Value)); \
        *func = fn; \
        Frame *f = pushFrame(cl, func, nargs, want); \
        if (JIT) CALL_TRACE(f, cl, nargs); \
        NEXT_ENTER(f); \
    } \
    if (callTailSlow(base, a, nargs)) return; \
    NEXT_RESUME(); \
}
DEFINE_CALLT(, 1)
DEFINE_CALLT(_NC, 0)

// A return that closes open upvalues, pads or moves results, or leaves the C
// entry frame: everything the one-result fast paths below do not do.
SLOW_HANDLER(h_RET_SLOW) {
    uint32_t op = ins & 0xFF;
    int n;
    if (op == OP_RET0) n = 0;
    else if (op == OP_RET1) n = 1;
    else n = OP_D(ins) ? (int)OP_D(ins) - 1 : (int)(G.top - (base + OP_A(ins)));
    closeAt(base);
    Frame *caller = finishFrame(fp, op == OP_RET0 ? base : base + OP_A(ins), n);
    if (UNLIKELY(!caller)) {
        runResult = n;
        return;
    }
    NEXT_CALLER(caller);
}

HANDLER(RET) {
    (void)k;
    __attribute__((musttail)) return h_RET_SLOW(base, pc, k, disp, ins, hb, fp);
}

// No open upvalue to close, exactly one result wanted, not the C entry frame.
HANDLER(RET1) {
    (void)k;
    uint32_t a = OP_A(ins);
    if (UNLIKELY((G.openupval && G.openupval->v >= base) | (fp->nres != 1)))
        __attribute__((musttail)) return h_RET_SLOW(base, pc, k, disp, ins, hb, fp);
    Value *func = fp->func;
    func[0] = base[a];
    int nf = G.nframes - 1;
    G.nframes = nf;
    if (UNLIKELY(nf == runBaseFrames)) {
        G.frame = nf ? fp - 1 : NULL;
        G.top = func + 1;
        runResult = 1;
        return;
    }
    Frame *caller = fp - 1;
    G.frame = caller;
    G.top = caller->end;
    NEXT_CALLER(caller);
}

HANDLER(RET0) {
    (void)k;
    (void)ins;
    if (UNLIKELY((G.openupval && G.openupval->v >= base) | (fp->nres != 0)))
        __attribute__((musttail)) return h_RET_SLOW(base, pc, k, disp, ins, hb, fp);
    Value *func = fp->func;
    int nf = G.nframes - 1;
    G.nframes = nf;
    if (UNLIKELY(nf == runBaseFrames)) {
        G.frame = nf ? fp - 1 : NULL;
        G.top = func;
        runResult = 0;
        return;
    }
    Frame *caller = fp - 1;
    G.frame = caller;
    G.top = caller->end;
    NEXT_CALLER(caller);
}

HANDLER(VARG) {
    (void)k;
    Frame *fr = fp;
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
// The J* handlers below enter compiled loop traces; TRACE_RESUME (with the
// side-trace recording switch) and the call-entry macro live above.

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
    __attribute__((musttail)) return normalDisp.fn[op](base, pc, k, nd, ins, hb, fp);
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
    intDisp.fn[OP_CALL] = h_CALL_NC;
    intDisp.fn[OP_CALLT] = h_CALLT_NC;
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
    d->fn[ins & 0xFF](f->base, pc + 1, f->cl->p->k, d, ins, f->hb, f);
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
