#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "ffi.h"
#include "gc.h"
#include "interp.h"
#include "meta.h"
#include "strings.h"
#include "tables.h"

Value stack[STACK];
size_t stackTop;
Value globals = NIL;
Value compilerFn = NIL;
const CType *jitType;

// A JIT-compiled function is a struct cdata (see src/jit):
//   +0  code      machine code with the jit calling convention (below)
//   +8  fallback  the interpreted closure as a raw Value (traced by the GC)
//   +16 consts    the constant Values the generated code loads
//   +24 calls     how often the machine code ran
//   +32 bails     how often it bailed out to the interpreter
// The jit calling convention: rdi = argument Values, esi = nargs, rdx =
// result Value slot, rcx = the constant Values, r8 = the closure the code
// was compiled from (for GETUPV/SETUPV/CLOSURE), r9 = nres (for truncating
// dynamic returns). It returns the number of results written, or -1 to bail
// out to the interpreter. A function that keeps bailing is blacklisted and
// stays in the interpreter.
typedef int (*JitFn)(Value *args, int nargs, Value *ret, const void *consts,
                     void *cl, long nres);

#define JIT_MAX_BAILS 16

// ---------------------------------------------------------------- hot calls
//
// Like every method JIT (and LuaJIT's and V8's counters), a closure's proto
// counts its calls; when the count crosses the threshold, the VM hands the
// proto to the Lua-side jit (jit._hot), which compiles it or fails. The
// result lives on the proto: future call()s of any closure sharing it go
// straight to the machine code. LJ_NOJIT turns the counters off;
// LJ_JIT_HOT tunes the threshold.

#define JIT_HOT 56

static int jitThreshold = -1;   // <0: unresolved
static int jitEnabled = 1;      // jit.on()/jit.off() flip this; LJ_NOJIT starts it off
// Compiling runs Lua helpers (the bundled compiler, JIT reflection, and FFI).
// Those helpers must not recursively become hot while they inspect VM memory.
static int jitCompiling;

static int jitThresholdGet(void) {
    if (jitThreshold < 0) {
        const char *s = getenv("LJ_JIT_HOT");
        if (getenv("LJ_NOJIT")) jitEnabled = 0;
        jitThreshold = s ? atoi(s) : JIT_HOT;
    }
    return jitThreshold;
}

// jit.on()/jit.off() (see natJitOn/natJitOff): 0 turns off both the hot
// counters and dispatch into already-compiled machine code.
void jitSetEnabled(int on) { jitEnabled = on != 0; }

static void jitHot(Closure *cl, int fromLoop) {
    if (jitCompiling) { cl->jit = FALSE; cl->region = FALSE; return; }
    // The JIT implementation is compilation infrastructure. Its helper
    // closures can recursively trigger hot compilation, so keep only this
    // bundle interpreted. The compiler and standard library remain eligible.
    const char *name = cl->proto->srcName;
    if (name && (!strcmp(name, "<jit>") || !strcmp(name, "<compiler>") ||
                 !strcmp(name, "src/stdlib/init.lua"))) {
        cl->jit = FALSE;
        cl->region = FALSE;
        return;
    }
    // jit._hot is resolved fresh: at startup the counters can cross the
    // threshold before the jit bundle has published the global, and a cached
    // failure would turn the jit off for the whole process.
    Value m = tabGet(asObj(globals), str("jit"));
    Value h = isKind(m, O_TAB) ? tabGet(asObj(m), str("_hot")) : NIL;
    if (!isKind(h, O_CLO)) { cl->calls = 0; return; }   // not loaded yet: retry later
    cl->jit = FALSE;   // blacklist first: a failing compile never retries
    // Ordinary call hotness keeps the established parameterless subset.
    // A rejected loop region may instead compile its whole function, where
    // parameter slots are required to preserve the loop's values.
    Value args[2] = { obj(cl), boo(fromLoop) }, ret[1];
    int n = fromLoop ? 2 : 1;
    jitCompiling++;
    int got = call(h, args, n, ret, 1);
    jitCompiling--;
    if (got == 1 && isKind(ret[0], O_CD)) cl->jit = ret[0];
}

// A numeric for-loop's back-edge crossed the hot threshold: hand the closure
// and the FLOOP's pc (1-based) to jit._hotloop, which compiles the loop
// region to machine code. From then on the FLOOP case runs the region
// directly; a guard failure inside returns to the interpreter at the FPREP
// (the region body has no observable side effects, so re-running it is
// exact).
static void jitHotLoop(Closure *cl, int floopPc) {
    if (jitCompiling) { cl->jit = FALSE; cl->region = FALSE; return; }
    Value m = tabGet(asObj(globals), str("jit"));
    Value h = isKind(m, O_TAB) ? tabGet(asObj(m), str("_hotloop")) : NIL;
    if (!isKind(h, O_CLO)) { cl->calls = 0; return; }   // not loaded yet: retry later
    cl->region = FALSE;   // blacklist first: a failing compile never retries
    Value args[2] = { obj(cl), num(floopPc + 1) }, ret[1];
    jitCompiling++;
    int got = call(h, args, 2, ret, 1);
    jitCompiling--;
    if (got == 1 && isKind(ret[0], O_CD)) {
        cl->region = ret[0];
        cl->regionPc = floopPc;
    } else {
        // A region containing runtime calls cannot safely restart after a
        // bail, but the whole-function compiler supports those calls and
        // can restart the complete invocation exactly.
        jitHot(cl, 1);
    }
}

// no_sanitize("function"): the call target is raw machine code on an mmap'd
// page; clang's function sanitizer would look for a CFI cookie in front of it.
#if defined(__clang__)
__attribute__((no_sanitize("function")))
#endif
static int callJit(CData *j, Value *args, int nargs, Value *ret, int nres) {
    int64_t calls, bails;
    memcpy(&calls, j->data + 24, 8);
    memcpy(&bails, j->data + 32, 8);
    int got = -1;
    Value fb;
    memcpy(&fb, j->data + 8, 8);
    if (jitEnabled && bails <= JIT_MAX_BAILS) {
        void *code, *consts;
        memcpy(&code, j->data, 8);
        memcpy(&consts, j->data + 16, 8);
        calls++;
        memcpy(j->data + 24, &calls, 8);
        // The closure the code was compiled from is the fallback.
        got = ((JitFn)code)(args, nargs, ret, consts, asObj(fb), nres);
        if (got < 0) {
            bails++;
            memcpy(j->data + 32, &bails, 8);
        }
    }
    if (got >= 0) {
        if (nres >= 0 && got > nres) got = nres;
        return got;
    }
    // A hot-compiled closure stores this same JIT cdata in its `jit` field.
    // Dispatching through call(fb) would therefore re-enter callJit forever
    // after a guard failure; the fallback is guaranteed to be a closure.
    return run(asObj(fb), args, nargs, ret, nres);
}

// ---------------------------------------------------------------- jit runtime
//
// The helpers below are the generated code's window into the VM: the
// Lua-side jit reads their addresses through the jit.rt native (see
// natJitRt in natives.c) and emits bare SysV calls to them for the ops
// that need VM services (tables, strings, globals). Signatures take and
// return Values by value, so a call needs no marshalling. A helper may
// allocate or run metamethods; a collection triggered under it stays safe
// because the GC scans the C stack conservatively, and the generated
// code's register slots live in an ordinary stack frame on it.
// The interpreter's own op cases call the same helpers, so the two never
// drift apart.

Value jitRtGettab(Value t, Value k) {
    // Fast paths: a plain table answers directly, and so does the common
    // one-level __index chain (instance -> class table).
    uint32_t ai;
    if (isKind(t, O_TAB)) {
        Table *tt = asObj(t);
        if (arrayKey(k, &ai) && ai <= tt->alen && !isNil(tt->arr[ai - 1]))
            return tt->arr[ai - 1];
        Value v = tabGet(tt, k);
        if (!isNil(v)) return v;
        if (!tt->meta) return NIL;
        Value h = tabGet(tt->meta, mmName[MM_INDEX]);
        if (isKind(h, O_TAB)) {
            Table *t2 = asObj(h);
            v = tabGet(t2, k);
            if (!isNil(v) || !t2->meta) return v;
        }
    }
    return index(t, k);
}

void jitRtSettab(Value t, Value k, Value v) {
    uint32_t ai;
    if (isKind(t, O_TAB)) {
        Table *tt = asObj(t);
        // Raw write only when the slot already holds a value or no
        // metatable could route the store through __newindex.
        if (arrayKey(k, &ai) && ai <= tt->alen &&
            (!tt->meta || !isNil(tt->arr[ai - 1]))) {
            gcSet(&tt->arr[ai - 1], v);
            return;
        }
        if (!tt->meta) { tabSet(tt, k, v); return; }
        if (!isNil(tabGet(tt, k))) { tabSet(tt, k, v); return; }
    }
    newindex(t, k, v);
}

Value jitRtNewtab(void) { return obj(newTable()); }

Value jitRtConcat(Value x, Value y) {
    char xb[32], yb[32];
    uint32_t xl, yl;
    if ((!isNum(x) && !isKind(x, O_STR) && !isKind(x, O_CD)) ||
        (!isNum(y) && !isKind(y, O_STR) && !isKind(y, O_CD)))
        return metaBin(MM_CONCAT, x, y, "attempt to concatenate a non-string value");
    const char *xs = toStr(x, xb, &xl), *ys = toStr(y, yb, &yl);
    char *buf = malloc(xl + yl + 1);
    if (!buf) fail("out of memory");
    memcpy(buf, xs, xl);
    memcpy(buf + xl, ys, yl);
    Value v = newStr(buf, xl + yl);
    free(buf);
    return v;
}

Value jitRtGlobals(void) { return globals; }

// pow for the POW op: not a Value helper like the others but a bare f64
// function the generated code calls with its operands already in xmm
// registers, exactly like an inlined foreign call. Calling the same libm
// pow the interpreter's ARITH macro calls keeps results bit-identical.
double jitRtPow(double x, double y) { return pow(x, y); }

Value jitRtLen(Value x) {
    Value h = getmeta(x, MM_LEN);
    if (!isNil(h)) return call1(h, x, x);
    if (isKind(x, O_STR)) return num(((Str *)asObj(x))->len);
    if (isKind(x, O_TAB)) return num(tabLen(asObj(x)));
    fail("attempt to get length of a non-string/table value");
    return NIL;   // unreachable: fail longjmps
}

// A general CALL. The generated code's register slots descend from the
// given addresses (slot r+1 is 8 bytes below slot r), so the arguments are
// marshalled into ascending buffers for the VM's call() and the results
// copied back. want < 0 keeps every result and reports the count (the
// generated code tracks it as the frame top); want >= 0 truncates and pads
// with nil, exactly like the interpreter's CALL case. maxout bounds the
// results to the slots the generated frame actually has.
int jitRtCall(Value fn, const Value *argA, int nargs, Value *slotA, int want, int maxout) {
    if (nargs < 0) nargs = 0;
    if (nargs > REGS) fail("too many arguments");
    Value args[REGS], out[REGS];
    for (int j = 0; j < nargs; j++) args[j] = argA[-j];
    int got = call(fn, args, nargs, out, want);
    int n = want >= 0 ? want : got;
    if (n > maxout) fail("too many results");
    for (int j = 0; j < n; j++) slotA[-j] = j < got ? out[j] : NIL;
    return n;
}

// VARARG with a dynamic count: copies the nva varargs into the descending
// slots at slotA and returns the count (the generated code turns it into
// its frame top).
int jitRtVararg(Value *slotA, const Value *va, int nva) {
    if (nva < 0) nva = 0;
    for (int j = 0; j < nva; j++) slotA[-j] = va[j];
    return nva;
}

// VARARG packing (`function f(...xs)`): the varargs as a table with an `n`
// field, like the interpreter's VARARG case.
Value jitRtVarargPack(const Value *va, int nva) {
    if (nva < 0) nva = 0;
    Table *t = newTable();
    for (int j = 0; j < nva; j++) tabSet(t, num(j + 1), va[j]);
    tabSet(t, newStr("n", 1), num(nva));
    return obj(t);
}

// SETLIST: t[idx + j] = slotB[-j] for j in 0..count-1, like the
// interpreter's case but reading the generated code's descending slots.
void jitRtSetlist(Value t, Value idx, const Value *slotB, int count) {
    if (!isKind(t, O_TAB)) fail("attempt to index a non-table value");
    Table *tt = asObj(t);
    double base = asNum(idx);
    for (int j = 0; j < count; j++) tabSet(tt, num(base + j), slotB[-j]);
}

// CLOSURE: creates a closure over the generated code's frame. slot0 is the
// address of register 0's slot, so register d lives at slot0[-d]; upvalue
// descriptors < 0 refer to the parent closure's upvalues. Open upvalues are
// tracked in a list whose head lives in a frame slot (*open), and are
// closed by jitRtClose before the frame goes away.
Value jitRtClosure(Value proto, Closure *parent, Value *slot0, Upval **open) {
    Proto *sub = asObj(proto);
    Closure *n = gcAlloc(sizeof(Closure), O_CLO);
    n->proto = sub;
    n->jit = NIL;
    n->calls = 0;
    n->region = NIL;
    n->regionPc = -1;
    // calloc: the GC can run mid-loop and marks the filled prefix.
    n->upvals = calloc(sub->numUpvals + 1, sizeof(Upval *));
    if (!n->upvals) fail("out of memory");
    for (int j = 0; j < sub->numUpvals; j++) {
        int16_t d = sub->upvals[j];
        if (d < 0) { n->upvals[j] = parent->upvals[-d - 1]; continue; }
        // Reuse the open upvalue for this slot if there is one, so two
        // closures over the same local share it.
        Value *slot = &slot0[-d];
        Upval *u = *open;
        while (u && u->slot != slot) u = u->next;
        if (!u) {
            u = gcAlloc(sizeof(Upval), O_UPV);
            u->slot = slot;
            u->closed = NIL;
            u->next = *open;
            *open = u;
        }
        n->upvals[j] = u;
    }
    return obj(n);
}

// Closes every open upvalue pointing at slotA or above (slotA == NULL:
// all of them, at frame exit), like the interpreter's CLOSE case and its
// frame teardown.
void jitRtClose(Upval **open, Value *slotA) {
    Upval **link = open;
    while (*link) {
        Upval *u = *link;
        if (slotA && u->slot < slotA) { link = &u->next; continue; }
        u->closed = *u->slot;
        u->slot = &u->closed;
        *link = u->next;
    }
}

// Boxing helpers for inlined foreign calls with pointer or string results,
// exactly callForeign's F_PTR and F_STR cases.
Value jitRtPtrbox(void *p) { return p ? newPtrCdata(p) : NIL; }
Value jitRtStrbox(const char *p) {
    return p ? newStr(p, (uint32_t)strlen(p)) : NIL;
}

int run(Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    Proto *p = cl->proto;
    if (stackTop + REGS > STACK) fail("stack overflow");

    Value *R = &stack[stackTop];
    size_t frame = stackTop;
    stackTop += REGS;

    // Only the registers the compiler says the chunk can touch need clearing;
    // the rest are unreachable.  numRegs == 0 means an image without the
    // field, so fall back to clearing the whole frame.
    int nregs = p->numRegs ? p->numRegs : REGS;
    for (int i = 0; i < nregs; i++) R[i] = NIL;
    R[0] = globals;
    int np = p->numParams;
    for (int i = 0; i < np && i < nargs; i++) R[i + 1] = args[i];

    // Extra arguments stay in the caller's frame, which outlives this one.
    Value *va = args + np;
    int nva = nargs > np ? nargs - np : 0;

    Upval *open = NULL;   // unordered list of open upvalues into this frame
    const uint8_t *code = p->code;
    int pc = 0, top = 0, nout = 0;

    // The traceback frame: an uncaught error reports this pc's position.
    ErrFrame ef = { errTop, cl, 0 };
    errTop = &ef;

    for (;;) {
        if (pc < 0 || pc >= p->numOps) fail("pc out of range");
        ef.pc = pc;
        const uint8_t *i = &code[pc++ * 4];
        uint8_t a = i[1], b = i[2], c = i[3];
        uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);

        switch (i[0]) {
        case MOVE: R[a] = R[b]; break;
        case LOADK: R[a] = bc <= p->numConsts ? p->consts[bc] : NIL; break;
        case GETTAB: R[a] = jitRtGettab(R[b], R[c]); break;
        case SETTAB: jitRtSettab(R[a], R[b], R[c]); break;
        case NEWTAB: R[a] = jitRtNewtab(); break;
        case LEN: R[a] = jitRtLen(R[b]); break;
        case NOT: R[a] = boo(isFalsy(R[b])); break;
        case UNM: {
            double x;
            if (isNum(R[b])) R[a] = num(-asNum(R[b]));
            else if (coerce(R[b], &x)) R[a] = arithResult(R[b], R[b], -x);
            else R[a] = metaBin(MM_UNM, R[b], R[b], "attempt to negate a non-number");
            break;
        }
        case BNOT: R[a] = bitResult(R[b], R[b], ~toInt(R[b], "attempt to complement a non-number")); break;

// Fast path: both operands are plain numbers, so the result is a plain
// number and no metamethod can apply.  Only the slow path needs the
// out-of-line coerce/arithResult helpers (strings, cdata, metamethods).
#define ARITH(expr) { double x, y; \
                      if (isNum(R[b]) && isNum(R[c])) { \
                          x = asNum(R[b]); y = asNum(R[c]); R[a] = num((expr)); \
                      } \
                      else if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = arithResult(R[b], R[c], (expr)); \
                      else R[a] = metaBin(MM_ADD + (i[0] - ADD), R[b], R[c], \
                                          "attempt to perform arithmetic on a non-number"); \
                      break; }
#define BITOP(expr) { int64_t x = toInt(R[b], "attempt to perform bitwise op on a non-number"), \
                              y = toInt(R[c], "attempt to perform bitwise op on a non-number"); \
                      R[a] = bitResult(R[b], R[c], (expr)); break; }

        case ADD: ARITH(x + y)
        case SUB: ARITH(x - y)
        case MUL: ARITH(x * y)
        case DIV: ARITH(x / y)
        case IDIV: ARITH(floor(x / y))
        case MOD: ARITH(x - floor(x / y) * y)
        case POW: ARITH(pow(x, y))
        case BAND: BITOP(x & y)
        case BOR: BITOP(x | y)
        case BXOR: BITOP(x ^ y)
        case SHL: BITOP((int64_t)((uint64_t)x << (y & 63)))
        case SHR: BITOP((int64_t)((uint64_t)x >> (y & 63)))
        case SAR: BITOP(x >> (y & 63))
        case CONCAT: R[a] = jitRtConcat(R[b], R[c]); break;
        case EQ:
            if (R[b] == R[c]) R[a] = TRUE;
            else if ((isKind(R[b], O_CD) || isKind(R[c], O_CD))) {
                // Numeric cdata compares with numbers by value.
                double x, y;
                R[a] = boo(coerce(R[b], &x) && coerce(R[c], &y) && x == y);
            }
            else if (isKind(R[b], O_TAB) && isKind(R[c], O_TAB) && !isNil(getmeta(R[b], MM_EQ)))
                R[a] = boo(!isFalsy(call1(getmeta(R[b], MM_EQ), R[b], R[c])));
            else R[a] = FALSE;
            break;
        case LT:
            if (isKind(R[b], O_STR) && isKind(R[c], O_STR)) {
                // Strings may contain NUL bytes, so compare by length, not strcmp.
                Str *x = asObj(R[b]), *y = asObj(R[c]);
                int d = memcmp(x->data, y->data, x->len < y->len ? x->len : y->len);
                R[a] = boo(d ? d < 0 : x->len < y->len);
            } else if (isNum(R[b]) && isNum(R[c])) {
                R[a] = boo(asNum(R[b]) < asNum(R[c]));
            } else {
                double x, y;
                if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = boo(x < y);
                else R[a] = boo(!isFalsy(metaBin(MM_LT, R[b], R[c],
                                                 "attempt to compare incompatible values")));
            }
            break;
        case JMP: pc += (int16_t)bc; break;
        case JF: if (isFalsy(R[a])) pc += (int16_t)bc; break;
        case CALL: {
            int nargs2 = b ? b - 1 : top - a - 1;
            int want = c ? c - 1 : -1;
            if (a + 1 + nargs2 > REGS) fail("too many arguments");
            int got = call(R[a], &R[a + 1], nargs2, &R[a], want);
            if (a + got > REGS) fail("too many results");
            if (want < 0) top = a + got;
            else for (int j = got; j < want; j++) R[a + j] = NIL;
            break;
        }
        case RET:
            nout = b ? b - 1 : top - a;
            if (nres >= 0 && nout > nres) nout = nres;
            for (int j = 0; j < nout; j++) ret[j] = R[a + j];
            goto done;
        case CLOSURE: {
            Proto *sub = asObj(p->consts[bc]);
            Closure *n = gcAlloc(sizeof(Closure), O_CLO);
            n->proto = sub;
            n->jit = NIL;
            n->calls = 0;
            n->region = NIL;
            n->regionPc = -1;
            // calloc: the GC can run mid-loop and marks the filled prefix.
            n->upvals = calloc(sub->numUpvals + 1, sizeof(Upval *));
            if (!n->upvals) fail("out of memory");
            for (int j = 0; j < sub->numUpvals; j++) {
                int16_t d = sub->upvals[j];
                if (d < 0) { n->upvals[j] = cl->upvals[-d - 1]; continue; }
                // Reuse the open upvalue for this slot if there is one, so two
                // closures over the same local share it.
                Upval *u = open;
                while (u && u->slot != &R[d]) u = u->next;
                if (!u) {
                    u = gcAlloc(sizeof(Upval), O_UPV);
                    u->slot = &R[d];
                    u->closed = NIL;
                    u->next = open;
                    open = u;
                }
                n->upvals[j] = u;
            }
            R[a] = obj(n);
            break;
        }
        case GETUPV: R[a] = *cl->upvals[b - 1]->slot; break;
        case SETUPV: *cl->upvals[a - 1]->slot = R[b]; break;
        case CLOSE: {
            Upval **link = &open;
            while (*link) {
                Upval *u = *link;
                if (u->slot < &R[a]) { link = &u->next; continue; }
                u->closed = *u->slot;
                u->slot = &u->closed;
                *link = u->next;
            }
            break;
        }
        case VARARG: {
            if (b == 1) {   // pack into a table: `function f(...xs)`
                Table *t = newTable();
                for (int j = 0; j < nva; j++) tabSet(t, num(j + 1), va[j]);
                tabSet(t, newStr("n", 1), num(nva));
                R[a] = obj(t);
                break;
            }
            int want = b ? b - 1 : nva;
            if (a + want > REGS) fail("too many varargs");
            for (int j = 0; j < want; j++) R[a + j] = j < nva ? va[j] : NIL;
            if (!b) top = a + nva;
            break;
        }
        case FPREP: {
            // Coerce once and write back, so FLOOP stays on the number path.
            double it = toNum(R[a], "'for' initial value must be a number");
            double fin = toNum(R[a + 1], "'for' limit must be a number");
            double step = toNum(R[a + 2], "'for' step must be a number");
            R[a] = num(it); R[a + 1] = num(fin); R[a + 2] = num(step);
            if (step < 0 ? it < fin : it > fin) pc += (int16_t)bc;
            break;
        }
        case FLOOP: {
            int looping;
            if (isNum(R[a]) && isNum(R[a + 1]) && isNum(R[a + 2])) {
                double fin = asNum(R[a + 1]), step = asNum(R[a + 2]);
                double it = asNum(R[a]) + step;
                R[a] = num(it);
                looping = step < 0 ? it >= fin : it <= fin;
            } else {
                double it = toNum(R[a], "'for' counter must be a number");
                double fin = toNum(R[a + 1], "'for' limit must be a number");
                double step = toNum(R[a + 2], "'for' step must be a number");
                it += step;
                R[a] = num(it);
                looping = step < 0 ? it >= fin : it <= fin;
            }
            if (!looping) break;
            // The back-edge: run a compiled region when there is one, count
            // towards compilation otherwise.
            if (jitEnabled) {
                int thisPc = pc - 1;
                if (isKind(cl->region, O_CD) && cl->regionPc == thisPc) {
                    CData *j = asObj(cl->region);
                    int64_t calls, bails;
                    memcpy(&calls, j->data + 24, 8);
                    memcpy(&bails, j->data + 32, 8);
                    if (bails <= JIT_MAX_BAILS) {
                        void *code2, *consts;
                        memcpy(&code2, j->data, 8);
                        memcpy(&consts, j->data + 16, 8);
                        calls++;
                        memcpy(j->data + 24, &calls, 8);
                        // The region reads and writes the registers in
                        // place; it returns the continuation pc (1-based),
                        // or 0 to resume the loop in the interpreter.
                        int cont = ((JitFn)code2)(R, 0, R, consts, cl, 0);
                        if (cont > 0) { pc = cont - 1; break; }
                        bails++;
                        memcpy(j->data + 32, &bails, 8);
                        // Resume at the FPREP: the back-edge targets the
                        // body's first op, and the FPREP precedes it.
                        pc = thisPc + (int16_t)bc;
                        break;
                    }
                    cl->region = FALSE;   // bails out too often: blacklist
                } else if (isNil(cl->region) && ++cl->calls >= jitThresholdGet()) {
                    jitHotLoop(cl, thisPc);
                }
            }
            pc += (int16_t)bc;
            break;
        }
        case SETLIST: {
            if (!isKind(R[a], O_TAB)) fail("attempt to index a non-table value");
            Table *t = asObj(R[a]);
            double idx = asNum(R[c]);
            for (int j = b; j < top; j++) tabSet(t, num(idx + (j - b)), R[j]);
            break;
        }
        default: fail("bad opcode");
        }
    }

done:
    errTop = ef.prev;
    // Anything still open points into this frame, which is about to go away.
    while (open) {
        open->closed = *open->slot;
        open->slot = &open->closed;
        open = open->next;
    }
    stackTop = frame;
    // An empty stack is a safe point for queued finalizers: no frame is
    // mid-flight, so the callbacks may run arbitrary Lua.
    if (frame == 0) gcDrainFinalizers();
    return nout;
}

int call(Value fn, Value *args, int nargs, Value *ret, int nres) {
    if (isKind(fn, O_CLO)) {
        Closure *c = asObj(fn);
        Value j = c->jit;
        if (isKind(j, O_CD)) return callJit(asObj(j), args, nargs, ret, nres);
        if (jitEnabled && isNil(j) && ++c->calls >= jitThresholdGet()) jitHot(c, 0);
        return run(c, args, nargs, ret, nres);
    }
    if (isKind(fn, O_FFN)) return callForeign(asObj(fn), args, nargs, ret, nres);
    if (isKind(fn, O_NAT)) {
        Value out[NRET];
        int got = ((Native *)asObj(fn))->fn(args, nargs, out);
        if (nres >= 0 && got > nres) got = nres;
        for (int i = 0; i < got; i++) ret[i] = out[i];
        return got;
    }
    if (isKind(fn, O_CD) && jitType && ((CData *)asObj(fn))->ct == jitType)
        return callJit(asObj(fn), args, nargs, ret, nres);
    Value h = getmeta(fn, MM_CALL);
    if (!isNil(h)) {
        Value buf[REGS];
        if (nargs > REGS - 1) fail("too many arguments");
        buf[0] = fn;
        for (int i = 0; i < nargs; i++) buf[i + 1] = args[i];
        return call(h, buf, nargs + 1, ret, nres);
    }
    fail("attempt to call a non-function value");
    return 0;
}
