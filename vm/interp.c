// lj — the interpreter: computed-goto dispatch; frames in G.stack; hint ICs in Proto.hint.

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"
#include "rt.h"  // the interpreter's out-of-line slow paths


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
    for (Upval *u = G.openupval; u; u = u->next) gcMarkObj(u);
}

static LJ_INLINE void pushFrame(Closure *cl, Value *func, int nargs, int32_t nres) {
    Proto *p = cl->p;
    if (G.nframes >= LJ_MAXFRAMES) fail("stack overflow");
    int need = 1 + nargs + (int)p->framesize;
    if (func + need > G.stack + LJ_STACK) fail("stack overflow");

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

    Frame *f = &G.frames[G.nframes++];
    f->cl = cl;
    f->pc = p->code;
    f->base = base;
    f->func = func;
    f->nres = nres;
    G.frame = f;
    G.top = base + p->framesize;
}

int ljRunFrame(Closure *cl, Value *func, int nargs, int32_t nres) {
    int baseFrames = G.nframes;
    pushFrame(cl, func, nargs, nres);
    return interpLoop(baseFrames);
}

// One sorted list, descending by stack address; one compare decides whether anything closes.
static inline void closeAt(Value *level) {
    if (G.openupval && G.openupval->v >= level) closeUpvals(level);
}

// Finish a returning frame: move n results to func+1, pad/truncate to the
// requested count, and make the caller current.  Returns 1 at the C entry.
static LJ_INLINE int finishFrame(Value *src, int n, int baseFrames) {
    Frame *f = G.frame;
    Value *func = f->func;
    int32_t want = f->nres;
    if (src != func && n > 0) memmove(func, src, (size_t)n * sizeof(Value));
    G.nframes--;
    if (G.nframes == baseFrames) {
        G.frame = G.nframes ? &G.frames[G.nframes - 1] : NULL;
        if (want >= 0) for (int i = n; i < want; i++) func[i] = NIL;
        G.top = func + (want >= 0 && n < want ? want : n);
        if (!G.nframes) gcDrainFinalizers();
        return 1;
    }
    Frame *caller = &G.frames[G.nframes - 1];
    G.frame = caller;
    uint32_t cfsz = caller->cl->p->framesize;
    if (want >= 0) {
        for (int i = n; i < want; i++) func[i] = NIL;
        G.top = caller->base + cfsz;
    } else {
        G.top = func + n;
    }
    return 0;
}

int interpLoop(int baseFrames) {
    static void *disp[256] = {
        [OP__MAX ... 255] = &&L_BAD,
#define ENTRY(name, ...) [OP_##name] = &&L_##name,
        LJ_OPS(ENTRY)
#undef ENTRY
    };

    Frame *f = G.frame;
    Closure *cl = f->cl;
    Proto *p = cl->p;
    Value *base = f->base;
    const uint32_t *pc = f->pc;

    for (;;) {
    uint32_t ins;
    uint32_t a;
    int ca, cnargs;
    int32_t cwant;

#define R(n) (base[(n)])
#define FSZ() (p->framesize)
#define SAVEPC() (f->pc = pc - 1)
#define RESUME() (f->pc + 1)
#define NEXT() do { ins = *pc++; a = (ins >> 8) & 0xFF; \
                    goto *disp[ins & 0xFF]; } while (0)
#define d_ (ins >> 16)
#define BREG ((ins >> 16) & 0xFF)
#define CREG ((ins >> 24) & 0xFF)
#define HINTIDX() ((uint32_t)((pc - 1) - p->code))
#define ARITH(kind, expr, X, Y) do { \
        Value x_ = (X), y_ = (Y); \
        if (isNum(x_) && isNum(y_)) R(a) = num(expr); \
        else { SAVEPC(); R(a) = arithSlow(kind, x_, y_); } \
        NEXT(); } while (0)
#define BIT(op, expr, X, Y) do { \
        Value x_ = (X), y_ = (Y); \
        if (isNum(x_) && isNum(y_)) { \
            int64_t ix_ = (int64_t)asNum(x_), iy_ = (int64_t)asNum(y_); \
            R(a) = bitResult(x_, y_, (expr)); \
        } else { SAVEPC(); R(a) = bitSlow(op, x_, y_); } \
        NEXT(); } while (0)
#define ENTER_PAIR() do { \
        uint32_t j_ = *pc; \
        if (((j_ >> 8) & 0xFF) == 0) { pc += 1 + (int32_t)(j_ >> 16) - 0x8000; NEXT(); } \
    } while (0)
#define CMP(op, expr, Y) do { \
        Value x_ = R(a), y_ = (Y); \
        int cond_; \
        if (isNum(x_) && isNum(y_)) cond_ = (expr); \
        else { SAVEPC(); cond_ = cmpSlow(op, x_, y_); } \
        if (cond_) ENTER_PAIR(); else pc++; \
        NEXT(); } while (0)
#define CMP_NOT(op, expr, Y) do { \
        Value x_ = R(a), y_ = (Y); \
        int skip_; \
        if (isNum(x_) && isNum(y_)) skip_ = (expr); \
        else { SAVEPC(); skip_ = cmpSlow(op, x_, y_); } \
        if (!skip_) ENTER_PAIR(); else pc++; \
        NEXT(); } while (0)

    ins = *pc++;
    a = (ins >> 8) & 0xFF;
    goto *disp[ins & 0xFF];

L_BAD:
    fail("bad opcode");

L_MOV: R(a) = R(d_); NEXT();
L_KGET: R(a) = p->k[d_]; NEXT();
L_KSHORT: R(a) = num((double)(int16_t)(uint16_t)d_); NEXT();
L_KPRI: R(a) = d_ == 0 ? NIL : d_ == 1 ? FALSE : TRUE; NEXT();
L_KNIL: for (uint32_t i = a; i <= d_; i++) base[i] = NIL; NEXT();

L_NOT: R(a) = boo(isFalsy(R(d_))); NEXT();
L_UNM: {
    Value x = R(d_);
    if (isNum(x)) R(a) = num(-asNum(x));
    else {
        SAVEPC();
        double v;
        if (coerce(x, &v)) R(a) = arithResult(x, x, -1, -v);
        else R(a) = metaBin(MM_UNM, x, x, "attempt to negate a non-number");
    }
    NEXT();
}
L_LEN: {
    Value x = R(d_);
    if (isKind(x, O_STR)) R(a) = num(((Str *)asObj(x))->len);
    else { SAVEPC(); R(a) = lenValue(x); }
    NEXT();
}
L_BNOT: {
    Value x = R(d_);
    if (isNum(x)) R(a) = bitResult(x, x, ~(int64_t)asNum(x));
    else {
        SAVEPC();
        R(a) = bitResult(x, x, ~cdataToI64(x, "attempt to complement a non-number"));
    }
    NEXT();
}

L_ADDVV: ARITH(A_ADD, asNum(x_) + asNum(y_), R(BREG), R(CREG));
L_SUBVV: ARITH(A_SUB, asNum(x_) - asNum(y_), R(BREG), R(CREG));
L_MULVV: ARITH(A_MUL, asNum(x_) * asNum(y_), R(BREG), R(CREG));
L_DIVVV: ARITH(A_DIV, asNum(x_) / asNum(y_), R(BREG), R(CREG));
L_MODVV: ARITH(A_MOD, modDouble(asNum(x_), asNum(y_)), R(BREG), R(CREG));
L_POWVV: ARITH(A_POW, pow(asNum(x_), asNum(y_)), R(BREG), R(CREG));
L_IDIVVV: ARITH(A_IDIV, floor(asNum(x_) / asNum(y_)), R(BREG), R(CREG));
L_ADDVK: ARITH(A_ADD, asNum(x_) + asNum(y_), R(BREG), p->k[CREG]);
L_SUBVK: ARITH(A_SUB, asNum(x_) - asNum(y_), R(BREG), p->k[CREG]);
L_MULVK: ARITH(A_MUL, asNum(x_) * asNum(y_), R(BREG), p->k[CREG]);
L_DIVVK: ARITH(A_DIV, asNum(x_) / asNum(y_), R(BREG), p->k[CREG]);
L_MODVK: ARITH(A_MOD, modDouble(asNum(x_), asNum(y_)), R(BREG), p->k[CREG]);
L_POWVK: ARITH(A_POW, pow(asNum(x_), asNum(y_)), R(BREG), p->k[CREG]);
L_IDIVVK: ARITH(A_IDIV, floor(asNum(x_) / asNum(y_)), R(BREG), p->k[CREG]);
L_SUBKV: ARITH(A_SUB, asNum(x_) - asNum(y_), p->k[BREG], R(CREG));
L_DIVKV: ARITH(A_DIV, asNum(x_) / asNum(y_), p->k[BREG], R(CREG));

L_BANDVV: BIT(0, ix_ & iy_, R(BREG), R(CREG));
L_BORVV: BIT(1, ix_ | iy_, R(BREG), R(CREG));
L_BXORVV: BIT(2, ix_ ^ iy_, R(BREG), R(CREG));
L_SHLVV: BIT(3, (int64_t)((uint64_t)ix_ << (iy_ & 63)), R(BREG), R(CREG));
L_SHRVV: BIT(4, (int64_t)((uint64_t)ix_ >> (iy_ & 63)), R(BREG), R(CREG));
L_SARVV: BIT(5, ix_ >> (iy_ & 63), R(BREG), R(CREG));
L_BANDVK: BIT(0, ix_ & iy_, R(BREG), p->k[CREG]);
L_BORVK: BIT(1, ix_ | iy_, R(BREG), p->k[CREG]);
L_BXORVK: BIT(2, ix_ ^ iy_, R(BREG), p->k[CREG]);
L_SHLVK: BIT(3, (int64_t)((uint64_t)ix_ << (iy_ & 63)), R(BREG), p->k[CREG]);
L_SHRVK: BIT(4, (int64_t)((uint64_t)ix_ >> (iy_ & 63)), R(BREG), p->k[CREG]);
L_SARVK: BIT(5, ix_ >> (iy_ & 63), R(BREG), p->k[CREG]);

L_CAT: {
    SAVEPC();
    R(a) = concatRange(base, BREG, CREG);
    NEXT();
}

L_ISLT: CMP(0, asNum(x_) < asNum(y_), R(d_));
L_ISGE: CMP_NOT(0, asNum(x_) < asNum(y_), R(d_));
L_ISLE: CMP(2, asNum(x_) <= asNum(y_), R(d_));
L_ISGT: CMP_NOT(2, asNum(x_) <= asNum(y_), R(d_));
L_ISEQV: CMP(4, asNum(x_) == asNum(y_), R(d_));
L_ISNEV: CMP(5, asNum(x_) != asNum(y_), R(d_));
L_ISEQK: {
    Value x = R(a), y = p->k[d_];
    int cond;
    if (isNum(x) && isNum(y)) cond = asNum(x) == asNum(y);
    else {
        SAVEPC();
        cond = (isCdata(x) || isCdata(y)) ? valueEq(x, y) : (x == y);
    }
    if (!cond) pc++;
    NEXT();
}
L_ISNEK: {
    Value x = R(a), y = p->k[d_];
    int cond;
    if (isNum(x) && isNum(y)) cond = asNum(x) != asNum(y);
    else {
        SAVEPC();
        cond = (isCdata(x) || isCdata(y)) ? !valueEq(x, y) : (x != y);
    }
    if (!cond) pc++;
    NEXT();
}
L_ISEQP: {
    Value want = d_ == 0 ? NIL : d_ == 1 ? FALSE : TRUE;
    int cond = (isCdata(R(a))) ? valueEq(R(a), want) : (R(a) == want);
    if (!cond) pc++;
    NEXT();
}
L_ISNEP: {
    Value want = d_ == 0 ? NIL : d_ == 1 ? FALSE : TRUE;
    int cond = (isCdata(R(a))) ? !valueEq(R(a), want) : (R(a) != want);
    if (!cond) pc++;
    NEXT();
}
L_ISLTK: CMP(0, asNum(x_) < asNum(y_), p->k[d_]);
L_ISGEK: CMP_NOT(0, asNum(x_) < asNum(y_), p->k[d_]);
L_ISLEK: CMP(2, asNum(x_) <= asNum(y_), p->k[d_]);
L_ISGTK: CMP_NOT(2, asNum(x_) <= asNum(y_), p->k[d_]);
L_IST: if (isFalsy(R(d_))) pc++; NEXT();
L_ISF: if (!isFalsy(R(d_))) pc++; NEXT();
L_ISTC: R(a) = R(d_); if (isFalsy(R(d_))) pc++; NEXT();
L_ISFC: R(a) = R(d_); if (!isFalsy(R(d_))) pc++; NEXT();

L_JMP: {
    if (a) closeAt(base + a);
    pc += (int32_t)d_ - 0x8000;
    NEXT();
}
L_LOOP: NEXT();  // loop-header marker; d is the loop extent, never taken
L_FORI: {
    Value vi = R(a), vl = R(a + 1), vs = R(a + 2);
    SAVEPC();
    double init = toNum(vi, "'for' initial value must be a number");
    double limit = toNum(vl, "'for' limit must be a number");
    double step = toNum(vs, "'for' step must be a number");
    // FORL reads R[a]/R[a+2] directly, so a string bound must not survive.
    R(a) = num(init);
    R(a + 1) = num(limit);
    R(a + 2) = num(step);
    int run = (step > 0) ? (init <= limit) : (init >= limit);
    if (!run) pc += (int32_t)d_ - 0x8000;
    else { R(a + 3) = num(init);
}
    NEXT();
}
L_FORL: {
    double step = asNum(R(a + 2));
    double idx = asNum(R(a)) + step;
    double limit = asNum(R(a + 1));
    R(a) = num(idx);
    if (step > 0) {
        if (__builtin_expect(idx > limit, 0)) NEXT();
    } else {
        if (__builtin_expect(idx < limit, 0)) NEXT();
    }
    R(a + 3) = num(idx);
    pc += (int32_t)d_ - 0x8000;
    NEXT();
}
L_ISNEXT: {
    uint32_t *target = (uint32_t *)(pc + ((int32_t)d_ - 0x8000));
    uint32_t tin = *target;
    uint32_t top_ = tin & 0xFF;
    int can = a >= 3 && a < FSZ();
    Value iter = can ? R(a - 3) : NIL;
    if (can && top_ == OP_ITERC && iter == G.nextFn && isKind(R(a - 2), O_TAB) &&
        isNil(R(a - 1)) && (((tin >> 16) & 0xFF) <= 3)) {
        *target = (tin & 0xFFFFFF00u) | OP_ITERN;
        R(a - 1) = num(0);
    } else if (can && top_ == OP_ITERC && iter == G.ipairsAux) {
        *target = (tin & 0xFFFFFF00u) | OP_ITERI;
        if (isNil(R(a - 1))) R(a - 1) = num(0);
    } else if (can && top_ == OP_ITERN) {
        // A later entry keeps the specialization while the shape still matches
        // and restores the generic iterator only on a mismatch (src/ops.lua).
        if (iter != G.nextFn || !isKind(R(a - 2), O_TAB) || !isNil(R(a - 1)))
            *target = (tin & 0xFFFFFF00u) | OP_ITERC;
    } else if (can && top_ == OP_ITERI && iter != G.ipairsAux) {
        *target = (tin & 0xFFFFFF00u) | OP_ITERC;
    }
    pc = target;
    NEXT();
}
L_ITERC: {
    R(a) = R(a - 3);
    R(a + 1) = R(a - 2);
    R(a + 2) = R(a - 1);
    ca = (int)a;
    cnargs = 2;
    cwant = (int32_t)((ins >> 16) & 0xFF) - 1;
    goto doCall;
}
L_ITERL: {
    if (!isNil(R(a))) {
        // ITERN/ITERI keep their own control slot; only generic ITERC copies
        // the first result back as the next control.
        uint32_t prevop = pc[-2] & 0xFF;
        if (prevop != OP_ITERN && prevop != OP_ITERI) R(a - 1) = R(a);
        pc += (int32_t)d_ - 0x8000;
    }
    NEXT();
}

L_TNEW: {
    SAVEPC();
    R(a) = obj(newTablePrealloc(BREG, CREG ? (1u << CREG) : 0));
    NEXT();
}
L_GGET: {
    SAVEPC();
    R(a) = getStrHint(p->hint, HINTIDX(), G.globals, p->k[d_]);
    NEXT();
}
L_GSET: {
    SAVEPC();
    setStrHint(p->hint, HINTIDX(), G.globals, p->k[d_], R(a));
    NEXT();
}
L_TGETV: {
    Value t = R(BREG), k = R(CREG);
    SAVEPC();
    R(a) = getIndex(t, k);
    NEXT();
}
L_TGETS: {
    SAVEPC();
    R(a) = getStrHint(p->hint, HINTIDX(), R(BREG), p->k[CREG]);
    NEXT();
}
L_TGETI: {
    SAVEPC();
    R(a) = getIndex(R(BREG), num((double)CREG));
    NEXT();
}
L_TSETV: {
    Value t = R(BREG), k = R(CREG), v = R(a);
    if (setIndexFast(t, k, v)) NEXT();
    SAVEPC();
    setIndex(t, k, v);
    NEXT();
}
L_TSETS: {
    SAVEPC();
    setStrHint(p->hint, HINTIDX(), R(BREG), p->k[CREG], R(a));
    NEXT();
}
L_TSETI: {
    if (setIndexFast(R(BREG), num((double)CREG), R(a))) NEXT();
    SAVEPC();
    setIndex(R(BREG), num((double)CREG), R(a));
    NEXT();
}
L_SELF: {
    Value receiver = R(BREG);
    SAVEPC();
    Value fn = getStrHint(p->hint, HINTIDX(), receiver, p->k[CREG]);
    R(a) = fn;
    R(a + 1) = receiver;
    NEXT();
}
L_SETLIST: {
    uint32_t n = BREG ? BREG - 1 : (uint32_t)(G.top - (base + a + 1));
    uint32_t start = (uint32_t)asNum(p->k[CREG]);
    SAVEPC();
    Table *t = checkTab(R(a), "SETLIST expects a table");
    tabSetList(t, start, base + a + 1, (int)n, 1);
    NEXT();
}

L_UGET: {
    Upval *u = cl->uv[d_];
    Value v = *u->v;
    R(a) = v;
    NEXT();
}
L_USET: {
    Upval *u = cl->uv[d_];
    Value v = R(a);
    if (u->v == &u->closed) gcBarrier(&u->head, v);
    *u->v = v;
    NEXT();
}
L_UCLO: closeAt(base + a); NEXT();
L_FNEW: {
    SAVEPC();
    Proto *np = (Proto *)asObj(p->k[d_]);
    Closure *n = newClosure(np);
    R(a) = obj(n);
    for (uint32_t j = 0; j < np->nupvals; j++) {
        int16_t desc = np->uvdesc[j];
        n->uv[j] = desc >= 0 ? findUpval(base + (uint32_t)desc)
                             : cl->uv[(uint32_t)(-desc - 1)];
    }
    NEXT();
}

L_CALL: {
    ca = (int)a;
    cnargs = ((ins >> 16) & 0xFF) ? (int)((ins >> 16) & 0xFF) - 1
                                  : (int)(G.top - (base + a + 1));
    cwant = ((ins >> 24) & 0xFF) ? (int32_t)((ins >> 24) & 0xFF) - 1 : -1;
    goto doCall;
}

doCall: {
    Value fn = R(ca);
    if (isKind(fn, O_CLO)) {
        SAVEPC();
        pushFrame((Closure *)asObj(fn), base + ca, cnargs, cwant);
        f = G.frame;
        cl = f->cl;
        p = cl->p;
        base = f->base;
        pc = f->pc;
        continue;
    }
    // A native writes at R[ca..]; its argument list (b=0 may pass framesize)
    // must stay below top for the native's own nested calls.
    int cap = (int)(G.stack + LJ_STACK - (base + ca));
    if (cap < 0) cap = 0;
    int got;
    Value *argEnd = base + ca + 1 + cnargs;
    Value *newTop = base + FSZ();
    if (argEnd > newTop) newTop = argEnd;
    G.top = newTop;
    if (isKind(fn, O_NAT)) {
        G.nativeRetCap = cap;
        got = ((Native *)asObj(fn))->fn(base + ca + 1, cnargs, base + ca);
    } else {
        got = callBound(fn, base + ca + 1, cnargs, base + ca, cwant, cap);
    }
    if (got < 0) got = 0;
    if (cwant < 0) {
        G.top = base + ca + got;
    } else {
        for (int i = got; i < cwant; i++) base[ca + i] = NIL;
        G.top = base + FSZ();
    }
    NEXT();
}

L_CALLT: {
    Value fn = R(a);
    int nargs = ((ins >> 16) & 0xFF) ? (int)((ins >> 16) & 0xFF) - 1
                                     : (int)(G.top - (base + a + 1));
    int32_t want = f->nres;
    Value *func = f->func;
    Value *oldbase = base;
    int olda = (int)a;
    closeAt(base);
    G.nframes--;
    G.frame = G.nframes ? &G.frames[G.nframes - 1] : NULL;
    if (isKind(fn, O_CLO)) {
        // The replaced frame's call slot is func; the callee's arguments must
        // sit at func+1, so move them down out of the abandoned window.
        if (nargs > 0) memmove(func + 1, oldbase + olda + 1, (size_t)nargs * sizeof(Value));
        *func = fn;
        pushFrame((Closure *)asObj(fn), func, nargs, want);
        f = G.frame;
        cl = f->cl;
        p = cl->p;
        base = f->base;
        pc = f->pc;
        continue;
    }
    int cap = (int)(G.stack + LJ_STACK - func);
    if (cap < 0) cap = 0;
    int got;
    // Same as doCall: the native's args are in the abandoned window and must
    // stay below top, including a b=0 list past framesize.
    Value *argEnd = oldbase + olda + 1 + nargs;
    Value *newTop = oldbase + FSZ();
    if (argEnd > newTop) newTop = argEnd;
    G.top = newTop;
    if (isKind(fn, O_NAT)) {
        G.nativeRetCap = cap;
        got = ((Native *)asObj(fn))->fn(oldbase + olda + 1, nargs, func);
    } else {
        got = callBound(fn, oldbase + olda + 1, nargs, func, want, cap);
    }
    if (got < 0) got = 0;
    if (want >= 0) for (int i = got; i < want; i++) func[i] = NIL;
    if (G.nframes == baseFrames) {
        G.top = func + (want >= 0 && got < want ? want : got);
        return got;
    }
    Frame *caller = &G.frames[G.nframes - 1];
    G.frame = caller;
    G.top = want < 0 ? func + got : caller->base + caller->cl->p->framesize;
    f = caller;
    cl = f->cl;
    p = cl->p;
    base = f->base;
    pc = RESUME();
    continue;
}

L_RET: {
    int n = d_ ? (int)d_ - 1 : (int)(G.top - (base + a));
    Value *src = base + a;
    closeAt(base);
    if (finishFrame(src, n, baseFrames)) return n;
    f = G.frame;
    cl = f->cl;
    p = cl->p;
    base = f->base;
    pc = RESUME();
    continue;
}
L_RET0: {
    closeAt(base);
    if (finishFrame(base + a, 0, baseFrames)) return 0;
    f = G.frame; cl = f->cl; p = cl->p; base = f->base; pc = RESUME();
    continue;
}
L_RET1: {
    closeAt(base);
    if (finishFrame(base + a, 1, baseFrames)) return 1;
    f = G.frame; cl = f->cl; p = cl->p; base = f->base; pc = RESUME();
    continue;
}
L_VARG: {
    int nva = (int)(f->base - f->func) - 1 - (int)p->numparams;
    if (nva < 0) nva = 0;
    // The extra actuals sit just above the fixed parameter slots.
    Value *src = f->func + 1 + p->numparams;
    uint32_t want = ((ins >> 16) & 0xFF) ? (uint32_t)((ins >> 16) & 0xFF) - 1 : (uint32_t)nva;
    uint32_t n = want < (uint32_t)nva ? want : (uint32_t)nva;
    for (uint32_t i = 0; i < n; i++) {
        R(a + i) = src[i];
    }
    if (!((ins >> 16) & 0xFF)) {
        G.top = base + a + nva;
    } else {
        for (uint32_t i = n; i < want; i++) R(a + i) = NIL;
    }
    NEXT();
}
L_VARGT: {
    int nva = (int)(f->base - f->func) - 1 - (int)p->numparams;
    if (nva < 0) nva = 0;
    Value *src = f->func + 1 + p->numparams;
    SAVEPC();
    Table *t = newTablePrealloc((uint32_t)nva, 1);
    tabSetListPrefix(t, src, nva, 1);
    tabSet(t, str("n"), num((double)nva));
    R(a) = obj(t);
    NEXT();
}

L_ITERN: {
    int st_ = iterN(base, a);
    if (!st_) goto L_GENITER;
    NEXT();
}

L_ITERI: {
    SAVEPC();
    int st_ = iterI(base, a);
    if (!st_) goto L_GENITER;
    NEXT();
}

// The generic iterator path for a specialized ITERN/ITERI that no longer
// matches its shape.  Layout is ITERC's: R[a-3] f, R[a-2] state, R[a-1] ctrl.
L_GENITER: {
    Value fn = R(a - 3);
    Value args[2] = { R(a - 2), R(a - 1) };
    int want = (int)((ins >> 16) & 0xFF) - 1;
    if (want < 0) want = 0;
    SAVEPC();
    G.top = base + FSZ();
    int got = callBound(fn, args, 2, base + a, want, want);
    for (int i = got; i < want; i++) base[a + i] = NIL;
    // ITERL skips the generic control copy for ITERN/ITERI, so the fallback
    // has to perform it here or the next iteration would reuse the old control
    // and call the iterator with the same arguments forever.
    R(a - 1) = R(a);
    G.top = base + FSZ();
    NEXT();
}
}   // for (;;)
}
