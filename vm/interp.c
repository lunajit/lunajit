#include <math.h>
#include <string.h>

#include "bytecode.h"
#include "cdata.h"
#include "call.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "interp.h"
#include "jitruntime.h"
#include "meta.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

Value stack[STACK];
size_t stackTop;
Value globals = NIL;
Value compilerFn = NIL;
const CType *jitType;

Upval *openLists[MAXFRAMES];

void gcMarkOpenLists(void) {
    for (size_t i = 0; i < MAXFRAMES; i++)
        for (Upval *upval = openLists[i]; upval; upval = upval->next)
            gcMarkObj(upval);
}

// Registers the GC mark hook once, on the first run().
static int openListsHooked;

// GETFIELD/SETFIELD key: the constant index in c.
static inline Value constKey(const Proto *proto, uint8_t c) {
    return proto->consts[c];
}

// One inline Lua-to-Lua call frame: L_CALL pushes the caller's interpreter state
// here instead of recursing through call()/run(), and L_RET restores it.  st[]
// lives on run()'s C stack, so a full-depth recursion does not grow the C stack
// one run() frame per Lua call.  Each frame's traceback record lives here too,
// so tracebacks and pcall unwinding see the same chain as before.
typedef struct {
    Closure *cl;               // the caller's closure
    Value *R;                  // the caller's register base
    Proto *p;
    const uint8_t *code, *ip;  // resume right after the CALL
    Upval *open;               // the caller's open upvalue list
    Value *va;                 // the caller's varargs (past the declared params)
    size_t frame;              // the caller's stack offset
    int top, nout;             // the caller's frame top and result count
    int nva;                   // the caller's vararg count
    int retOff, want;          // results land at R[retOff..], padded to want
    ErrFrame ef;               // this frame's traceback record
    int efDepth;               // the st[] slot holding this frame's record
} CallState;

int run(Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    // Inline call frames; the VM stack bounds the total Lua frame count.
    CallState st[STACK / REGS];
    int depth = 0;
    Proto *p = cl->proto;
    if (stackTop + REGS > STACK) fail("stack overflow");

    Value *R = &stack[stackTop];
    size_t frame = stackTop;
    stackTop += REGS;

    // Only the registers the compiler says the chunk can touch need clearing;
    // numRegs == 0 means an image without the field.
    int nregs = p->numRegs ? p->numRegs : REGS;
    for (int i = 0; i < nregs; i++) R[i] = NIL;
    R[0] = globals;
    int numParams = p->numParams;
    for (int i = 0; i < numParams && i < nargs; i++) R[i + 1] = args[i];

    // Extra arguments stay in the caller's frame, which outlives this one.
    Value *va = args + numParams;
    int nva = nargs > numParams ? nargs - numParams : 0;

    // The open-upvalue list head lives in this frame's slice of the global
    // openLists array, not in a local: an Upval on the list is reachable from
    // nothing else while it is open, and the conservative scan is not obliged to
    // find a local, whose failure mode is silent.
    Upval **openCell = &openLists[frame / REGS];
    *openCell = NULL;
    Upval *open = NULL;
    if (!openListsHooked) { openListsHooked = 1; gcAtMark(gcMarkOpenLists); }
    const uint8_t *code = p->code;
    // ip points at the next instruction; jumps advance it by offset*4, and the
    // targets are validated when the bytecode is read.
    const uint8_t *ip = code;
    int top = 0, nout = 0;

    // This frame's traceback record is a local, and only this frame's: an inline
    // call keeps its record in the CallState slot it pushes, and `curEf` is the
    // one that is running.
    ErrFrame ef = { errTop, cl, NULL };
    ErrFrame *curEf = &ef;
    errTop = &ef;

#define CURPC ((int)((i - code) / 4))

    // Threaded dispatch: computed goto is a gcc/clang extension.  The range
    // designator fills every byte with no handler, so the hot dispatch needs no
    // range check.
#if defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Woverride-init"
#endif
    static const void *dispatch[256] = {
        [0 ... 255] = &&L_BADOP,
        [MOVE] = &&L_MOVE, [LOADK] = &&L_LOADK,
        [GETTAB] = &&L_GETTAB, [SETTAB] = &&L_SETTAB,
        [GETFIELD] = &&L_GETFIELD, [SETFIELD] = &&L_SETFIELD,
        [SELF] = &&L_SELF, [SETLISTK] = &&L_SETLISTK, [NEWREC] = &&L_NEWREC,
        [NEWTAB] = &&L_NEWTAB, [LEN] = &&L_LEN,
        [NOT] = &&L_NOT, [UNM] = &&L_UNM, [BNOT] = &&L_BNOT,
        [ADD] = &&L_ADD, [SUB] = &&L_SUB, [MUL] = &&L_MUL,
        [DIV] = &&L_DIV, [IDIV] = &&L_IDIV, [MOD] = &&L_MOD,
        [POW] = &&L_POW,
        [ADDK] = &&L_ADDK, [SUBK] = &&L_SUBK, [MULK] = &&L_MULK, [MODK] = &&L_MODK,
        [BAND] = &&L_BAND, [BOR] = &&L_BOR, [BXOR] = &&L_BXOR,
        [SHL] = &&L_SHL, [SHR] = &&L_SHR, [SAR] = &&L_SAR,
        [CONCAT] = &&L_CONCAT, [EQ] = &&L_EQ, [LT] = &&L_LT,
        [LE] = &&L_LE,
        [JMP] = &&L_JMP, [JF] = &&L_JF, [CALL] = &&L_CALL,
        [RET] = &&L_RET,
        [CLOSURE] = &&L_CLOSURE, [GETUPV] = &&L_GETUPV,
        [SETUPV] = &&L_SETUPV,
        [CLOSE] = &&L_CLOSE, [VARARG] = &&L_VARARG,
        [SETLIST] = &&L_SETLIST, [FPREP] = &&L_FPREP,
        [FLOOP] = &&L_FLOOP, [FFLOOP] = &&L_FFLOOP,
    };
#if defined(__GNUC__)
#pragma GCC diagnostic pop
#endif
    const uint8_t *i;
    uint8_t a, b, c;
#define NEXT()                                                  \
    do {                                                        \
        i = ip; ip += 4;                                        \
        a = i[1]; b = i[2]; c = i[3];                           \
        profExec(p, i[0], (uint32_t)CURPC);                     \
        goto *dispatch[i[0]];                                   \
    } while (0)

    NEXT();
L_MOVE: R[a] = R[b]; NEXT();
L_LOADK: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            R[a] = p->consts[bc];
            NEXT();
        }
L_GETTAB: {
            curEf->ip = i;
            Value t = R[b], k = R[c];
            if (!getTabFast(t, k, &R[a]) && !getByteCdata(t, k, &R[a])) R[a] = index(t, k);
            NEXT();
        }
L_GETFIELD: {
            curEf->ip = i;
            Value t = R[b], k = constKey(p, c);
            if (!getTabFast(t, k, &R[a])) R[a] = index(t, k);
            NEXT();
        }
L_SELF: {
            curEf->ip = i;
            // The receiver is the table itself, not the result of the lookup.
            // It is stored before the lookup, which can run a metamethod that
            // allocates, and R[b] may be the slot being overwritten.
            Value t = R[b];
            R[a + 1] = t;
            Value k = constKey(p, c);
            if (!getTabFast(t, k, &R[a])) R[a] = index(t, k);
            NEXT();
        }
L_SETTAB: {
            curEf->ip = i;
            Value t = R[a], k = R[b], v = R[c];
            if (!setTabFast(t, k, v)) newindex(t, k, v);
            NEXT();
        }
L_SETFIELD: {
            curEf->ip = i;
            Value t = R[a], v = R[b], k = constKey(p, c);
            if (!setTabFast(t, k, v)) newindex(t, k, v);
            NEXT();
        }
L_NEWTAB: {
            curEf->ip = i;
            R[a] = obj(newTablePrealloc(b, c));
            NEXT();
        }
L_LEN: curEf->ip = i; R[a] = isKind(R[b], O_STR) ? num(((Str *)asObj(R[b]))->len) : jitRtLen(R[b]); NEXT();
L_NOT: R[a] = boo(isFalsy(R[b])); NEXT();
L_UNM: {
    	        double x;
    	        if (isNum(R[b])) R[a] = num(-asNum(R[b]));
    	        else {
    	            curEf->ip = i;
    	            if (coerce(R[b], &x)) R[a] = arithResult(R[b], R[b], ARITH_UNM, -x);
    	            else R[a] = metaBin(MM_UNM, R[b], R[b], "attempt to negate a non-number");
    	        }
    	        NEXT();
    	    }
L_BNOT:
            curEf->ip = i;
            R[a] = bitResult(R[b], R[b], ~toInt(R[b], "attempt to complement a non-number"));
            NEXT();

// Both operands plain numbers: no metamethod can apply, so only the slow path
// needs the out-of-line helpers and the traceback pc.
#define ARITH(expr) { double x, y; \
    	                  if (isNum(R[b]) && isNum(R[c])) { \
    	                      x = asNum(R[b]); y = asNum(R[c]); R[a] = num((expr)); \
    	                  } \
    	                  else { \
    	                      curEf->ip = i; \
    	                      if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = arithResult(R[b], R[c], (int)(i[0] - ADD), (expr)); \
    	                      else R[a] = metaBin(MM_ADD + (i[0] - ADD), R[b], R[c], \
    	                                          "attempt to perform arithmetic on a non-number"); \
    	                  } \
    	                  NEXT(); }
#define BITOP(expr) { curEf->ip = i; \
                      int64_t x = toInt(R[b], "attempt to perform bitwise op on a non-number"), \
                              y = toInt(R[c], "attempt to perform bitwise op on a non-number"); \
                      R[a] = bitResult(R[b], R[c], (expr)); NEXT(); }
// R[a] = R[b] <op> K[c], where the constant follows the LOADK convention.
#define ARITHK(mm, arith, expr) { Value kv = p->consts[c]; \
    double x, y; \
    if (isNum(R[b]) && isNum(kv)) { \
        x = asNum(R[b]); y = asNum(kv); R[a] = num((expr)); \
    } else { \
        curEf->ip = i; \
        if (coerce(R[b], &x) && coerce(kv, &y)) R[a] = arithResult(R[b], kv, arith, (expr)); \
        else R[a] = metaBin(mm, R[b], kv, \
                            "attempt to perform arithmetic on a non-number"); \
    } \
    NEXT(); }

L_ADD: ARITH(x + y)
L_SUB: ARITH(x - y)
L_MUL: ARITH(x * y)
L_DIV: ARITH(x / y)
L_IDIV: ARITH(floor(x / y))
L_MOD: ARITH(x - floor(x / y) * y)
L_POW: ARITH(pow(x, y))
L_ADDK: ARITHK(MM_ADD, ARITH_ADD, x + y)
L_SUBK: ARITHK(MM_ADD + 1, ARITH_SUB, x - y)
L_MULK: ARITHK(MM_ADD + 2, ARITH_SUB + 1, x * y)
L_MODK: ARITHK(MM_ADD + 5, ARITH_ADD + 5, x - floor(x / y) * y)
L_BAND: BITOP(x & y)
L_BOR: BITOP(x | y)
L_BXOR: BITOP(x ^ y)
L_SHL: BITOP((int64_t)((uint64_t)x << (y & 63)))
L_SHR: BITOP((int64_t)((uint64_t)x >> (y & 63)))
L_SAR: BITOP(x >> (y & 63))
L_CONCAT: curEf->ip = i; R[a] = jitRtConcat(R[b], R[c]); NEXT();
L_EQ:
            if (R[b] == R[c]) R[a] = TRUE;
            else if ((isKind(R[b], O_CD) || isKind(R[c], O_CD))) {
                // Numeric cdata compares with numbers by value.
                double x, y;
                R[a] = boo(coerce(R[b], &x) && coerce(R[c], &y) && x == y);
            }
            else if (isKind(R[b], O_TAB) && isKind(R[c], O_TAB) && !isNil(getmeta(R[b], MM_EQ))) {
                curEf->ip = i;
                R[a] = boo(!isFalsy(call1(getmeta(R[b], MM_EQ), R[b], R[c])));
            }
            else R[a] = FALSE;
            NEXT();
L_LT:
            if (isNum(R[b]) && isNum(R[c])) {
                R[a] = boo(asNum(R[b]) < asNum(R[c]));
            } else if (isKind(R[b], O_STR) && isKind(R[c], O_STR)) {
                // Strings may contain NUL bytes, so compare by length.
                Str *x = asObj(R[b]), *y = asObj(R[c]);
                int d = memcmp(x->data, y->data, x->len < y->len ? x->len : y->len);
                R[a] = boo(d ? d < 0 : x->len < y->len);
            } else {
                curEf->ip = i;
                double x, y;
                if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = boo(x < y);
                else R[a] = boo(!isFalsy(metaBin(MM_LT, R[b], R[c],
                                                 "attempt to compare incompatible values")));
            }
            NEXT();
L_LE:
            // A native <=, not !(b < a): the latter would report NaN <= x as
            // true.
            if (isNum(R[b]) && isNum(R[c])) {
                R[a] = boo(asNum(R[b]) <= asNum(R[c]));
            } else if (isKind(R[b], O_STR) && isKind(R[c], O_STR)) {
                Str *x = asObj(R[b]), *y = asObj(R[c]);
                int d = memcmp(x->data, y->data, x->len < y->len ? x->len : y->len);
                R[a] = boo(d ? d < 0 : x->len <= y->len);
            } else {
                curEf->ip = i;
                double x, y;
                if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = boo(x <= y);
                else {
                    Value h = getmeta(R[b], MM_LE);
                    if (isNil(h)) h = getmeta(R[c], MM_LE);
                    if (isNil(h)) {
                        // Lua's fallback: a <= b is `not (b < a)`.
                        R[a] = boo(!isFalsy(metaBin(MM_LT, R[c], R[b],
                                                     "attempt to compare incompatible values")));
                    } else {
                        R[a] = boo(!isFalsy(call1(h, R[b], R[c])));
                    }
                }
            }
            NEXT();
L_JMP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            int16_t off = (int16_t)bc;
            // A backwards jump is a while/repeat back edge: the same hot-loop
            // trigger the numeric-for ops use.
            if (jitOn() && off < 0) {
                Proto *proto = cl->proto;
                int thisPc = CURPC;
                int which = -1;
                if (isKind(proto->region, O_CD) && proto->regionPc == thisPc) which = 0;
                else if (isKind(proto->region2, O_CD) && proto->regionPc2 == thisPc) which = 1;
                if (which >= 0) {
                    Value reg = which ? proto->region2 : proto->region;
                    Jit *jit = (Jit *)((CData *)asObj(reg))->data;
                    if (jit->bails > JIT_MAX_BAILS) {
                        if (which) proto->region2 = FALSE; else proto->region = FALSE;
                    } else {
                        ef.ip = i;
                        int cont = jitRunCode(jit, cl, R, 0, R, 0);
                        // The region runs the loop to completion and returns the
                        // pc after the loop, or <= 0 after a guard failure.
                        ip = code + (size_t)(cont > 0 ? cont - 1 : thisPc) * 4;
                        if (cont <= 0) { if (profEnabled) profBail(); jit->bails++; }
                        NEXT();
                    }
                } else if ((isNil(proto->region) || isNil(proto->region2)) && jitTick(cl)) {
                    jitHotLoop(cl, thisPc);
                }
            }
            ip += off * 4;
            NEXT();
        }
L_JF: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            if (isFalsy(R[a])) {
                ip += (int16_t)bc * 4;
            }
            NEXT();
        }
L_CALL: {
            curEf->ip = i;
            int callArgs = b ? b - 1 : top - a - 1;
            int want = c ? c - 1 : -1;
            if (a + 1 + callArgs > REGS) fail("too many arguments");
            int got;
            Value fn = R[a];
            if (isKind(fn, O_CLO)) {
                Closure *callee = asObj(fn);
                Proto *calleeProto = callee->proto;
                Value jitValue = calleeProto->jit;
                if (isKind(jitValue, O_CD)) {
                    got = callJit(asObj(jitValue), callee, &R[a + 1], callArgs, &R[a], want);
                } else {
                    // Inline: no C call and no run() re-entry.  The hot counter
                    // still runs, so a closure that becomes hot is dispatched
                    // through machine code from its next call on.
                    if (isNil(jitValue) && jitTick(callee)) jitHot(callee, 0);
                    if (stackTop + REGS > STACK) fail("stack overflow");
                    CallState *s = &st[depth++];
                    s->cl = cl; s->R = R; s->p = p; s->code = code; s->ip = ip;
                    s->open = open; s->frame = frame;
                    s->va = va; s->nva = nva;
                    s->top = top; s->nout = nout;
                    s->retOff = a; s->want = want;
                    // The traceback record must outlive the frame, because the
                    // frames below it link to it; `efDepth` names the slot it is
                    // in, so resuming a caller can point the chain back at the
                    // caller's record again.
                    s->efDepth = depth - 1;
                    Value *argp = &R[a + 1];
                    R = &stack[stackTop];
                    frame = stackTop;
                    stackTop += REGS;
                    p = calleeProto;
                    cl = callee;
                    int calleeRegs = p->numRegs ? p->numRegs : REGS;
                    for (int i = 0; i < calleeRegs; i++) R[i] = NIL;
                    R[0] = globals;
                    int calleeParams = p->numParams;
                    for (int i = 0; i < calleeParams && i < callArgs; i++) R[i + 1] = argp[i];
                    // Extra arguments stay in the caller's frame, which outlives
                    // the callee.
                    va = argp + calleeParams;
                    nva = callArgs > calleeParams ? callArgs - calleeParams : 0;
                    open = NULL;
                    *openCell = NULL;   // the callee frame takes its own slot
                    code = p->code;
                    ip = code;
                    top = 0; nout = 0;
                    curEf = &s->ef;
                    *curEf = (ErrFrame){ errTop, callee, NULL };
                    errTop = curEf;
                    NEXT();
                }
            } else {
                got = call(fn, &R[a + 1], callArgs, &R[a], want);
            }
            if (a + got > REGS) fail("too many results");
            if (want < 0) top = a + got;
            else for (int j = got; j < want; j++) R[a + j] = NIL;
            NEXT();
        }
L_RET: {
            nout = b ? b - 1 : top - a;
            if (depth > 0) {
                // Inline return: write the results into the caller's frame and
                // resume it, with no C call.
                CallState *s = &st[depth - 1];
                if (s->want >= 0 && nout > s->want) nout = s->want;
                if (s->retOff + nout > REGS) fail("too many results");
                Value *dst = &s->R[s->retOff];
                for (int j = 0; j < nout; j++) dst[j] = R[a + j];
                if (s->want < 0) s->top = s->retOff + nout;
                else for (int j = nout; j < s->want; j++) dst[j] = NIL;
                while (open) {
                    open->closed = *open->slot;
                    open->slot = &open->closed;
                    open = open->next;
                }
                stackTop = frame;
                depth--;
                cl = s->cl; R = s->R; p = s->p; code = s->code; ip = s->ip;
                open = s->open; frame = s->frame;
                openCell = &openLists[frame / REGS];
                *openCell = open;
                va = s->va; nva = s->nva;
                top = s->top; nout = s->nout;
                // The head of the chain must be the caller's record, or the next
                // call in the caller would link its own record to the callee's,
                // which has already returned.
                curEf = s->efDepth <= 0 ? &ef : &st[s->efDepth - 1].ef;
                errTop = curEf;
                NEXT();
            }
            if (nres >= 0 && nout > nres) nout = nres;
            for (int j = 0; j < nout; j++) ret[j] = R[a + j];
            goto done;
        }
L_CLOSURE: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            curEf->ip = i;
            Proto *sub = asObj(p->consts[bc]);
            // Rooted across the allocation: until newClosure returns, the only
            // reference to `sub` is this local.
            gcPushRoot(sub);
            Closure *n = newClosure(sub);
            gcPopRoot();
            for (int j = 0; j < sub->numUpvals; j++) {
                int16_t d = sub->upvals[j];
                if (d < 0) { n->upvals[j] = cl->upvals[-d - 1]; continue; }
                // Reuse the open upvalue for this slot, so closures over the same
                // local share it.
                Upval *upval = open;
                while (upval && upval->slot != &R[d]) upval = upval->next;
                if (!upval) {
                    upval = gcAllocZeroed(sizeof(Upval), O_UPV);
                    upval->slot = &R[d];
                    upval->closed = NIL;
                    upval->next = open;
                    open = upval;
                }
                n->upvals[j] = upval;
            }
            R[a] = obj(n);
            NEXT();
        }
L_GETUPV: R[a] = *cl->upvals[b - 1]->slot; NEXT();
L_SETUPV: *cl->upvals[a - 1]->slot = R[b]; NEXT();
L_CLOSE: {
            Upval **link = &open;
            while (*link) {
                Upval *upval = *link;
                if (upval->slot < &R[a]) { link = &upval->next; continue; }
                upval->closed = *upval->slot;
                upval->slot = &upval->closed;
                *link = upval->next;
            }
            NEXT();
        }
L_VARARG: {
            curEf->ip = i;
            if (b == 1) {   // pack into a table: `function f(...xs)`
                Table *t = newTable();
                for (int j = 0; j < nva; j++) tabSet(t, num(j + 1), va[j]);
                tabSet(t, newStr("n", 1), num(nva));
                R[a] = obj(t);
                NEXT();
            }
            int want = b ? b - 1 : nva;
            if (a + want > REGS) fail("too many varargs");
            for (int j = 0; j < want; j++) R[a + j] = j < nva ? va[j] : NIL;
            if (!b) top = a + nva;
            NEXT();
        }
L_FPREP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            // Coerce once and write back, so FLOOP stays on the number path.
            curEf->ip = i;
            double it = toNum(R[a], "'for' initial value must be a number");
            double fin = toNum(R[a + 1], "'for' limit must be a number");
            double step = toNum(R[a + 2], "'for' step must be a number");
            R[a] = num(it); R[a + 1] = num(fin); R[a + 2] = num(step);
            if (step < 0 ? it < fin : it > fin) {
                ip += (int16_t)bc * 4;
                NEXT();
            }
            NEXT();
        }
// The shared back-edge of the numeric-for ops: run a compiled region when one
// owns this loop, count towards compilation otherwise, then jump.  The jump
// target was validated when the bytecode was read.
#define LOOP_BACKEDGE(bc) do {                                         \
            if (jitOn()) {                                             \
                curEf->ip = i;                                          \
                int thisPc = CURPC;                                     \
                Proto *proto = cl->proto;                               \
                int which = -1;                                         \
                if (isKind(proto->region, O_CD) && proto->regionPc == thisPc) which = 0; \
                else if (isKind(proto->region2, O_CD) && proto->regionPc2 == thisPc) which = 1; \
                if (which >= 0) {                                       \
                    Value reg = which ? proto->region2 : proto->region;  \
                    Jit *jit = (Jit *)((CData *)asObj(reg))->data;      \
                    if (jit->bails > JIT_MAX_BAILS) {                   \
                        if (which) proto->region2 = FALSE; else proto->region = FALSE; \
                    } else {                                            \
                        if (profEnabled && isNum(R[a]) && isNum(R[a + 1]) && isNum(R[a + 2])) { \
                            /* attribute the region's body ops to the proto's pcs */ \
                            double fin = asNum(R[a + 1]), step = asNum(R[a + 2]), it = asNum(R[a]); \
                            uint64_t iters = 1;                         \
                            if (step > 0 && it <= fin) iters = (uint64_t)((fin - it) / step) + 1; \
                            else if (step < 0 && it >= fin) iters = (uint64_t)((it - fin) / (-step)) + 1; \
                            profRegion(proto, thisPc, iters);           \
                        }                                               \
                        int cont = jitRunCode(jit, cl, R, 0, R, 0);     \
                        if (cont > 0) {                                 \
                            /* completion returns the pc after the FLOOP; any */ \
                            /* other pc is a bail, and has to be counted here */ \
                            /* or a region that fails every iteration is never */ \
                            /* blacklisted.                                 */ \
                            if (cont != thisPc + 2) {                   \
                                if (profEnabled) profBail();            \
                                jit->bails++;                           \
                            }                                           \
                            ip = code + (size_t)(cont - 1) * 4; NEXT();  \
                        }                                               \
                        if (profEnabled) profBail();                    \
                        jit->bails++;                                   \
                        /* resume at the FPREP, which precedes the body */ \
                        ip = i + (int64_t)(int16_t)(bc) * 4;            \
                        NEXT();                                         \
                    }                                                   \
                } else if ((isNil(proto->region) || isNil(proto->region2)) && jitTick(cl)) { \
                    jitHotLoop(cl, thisPc);                             \
                }                                                       \
            }                                                           \
            ip += (int16_t)(bc) * 4;                                    \
            NEXT();                                                     \
        } while (0)
L_FLOOP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            int looping;
            if (isNum(R[a]) && isNum(R[a + 1]) && isNum(R[a + 2])) {
                double fin = asNum(R[a + 1]), step = asNum(R[a + 2]);
                double it = asNum(R[a]) + step;
                R[a] = num(it);
                looping = step < 0 ? it >= fin : it <= fin;
            } else {
                curEf->ip = i;
                double it = toNum(R[a], "'for' counter must be a number");
                double fin = toNum(R[a + 1], "'for' limit must be a number");
                double step = toNum(R[a + 2], "'for' step must be a number");
                it += step;
                R[a] = num(it);
                looping = step < 0 ? it >= fin : it <= fin;
            }
            if (!looping) NEXT();
            LOOP_BACKEDGE(bc);
        }
L_FFLOOP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            // The compiler proved the body never writes R[a..a+2], so the
            // FPREP's coerced numbers survive.
            double fin = asNum(R[a + 1]), step = asNum(R[a + 2]);
            double it = asNum(R[a]) + step;
            R[a] = num(it);
            if (!(step < 0 ? it >= fin : it <= fin)) NEXT();
            LOOP_BACKEDGE(bc);
        }
#undef LOOP_BACKEDGE
L_SETLIST: {
            curEf->ip = i;
            if (!isKind(R[a], O_TAB)) fail("attempt to index a non-table value");
            Table *t = asObj(R[a]);
            double idx = asNum(R[c]);
            for (int j = b; j < top; j++) tabSet(t, num(idx + (j - b)), R[j]);
            NEXT();
        }
L_SETLISTK: {
            curEf->ip = i;
            if (!isKind(R[a], O_TAB)) fail("attempt to index a non-table value");
            tabSetListPrefix(asObj(R[a]), &R[b], c, 1);
            NEXT();
        }
L_NEWREC: {
            curEf->ip = i;
            // The values live in the frame, which is a GC root, so no extra
            // rooting is needed across the allocations inside.
            R[a + 1] = newRecord(R[a], &R[a + 2], 1, b, &p->consts[c]);
            NEXT();
        }
L_BADOP: fail("bad opcode");

#undef NEXT
#undef CURPC
done:
    errTop = curEf->prev;
    // Anything still open points into this frame, which is about to go away.
    while (open) {
        open->closed = *open->slot;
        open->slot = &open->closed;
        open = open->next;
    }
    stackTop = frame;
    openLists[frame / REGS] = NULL;
    // An empty stack is a safe point for queued finalizers: no frame is
    // mid-flight, so the callbacks may run arbitrary Lua.
    if (frame == 0) gcDrainFinalizers();
    return nout;
}
