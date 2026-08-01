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
    Proto *p = cl->proto;
    if (jitCompiling) { p->jit = FALSE; p->region = FALSE; return; }
    // The JIT implementation is compilation infrastructure. Its helper
    // closures can recursively trigger hot compilation, so keep only this
    // bundle interpreted. The compiler and standard library remain eligible.
    const char *name = p->srcName;
    if (name && (!strcmp(name, "<jit>") || !strcmp(name, "<compiler>"))) {
        p->jit = FALSE;
        p->region = FALSE;
        return;
    }
    // jit._hot is resolved fresh: at startup the counters can cross the
    // threshold before the jit bundle has published the global, and a cached
    // failure would turn the jit off for the whole process.
    Value m = tabGet(asObj(globals), str("jit"));
    Value h = isKind(m, O_TAB) ? tabGet(asObj(m), str("_hot")) : NIL;
    if (!isKind(h, O_CLO)) { p->calls = 0; return; }   // not loaded yet: retry later
    p->jit = FALSE;   // blacklist first: a failing compile never retries
    // The Lua-side compiler lowers declared parameters into its generated
    // frame, so ordinary hot calls and whole-function fallbacks may compile
    // parameterized closures too.
    Value args[2] = { obj(cl), boo(fromLoop) }, ret[1];
    int n = fromLoop ? 2 : 1;
    jitCompiling++;
    int got = call(h, args, n, ret, 1);
    jitCompiling--;
    if (got == 1 && isKind(ret[0], O_CD)) p->jit = ret[0];
}

// A numeric for-loop's back-edge crossed the hot threshold: hand the closure
// and the FLOOP's pc (1-based) to jit._hotloop, which compiles the loop
// region to machine code. From then on the FLOOP case runs the region
// directly; a guard failure inside returns to the interpreter at the FPREP
// (the region body has no observable side effects, so re-running it is
// exact).
static void jitHotLoop(Closure *cl, int floopPc) {
    Proto *p = cl->proto;
    if (jitCompiling) { p->jit = FALSE; p->region = FALSE; return; }
    Value m = tabGet(asObj(globals), str("jit"));
    Value h = isKind(m, O_TAB) ? tabGet(asObj(m), str("_hotloop")) : NIL;
    if (!isKind(h, O_CLO)) { p->calls = 0; return; }   // not loaded yet: retry later
    p->region = FALSE;   // blacklist first: a failing compile never retries
    Value args[2] = { obj(cl), num(floopPc + 1) }, ret[1];
    jitCompiling++;
    int got = call(h, args, 2, ret, 1);
    jitCompiling--;
    if (got == 1 && isKind(ret[0], O_CD)) {
        p->region = ret[0];
        p->regionPc = floopPc;
    } else {
        // The region could not be compiled (dynamic calls, closures, ...):
        // fall back to the whole-function compiler, whose restartable
        // invocation covers those ops.
        jitHot(cl, 1);
    }
}

// no_sanitize("function"): the call target is raw machine code on an mmap'd
// page; clang's function sanitizer would look for a CFI cookie in front of it.
#if defined(__clang__)
__attribute__((no_sanitize("function")))
#endif
// Runs the compiled proto's machine code for the calling closure `cl` (NULL
// when the jit cdata itself was called directly).  The generated code reads
// upvalues through r8, so it must be the calling closure, not the fallback:
// the machine code is shared by every closure of the proto.
static int callJit(CData *j, Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    int64_t calls, bails;
    memcpy(&calls, j->data + 24, 8);
    memcpy(&bails, j->data + 32, 8);
    int got = -1;
    Value fb;
    memcpy(&fb, j->data + 8, 8);
    Closure *use = cl ? cl : asObj(fb);
    if (jitEnabled && bails <= JIT_MAX_BAILS) {
        void *code, *consts;
        memcpy(&code, j->data, 8);
        memcpy(&consts, j->data + 16, 8);
        calls++;
        memcpy(j->data + 24, &calls, 8);
        got = ((JitFn)code)(args, nargs, ret, consts, use, nres);
        if (got < 0) {
            bails++;
            memcpy(j->data + 32, &bails, 8);
        }
    }
    if (got >= 0) {
        if (nres >= 0 && got > nres) got = nres;
        return got;
    }
    // The proto shares one cdata across closures; a guard failure re-runs
    // the invocation with the closure that was actually called, so its
    // upvalues are the right ones.  run() interprets directly, so the
    // shared proto->jit cannot re-enter this function.
    return run(use, args, nargs, ret, nres);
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

// The GETTAB/GETFIELD fast paths: a plain table answers directly, and so
// does the common one-level __index chain (instance -> class table).  Fills
// *out and returns true when handled; false sends the caller to index().
static inline bool gettabFast(Value t, Value k, Value *out) {
    if (!isKind(t, O_TAB)) return false;
    Table *tt = asObj(t);
    Value v = tabGet(tt, k);
    if (!isNil(v)) { *out = v; return true; }
    if (!tt->meta) { *out = NIL; return true; }
    Value h = tabGet(tt->meta, mmName[MM_INDEX]);
    if (isKind(h, O_TAB)) {
        Table *t2 = asObj(h);
        v = tabGet(t2, k);
        if (!isNil(v) || !t2->meta) { *out = v; return true; }
    }
    return false;
}

// The SETTAB/SETFIELD fast path: a raw write when the slot already holds a
// value or no metatable could route the store through __newindex.  The
// common paths — an occupied array slot and a hash write on a table without
// a metatable — write inline, so the interpreter's hot table stores never
// call out to tabSet.  Returns true when handled; false sends the caller to
// newindex().
static inline bool settabFast(Value t, Value k, Value v) {
    if (!isKind(t, O_TAB)) return false;
    Table *tt = asObj(t);
    if (isNil(k) || (isNum(k) && asNum(k) != asNum(k))) { tabSet(tt, k, v); return true; }
    uint32_t ai;
    if (arrayKey(k, &ai)) {
        if (ai <= tt->alen && (!tt->meta || !isNil(tt->arr[ai - 1]))) {
            gcSet(&tt->arr[ai - 1], v);
            return true;
        }
        // An array key past the border, or a nil slot behind a metatable:
        // tabSet's append/delete rules and __newindex decide.
        if (!tt->meta || !isNil(tabGet(tt, k))) { tabSet(tt, k, v); return true; }
        return false;
    }
    if (!tt->meta) {
        // Raw hash write: probe inline, growing only when the table is
        // actually full (tabSet then applies its full rules).
        Value nk = normKey(k);
        if (tt->n >= (tt->cap + 1) / 2) { tabSet(tt, k, v); return true; }
        Slot *s = findSlot(tt->slots, tt->cap, nk);
        if (isNil(s->key)) { gcSet(&s->key, nk); tt->n++; }
        gcSet(&s->val, v);
        return true;
    }
    if (!isNil(tabGet(tt, k))) { tabSet(tt, k, v); return true; }
    return false;
}

// The key of a GETFIELD/SETFIELD op: the constant index in c, with the
// LOADK convention that out-of-range indices read as nil.
static inline Value constKey(const Proto *p, uint8_t c) {
    return c <= p->numConsts ? p->consts[c] : NIL;
}

Value jitRtGettab(Value t, Value k) {
    Value v;
    if (gettabFast(t, k, &v)) return v;
    return index(t, k);
}

void jitRtSettab(Value t, Value k, Value v) {
    if (!settabFast(t, k, v)) newindex(t, k, v);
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
Closure *newClosure(Proto *proto) {
    // A closure and its fixed-size upvalue pointer array always have the
    // same lifetime. Keeping them contiguous removes an allocator call from
    // every CLOSURE and improves locality for GETUPV/SETUPV.
    size_t bytes = sizeof(Closure) + (size_t)proto->numUpvals * sizeof(Upval *);
    Closure *cl = gcAlloc(bytes, O_CLO);
    cl->proto = proto;
    cl->upvals = (Upval **)(cl + 1);
    // gcAlloc no longer zeroes; a collection inside the CLOSURE op's
    // upvalue loop would otherwise see uninitialized slots.
    memset(cl->upvals, 0, (size_t)proto->numUpvals * sizeof(Upval *));
    cl->jit = NIL;
    cl->calls = 0;
    cl->region = NIL;
    cl->regionPc = -1;
    return cl;
}

Value jitRtClosure(Value proto, Closure *parent, Value *slot0, Upval **open) {
    Proto *sub = asObj(proto);
    Closure *n = newClosure(sub);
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
    // ip points at the next instruction; jumps advance it by offset*4.
    const uint8_t *ip = code, *codeEnd = code + (size_t)p->numOps * 4;
    int top = 0, nout = 0;

    // The traceback frame: an uncaught error reports this pc's position.
    ErrFrame ef = { errTop, cl, 0 };
    errTop = &ef;

    // The index of the instruction i is currently executing (for ef.pc).
#define CURPC ((int)((i - code) / 4))

    for (;;) {
        const uint8_t *i = ip;
        ip += 4;
        uint8_t a = i[1], b = i[2], c = i[3];
        // fail never returns, so the switch below needs no bounds check.
        if (i[0] > FLOOP) fail("bad opcode");

        switch (i[0]) {
        case MOVE: R[a] = R[b]; break;
        case LOADK: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            R[a] = bc <= p->numConsts ? p->consts[bc] : NIL;
            break;
        }
        case GETTAB: {
            ef.pc = CURPC;
            Value t = R[b], k = R[c];
            if (!gettabFast(t, k, &R[a])) R[a] = index(t, k);
            break;
        }
        case GETFIELD: {
            ef.pc = CURPC;
            Value t = R[b], k = constKey(p, c);
            if (!gettabFast(t, k, &R[a])) R[a] = index(t, k);
            break;
        }
        case SETTAB: {
            ef.pc = CURPC;
            Value t = R[a], k = R[b], v = R[c];
            if (!settabFast(t, k, v)) newindex(t, k, v);
            break;
        }
        case SETFIELD: {
            ef.pc = CURPC;
            Value t = R[a], v = R[b], k = constKey(p, c);
            if (!settabFast(t, k, v)) newindex(t, k, v);
            break;
        }
        case NEWTAB: ef.pc = CURPC; R[a] = obj(newTable()); break;
        case LEN: ef.pc = CURPC; R[a] = jitRtLen(R[b]); break;
        case NOT: R[a] = boo(isFalsy(R[b])); break;
        case UNM: {
            double x;
            if (isNum(R[b])) R[a] = num(-asNum(R[b]));
            else {
                ef.pc = CURPC;
                if (coerce(R[b], &x)) R[a] = arithResult(R[b], R[b], -x);
                else R[a] = metaBin(MM_UNM, R[b], R[b], "attempt to negate a non-number");
            }
            break;
        }
        case BNOT:
            ef.pc = CURPC;
            R[a] = bitResult(R[b], R[b], ~toInt(R[b], "attempt to complement a non-number"));
            break;

// Fast path: both operands are plain numbers, so the result is a plain
// number and no metamethod can apply.  Only the slow path needs the
// out-of-line coerce/arithResult helpers (strings, cdata, metamethods)
// and the traceback pc.
#define ARITH(expr) { double x, y; \
                      if (isNum(R[b]) && isNum(R[c])) { \
                          x = asNum(R[b]); y = asNum(R[c]); R[a] = num((expr)); \
                      } \
                      else { \
                          ef.pc = CURPC; \
                          if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = arithResult(R[b], R[c], (expr)); \
                          else R[a] = metaBin(MM_ADD + (i[0] - ADD), R[b], R[c], \
                                              "attempt to perform arithmetic on a non-number"); \
                      } \
                      break; }
#define BITOP(expr) { ef.pc = CURPC; \
                      int64_t x = toInt(R[b], "attempt to perform bitwise op on a non-number"), \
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
        case CONCAT: ef.pc = CURPC; R[a] = jitRtConcat(R[b], R[c]); break;
        case EQ:
            if (R[b] == R[c]) R[a] = TRUE;
            else if ((isKind(R[b], O_CD) || isKind(R[c], O_CD))) {
                // Numeric cdata compares with numbers by value.
                double x, y;
                R[a] = boo(coerce(R[b], &x) && coerce(R[c], &y) && x == y);
            }
            else if (isKind(R[b], O_TAB) && isKind(R[c], O_TAB) && !isNil(getmeta(R[b], MM_EQ))) {
                ef.pc = CURPC;
                R[a] = boo(!isFalsy(call1(getmeta(R[b], MM_EQ), R[b], R[c])));
            }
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
                ef.pc = CURPC;
                double x, y;
                if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = boo(x < y);
                else R[a] = boo(!isFalsy(metaBin(MM_LT, R[b], R[c],
                                                 "attempt to compare incompatible values")));
            }
            break;
        case JMP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            ip += (int16_t)bc * 4;
            if (ip < code || ip >= codeEnd) fail("pc out of range");
            break;
        }
        case JF: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            if (isFalsy(R[a])) {
                ip += (int16_t)bc * 4;
                if (ip < code || ip >= codeEnd) fail("pc out of range");
            }
            break;
        }
        case CALL: {
            ef.pc = CURPC;
            int nargs2 = b ? b - 1 : top - a - 1;
            int want = c ? c - 1 : -1;
            if (a + 1 + nargs2 > REGS) fail("too many arguments");
            int got = call(R[a], &R[a + 1], nargs2, &R[a], want);
            if (a + got > REGS) fail("too many results");
            if (want < 0) top = a + got;
            else for (int j = got; j < want; j++) R[a + j] = NIL;
            break;
        }
        case RET: {
            nout = b ? b - 1 : top - a;
            if (nres >= 0 && nout > nres) nout = nres;
            for (int j = 0; j < nout; j++) ret[j] = R[a + j];
            goto done;
        }
        case CLOSURE: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            ef.pc = CURPC;
            Proto *sub = asObj(p->consts[bc]);
            Closure *n = newClosure(sub);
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
            ef.pc = CURPC;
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
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            // Coerce once and write back, so FLOOP stays on the number path.
            ef.pc = CURPC;
            double it = toNum(R[a], "'for' initial value must be a number");
            double fin = toNum(R[a + 1], "'for' limit must be a number");
            double step = toNum(R[a + 2], "'for' step must be a number");
            R[a] = num(it); R[a + 1] = num(fin); R[a + 2] = num(step);
            if (step < 0 ? it < fin : it > fin) {
                ip += (int16_t)bc * 4;
                if (ip < code || ip >= codeEnd) fail("pc out of range");
            }
            break;
        }
        case FLOOP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            int looping;
            if (isNum(R[a]) && isNum(R[a + 1]) && isNum(R[a + 2])) {
                double fin = asNum(R[a + 1]), step = asNum(R[a + 2]);
                double it = asNum(R[a]) + step;
                R[a] = num(it);
                looping = step < 0 ? it >= fin : it <= fin;
            } else {
                ef.pc = CURPC;
                double it = toNum(R[a], "'for' counter must be a number");
                double fin = toNum(R[a + 1], "'for' limit must be a number");
                double step = toNum(R[a + 2], "'for' step must be a number");
                it += step;
                R[a] = num(it);
                looping = step < 0 ? it >= fin : it <= fin;
            }
            if (!looping) break;
            // The back-edge: run a compiled region when there is one, count
            // towards compilation otherwise.  The region and its counter are
            // shared by every closure of the proto.
            if (jitEnabled) {
                ef.pc = CURPC;
                int thisPc = CURPC;
                Proto *pp = cl->proto;
                if (isKind(pp->region, O_CD) && pp->regionPc == thisPc) {
                    CData *j = asObj(pp->region);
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
                        // place; it returns the continuation pc (1-based)
                        // after the loop, or the op to resume at after a
                        // guard failure.
                        int cont = ((JitFn)code2)(R, 0, R, consts, cl, 0);
                        if (cont > 0) { ip = code + (size_t)(cont - 1) * 4; break; }
                        bails++;
                        memcpy(j->data + 32, &bails, 8);
                        // Fallback: resume at the FPREP (the back-edge
                        // targets the body's first op; the FPREP precedes it).
                        ip = i + (int64_t)(int16_t)bc * 4;
                        break;
                    }
                    pp->region = FALSE;   // bails out too often: blacklist
                } else if (isNil(pp->region) && ++pp->calls >= jitThresholdGet()) {
                    jitHotLoop(cl, thisPc);
                }
            }
            ip += (int16_t)bc * 4;
            if (ip < code || ip >= codeEnd) fail("pc out of range");
            break;
        }
        case SETLIST: {
            ef.pc = CURPC;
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
        Proto *pp = c->proto;
        Value j = pp->jit;
        if (isKind(j, O_CD)) return callJit(asObj(j), c, args, nargs, ret, nres);
        if (jitEnabled && isNil(j) && ++pp->calls >= jitThresholdGet()) jitHot(c, 0);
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
        return callJit(asObj(fn), NULL, args, nargs, ret, nres);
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
