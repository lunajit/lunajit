#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "call.h"
#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "interp.h"
#include "jitruntime.h"
#include "meta.h"
#include "prof.h"
#include "scratch.h"
#include "strings.h"
#include "tables.h"

#define JIT_HOT 56

static int jitThreshold = -1;   // <0: unresolved
static int jitEnabled = 1;      // jit.on()/jit.off(); LJ_NOJIT starts it off

int jitCompiling;

static int jitThresholdGet(void) {
    if (jitThreshold < 0) {
        const char *hot = getenv("LJ_JIT_HOT");
        if (getenv("LJ_NOJIT")) jitEnabled = 0;
        jitThreshold = hot ? atoi(hot) : JIT_HOT;
    }
    return jitThreshold;
}

void jitSetEnabled(int on) { jitEnabled = on != 0; }

// Counts one call or loop back-edge of a closure that has no compiled code yet
// and reports whether its proto has now crossed the hot threshold.
int jitTick(Closure *cl) {
    if (!jitEnabled) return 0;
    return ++cl->proto->calls >= jitThresholdGet();
}

// no_sanitize("function"): the call target is raw machine code on an mmap'd
// page, which has no CFI cookie for clang's function sanitizer to find.
#if defined(__clang__)
__attribute__((no_sanitize("function")))
#endif
int callJit(CData *jitData, Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    Jit *jit = (Jit *)jitData->data;
    int got = jitRunCode(jit, cl, args, nargs, ret, nres);
    if (got >= 0) {
        if (nres >= 0 && got > nres) got = nres;
        if (profEnabled) profJitCall();
        return got;
    }
    // The code ran and bailed: jitRunCode leaves `bails` alone when it skipped
    // the call, so count the bail and fall back to the interpreter.
    if (jitEnabled && jit->bails <= JIT_MAX_BAILS) jit->bails++;
    Closure *use = cl ? cl : asObj(jit->fallback);
    return run(use, args, nargs, ret, nres);
}

int jitRunCode(Jit *jit, Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    if (!jitEnabled || jit->bails > JIT_MAX_BAILS) return -1;
    jit->calls++;
    // The machine code is shared by every closure of the proto, so it reads
    // upvalues through the closure that was actually called.
    Closure *use = cl ? cl : asObj(jit->fallback);
    return ((JitFn)jit->code)(args, nargs, ret, jit->consts, use, nres);
}

void jitHot(Closure *cl, int fromLoop) {
    Proto *proto = cl->proto;
    // A trigger during another compile is a helper the compiler called: reset
    // rather than blacklist, because the blacklist is permanent.
    if (jitCompiling) { proto->calls = 0; return; }
    const char *name = proto->srcName;
    if (name && (!strcmp(name, "<jit>") || !strcmp(name, "<compiler>"))) {
        proto->jit = FALSE;
        proto->region = FALSE;
        proto->region2 = FALSE;
        return;
    }
    // Resolved fresh every time: the counters can cross the threshold before
    // the jit bundle has published the global, and a cached failure would turn
    // the JIT off for the whole process.
    Value jitLib = tabGet(asObj(globals), str("jit"));
    Value hot = isKind(jitLib, O_TAB) ? tabGet(asObj(jitLib), str("_hot")) : NIL;
    if (!isKind(hot, O_CLO)) {
        loadJitBundle();
        jitLib = tabGet(asObj(globals), str("jit"));
        hot = isKind(jitLib, O_TAB) ? tabGet(asObj(jitLib), str("_hot")) : NIL;
        if (!isKind(hot, O_CLO)) { proto->calls = 0; return; }
    }
    proto->jit = FALSE;   // blacklist first: a failing compile never retries
    Value args[2] = { obj(cl), boo(fromLoop) }, ret[1];
    int nargs = fromLoop ? 2 : 1;
    jitCompiling++;
    int got = call(hot, args, nargs, ret, 1);
    jitCompiling--;
    if (got == 1 && isKind(ret[0], O_CD)) {
        proto->jit = ret[0];
        if (profEnabled) profCompiledFn();
    }
}

void jitHotLoop(Closure *cl, int floopPc) {
    Proto *proto = cl->proto;
    // Pick the slot before the blacklist checks, so a failure only blacklists
    // the slot this loop would have used.  Two regions per proto: the two most
    // common hot loops each get one, and a third stays interpreted.
    Value *slot;
    int32_t *slotPc;
    if (isNil(proto->region)) { slot = &proto->region; slotPc = &proto->regionPc; }
    else if (isNil(proto->region2)) { slot = &proto->region2; slotPc = &proto->regionPc2; }
    else { proto->calls = 0; return; }
    if (jitCompiling) { proto->calls = 0; return; }
    const char *name = proto->srcName;
    if (name && (!strcmp(name, "<jit>") || !strcmp(name, "<compiler>"))) {
        *slot = FALSE;
        return;
    }
    Value jitLib = tabGet(asObj(globals), str("jit"));
    Value hot = isKind(jitLib, O_TAB) ? tabGet(asObj(jitLib), str("_hotloop")) : NIL;
    if (!isKind(hot, O_CLO)) {
        loadJitBundle();
        jitLib = tabGet(asObj(globals), str("jit"));
        hot = isKind(jitLib, O_TAB) ? tabGet(asObj(jitLib), str("_hotloop")) : NIL;
        if (!isKind(hot, O_CLO)) { proto->calls = 0; return; }
    }
    *slot = FALSE;   // blacklist first: a failing compile never retries
    Value args[2] = { obj(cl), num(floopPc + 1) }, ret[1];
    jitCompiling++;
    int got = call(hot, args, 2, ret, 1);
    jitCompiling--;
    if (got == 1 && isKind(ret[0], O_CD)) {
        *slot = ret[0];
        *slotPc = floopPc;
        if (profEnabled) profCompiledRegion();
        // The region owns the loop now, so zero the counter: the burst that
        // triggered it must not also trigger a whole-function compile.
        proto->calls = 0;
    } else {
        // No region (dynamic calls, closures, ...): the whole-function compiler
        // covers those ops.
        jitHot(cl, 1);
    }
}

#define PROF_RT(kind) do { if (profEnabled) profRt(kind); } while (0)

bool jitOn(void) { return jitEnabled != 0; }

bool getByteCdata(Value t, Value k, Value *out) {
    if (!isKind(t, O_CD) || !isNum(k)) return false;
    CData *cdata = asObj(t);
    if (cdata->ct->ct != CT_PTR || !cdata->ct->base || cdata->ct->base->ct != CT_U8) return false;
    double d = asNum(k);
    int64_t i = (int64_t)d;
    if (i < 0 || (double)i != d) return false;
    void *p;
    memcpy(&p, cdata->data, 8);
    *out = num((double)((uint8_t *)p)[i]);
    return true;
}

Value jitRtGettab(Value t, Value k) {
    PROF_RT(RT_GETTAB);
    Value v;
    if (getTabFast(t, k, &v)) return v;
    return index(t, k);
}

void jitRtSettab(Value t, Value k, Value v) {
    PROF_RT(RT_SETTAB);
    if (!setTabFast(t, k, v)) newindex(t, k, v);
}

Value jitRtNewtab(int arraySize, int hashSize) {
    PROF_RT(RT_NEWTAB);
    return obj(newTablePrealloc((uint32_t)arraySize, (uint32_t)hashSize));
}

Value jitRtConcat(Value x, Value y) {
    PROF_RT(RT_CONCAT);
    char xbuf[32], ybuf[32];
    uint32_t xlen, ylen;
    if ((!isNum(x) && !isKind(x, O_STR) && !isKind(x, O_CD)) ||
        (!isNum(y) && !isKind(y, O_STR) && !isKind(y, O_CD)))
        return metaBin(MM_CONCAT, x, y, "attempt to concatenate a non-string value");
    const char *xs = toStr(x, xbuf, &xlen), *ys = toStr(y, ybuf, &ylen);
    // The common short concatenation builds in a stack buffer.
    char small[64];
    char *buf = xlen + ylen + 1 <= sizeof small ? small : malloc(xlen + ylen + 1);
    if (!buf) fail("out of memory");
    memcpy(buf, xs, xlen);
    memcpy(buf + xlen, ys, ylen);
    Value v = newStr(buf, xlen + ylen);
    if (buf != small) free(buf);
    return v;
}

Value jitRtGlobals(void) { PROF_RT(RT_GLOBALS); return globals; }

// The same libm pow the interpreter's ARITH macro calls, so results are
// bit-identical.  Bare f64, not a Value helper: generated code calls it with its
// operands already in xmm registers.
double jitRtPow(double x, double y) { PROF_RT(RT_POW); return pow(x, y); }

Value jitRtLen(Value x) {
    PROF_RT(RT_LEN);
    Value handler = getmeta(x, MM_LEN);
    if (!isNil(handler)) return call1(handler, x, x);
    if (isKind(x, O_STR)) return num(((Str *)asObj(x))->len);
    if (isKind(x, O_TAB)) return num(tabLen(asObj(x)));
    fail("attempt to get length of a non-string/table value");
    return NIL;   // unreachable: fail longjmps
}

// Marshalling buffers for jitRtCall (see scratch.h).  They cannot be locals: a
// REGS-sized pair is 4 KB per level of compiled recursion, which turns deep
// recursion into a SIGSEGV instead of a "stack overflow" error.  They cannot be
// one static buffer either, because a call out of generated code re-enters run()
// and can reach this helper again while the outer invocation still uses its
// buffer.  So they are a stack of slabs keyed by nesting depth, the first
// SCRATCH_INLINE levels static and the rest on the heap.
#define SMALL_ARGS 8
#define SMALL_OUT  4

#define SCRATCH_INLINE 64
static Scratch scratchInline[SCRATCH_INLINE];
static Scratch **scratchSpill;
static size_t scratchSpillCap;
static size_t scratchDepth;      // live invocations, across all levels

// Out of line: the inline levels are the common case, and this frame would
// otherwise be added to every call.  A longjmp can skip a release, so a spilled
// level is reclaimed by the next use at that depth.
__attribute__((noinline))
static Scratch *scratchSpillGet(size_t level) {
    if (level >= scratchSpillCap) {
        size_t cap = level + 16;
        Scratch **grown = realloc(scratchSpill, cap * sizeof *grown);
        if (!grown) fail("out of memory");
        for (size_t i = scratchSpillCap; i < cap; i++) grown[i] = NULL;
        scratchSpill = grown;
        scratchSpillCap = cap;
    }
    if (!scratchSpill[level]) {
        scratchSpill[level] = malloc(sizeof(Scratch));
        if (!scratchSpill[level]) fail("out of memory");
    }
    return scratchSpill[level];
}

Scratch *scratchEnter(void) {
    size_t level = scratchDepth++;
    if (level < SCRATCH_INLINE) return &scratchInline[level];
    return scratchSpillGet(level);
}

void scratchLeave(Scratch *scratch) {
    scratchDepth--;
    (void)scratch;
}

// The slow path: argument lists or result counts too wide for the frame-local
// buffers of jitRtCall.  Out of line, so its own frame is not added to every
// call, and the shared pool bounds the C stack by nesting rather than by frame
// size.  `want` goes through unchanged: the pool buffer is REGS-sized, so
// asking a compiled callee for however many results it has is as safe here as it
// is on the interpreter path.
__attribute__((noinline))
static int jitRtCallBig(Value fn, const Value *argA, int nargs, Value *slotA,
                        int want, int maxout) {
    Scratch *scratch = scratchEnter();
    Value *restrict args = scratch->args, *restrict out = scratch->out;
    for (int j = 0; j < nargs; j++) args[j] = argA[-j];
    int got;
    if (isKind(fn, O_CLO)) {
        Value jitValue = ((Closure *)asObj(fn))->proto->jit;
        if (isKind(jitValue, O_CD)) {
            Jit *jit = (Jit *)((CData *)asObj(jitValue))->data;
            if (jitEnabled && jit->bails <= JIT_MAX_BAILS) {
                jit->calls++;
                got = ((JitFn)jit->code)(args, nargs, out, jit->consts, asObj(fn), want);
                if (got >= 0) {
                    if (profEnabled) profJitCall();
                    int count = want >= 0 ? want : got;
                    if (count > maxout) fail("too many results");
                    for (int j = 0; j < count; j++) slotA[-j] = j < got ? out[j] : NIL;
                    scratchLeave(scratch);
                    return count;
                }
                jit->bails++;
            }
        }
    }
    got = callDispatch(fn, args, nargs, out, want);
    int count = want >= 0 ? want : got;
    if (count > maxout) fail("too many results");
    for (int j = 0; j < count; j++) slotA[-j] = j < got ? out[j] : NIL;
    scratchLeave(scratch);
    return count;
}

int jitRtCall(Value fn, const Value *argA, int nargs, Value *slotA, int want, int maxout) {
    PROF_RT(RT_CALL);
    if (nargs < 0) nargs = 0;
    if (nargs > REGS) fail("too many arguments");
    // Every recursive numeric function lands here: a handful of arguments and a
    // fixed small result count, marshalled in this frame.  The arrays are small
    // on purpose — a REGS-sized pair would be 4 KB of C stack per compiled call.
    // want < 0 means "keep every result", which is what a call written as an
    // operand compiles to, and maxout bounds the results the frame has slots for.
    if (nargs <= SMALL_ARGS && want > 0 && want <= SMALL_OUT) {
        Value args[SMALL_ARGS];
        for (int j = 0; j < nargs; j++) args[j] = argA[-j];
        if (want > maxout) fail("too many results");
        // A callee writes result j to out[j], ascending, but the generated
        // frame stores register r at a lower address the higher r is: slotA[-j]
        // is register a+j, which no ascending pointer walks.  With one result
        // there is nothing to reverse, so that case passes the caller's slot
        // through; anything more lands in a local buffer and is copied below.
        Value results[SMALL_OUT];
        Value *out = want == 1 ? slotA : results;
        int got;
        if (isKind(fn, O_CLO)) {
            Value jitValue = ((Closure *)asObj(fn))->proto->jit;
            if (isKind(jitValue, O_CD)) {
                Jit *jit = (Jit *)((CData *)asObj(jitValue))->data;
                if (jitEnabled && jit->bails <= JIT_MAX_BAILS) {
                    jit->calls++;
                    got = ((JitFn)jit->code)(args, nargs, out, jit->consts, asObj(fn), want);
                    if (got >= 0) {
                        if (got > want) got = want;
                        if (profEnabled) profJitCall();
                    } else {
                        jit->bails++;
                        got = run(asObj(fn), args, nargs, out, want);
                    }
                    // want == 1 needs no copy (out is slotA), but a callee that
                    // returned nothing must still be padded with nil.
                    if (want == 1) {
                        if (got < 1) slotA[0] = NIL;
                        return want;
                    }
                    for (int j = 0; j < want; j++) slotA[-j] = j < got ? results[j] : NIL;
                    return want;
                }
            }
        }
        got = callDispatch(fn, args, nargs, out, want);
        if (want == 1) {
            if (got < 1) slotA[0] = NIL;
            return want;
        }
        for (int j = 0; j < want; j++) slotA[-j] = j < got ? results[j] : NIL;
        return want;
    }
    return jitRtCallBig(fn, argA, nargs, slotA, want, maxout);
}

int jitRtVararg(Value *slotA, const Value *va, int nva) {
    PROF_RT(RT_VARARG);
    if (nva < 0) nva = 0;
    for (int j = 0; j < nva; j++) slotA[-j] = va[j];
    return nva;
}

Value jitRtVarargPack(const Value *va, int nva) {
    PROF_RT(RT_VPACK);
    if (nva < 0) nva = 0;
    Table *table = newTable();
    for (int j = 0; j < nva; j++) tabSet(table, num(j + 1), va[j]);
    tabSet(table, newStr("n", 1), num(nva));
    return obj(table);
}

Value jitRtNewrec(Value fn, const Value *vals, int n, const Value *names) {
    PROF_RT(RT_NEWREC);
    // The values sit above the record slot and descend.
    return newRecord(fn, vals, -1, n, names);
}

Value jitRtSetlistK(Value t, const Value *src, int count) {
    PROF_RT(RT_SETLIST);
    tabSetListPrefix(asObj(t), src, count, -1);
    return NIL;
}

void jitRtSetlist(Value t, Value idx, const Value *slotB, int count) {
    PROF_RT(RT_SETLIST);
    if (!isKind(t, O_TAB)) fail("attempt to index a non-table value");
    Table *table = asObj(t);
    double base = asNum(idx);
    for (int j = 0; j < count; j++) tabSet(table, num(base + j), slotB[-j]);
}

Closure *newClosure(Proto *proto) {
    // A closure and its fixed-size upvalue pointer array have the same lifetime,
    // so keep them contiguous.
    size_t bytes = sizeof(Closure) + (size_t)proto->numUpvals * sizeof(Upval *);
    Closure *cl = gcAllocZeroed(bytes, O_CLO);
    // The proto goes in first: gcAllocZeroed can collect, and a collection in
    // between would mark a closure whose proto field is still nil, while the
    // proto is reachable only through the caller's local.
    cl->proto = proto;
    cl->upvals = (Upval **)(cl + 1);
    cl->jit = NIL;
    cl->calls = 0;
    cl->region = NIL;
    cl->regionPc = -1;
    return cl;
}

Value jitRtClosure(Value proto, Closure *parent, Value *slot0, Upval **open) {
    Proto *sub = asObj(proto);
    // Rooted across the allocation: generated code passes the proto in a
    // register, which the collector is not obliged to find.
    gcPushRoot(sub);
    Closure *cl = newClosure(sub);
    gcPopRoot();
    for (int j = 0; j < sub->numUpvals; j++) {
        int16_t d = sub->upvals[j];
        if (d < 0) { cl->upvals[j] = parent->upvals[-d - 1]; continue; }
        // Reuse the open upvalue for this slot, so closures over the same local
        // share it.
        Value *slot = &slot0[-d];
        Upval *upval = *open;
        while (upval && upval->slot != slot) upval = upval->next;
        if (!upval) {
            upval = gcAllocZeroed(sizeof(Upval), O_UPV);
            upval->slot = slot;
            upval->closed = NIL;
            upval->next = *open;
            *open = upval;
        }
        cl->upvals[j] = upval;
    }
    return obj(cl);
}

void jitRtClose(Upval **open, Value *slotA) {
    PROF_RT(RT_CLOSE);
    Upval **link = open;
    while (*link) {
        Upval *upval = *link;
        if (slotA && upval->slot < slotA) { link = &upval->next; continue; }
        upval->closed = *upval->slot;
        upval->slot = &upval->closed;
        *link = upval->next;
    }
}

// The F_PTR and F_STR cases of callForeign, for inlined foreign calls.
Value jitRtPtrbox(void *p) { PROF_RT(RT_PTRBOX); return p ? newPtrCdata(p) : NIL; }
Value jitRtStrbox(const char *p) {
    PROF_RT(RT_STRBOX);
    return p ? newStr(p, (uint32_t)strlen(p)) : NIL;
}
