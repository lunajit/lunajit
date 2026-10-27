// lj — the JIT's hot counters and publish path.
//
// A proto collects calls (and loop back-edges) here; once it crosses the
// threshold the embedded jit bundle compiles it and the result is stored on the
// proto.  The machine-code entry points live in jitcall.c.

#include <stdlib.h>
#include <string.h>

#include "interp.h"
#include "jitruntime.h"
#include "platform.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

#if !LJ_HAS_JIT
#error "vm/jithot.c is only for JIT-enabled builds"
#endif

#define JIT_HOT 56

static int jitThreshold = -1;   // <0: unresolved
int jitEnabled = 1;             // jit.on()/jit.off(); LJ_NOJIT starts it off

int jitCompiling;

// LJ_NOREGFEEDBACK=1 stops the hot triggers from handing the compiler the live
// register frame: the bisection knob for the live-register plumbing.  Resolved
// once, like the hot threshold, because the triggers run per back-edge.
static int jitRegFeedback = -1;   // <0: unresolved
static int regFeedback(void) {
    if (jitRegFeedback < 0) jitRegFeedback = getenv("LJ_NOREGFEEDBACK") == NULL;
    return jitRegFeedback;
}

// The live frame as a Lua argument.  A 48-bit pointer is exact in a double, so
// the trigger can pass the address as a plain number with no allocation and
// the reflector can cast it back with ffi.cast(ffi.ptr, addr).  The array is
// only valid for the duration of the trigger call.
static int pushLiveFrame(Value *args, int nargs, Value *regs, int nregs) {
    if (!regFeedback() || !regs) return nargs;
    args[nargs] = num((double)(uintptr_t)regs);
    args[nargs + 1] = num((double)nregs);
    return nargs + 2;
}

static int jitThresholdGet(void) {
    if (jitThreshold < 0) {
        const char *hot = getenv("LJ_JIT_HOT");
        if (getenv("LJ_NOJIT")) jitEnabled = 0;
        jitThreshold = hot ? atoi(hot) : JIT_HOT;
    }
    return jitThreshold;
}

void jitSetEnabled(int on) { jitEnabled = on != 0; }

bool jitOn(void) { return jitEnabled != 0; }

// Counts one call or loop back-edge of a closure that has no compiled code yet
// and reports whether its proto has now crossed the hot threshold.
int jitTick(Closure *cl) {
    if (!jitEnabled) return 0;
    return ++cl->proto->calls >= jitThresholdGet();
}

void jitHot(Closure *cl, int fromLoop, Value *regs, int nregs) {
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
    Value args[4] = { obj(cl), boo(fromLoop) }, ret[1];
    int nargs = fromLoop ? 2 : 1;
    nargs = pushLiveFrame(args, nargs, regs, nregs);
    jitCompiling++;
    int got = call(hot, args, nargs, ret, 1);
    jitCompiling--;
    if (got == 1 && isKind(ret[0], O_CD)) {
        proto->jit = ret[0];
        if (profEnabled) profCompiledFn();
    }
}

void jitHotLoop(Closure *cl, int floopPc, Value *regs, int nregs) {
    Proto *proto = cl->proto;
    if (jitCompiling) { proto->calls = 0; return; }
    const char *name = proto->srcName;
    if (name && (!strcmp(name, "<jit>") || !strcmp(name, "<compiler>"))) {
        proto->calls = 0;
        return;
    }
    // Pick the slot before the blacklist checks, so a failure only blacklists
    // the slot this loop would have used.  Two regions per proto: the two most
    // common hot loops each get one, and a third stays interpreted.
    Value *slot;
    int32_t *slotPc;
    if (isNil(proto->region)) { slot = &proto->region; slotPc = &proto->regionPc; }
    else if (isNil(proto->region2)) { slot = &proto->region2; slotPc = &proto->regionPc2; }
    else { proto->calls = 0; return; }
    Value jitLib = tabGet(asObj(globals), str("jit"));
    Value hot = isKind(jitLib, O_TAB) ? tabGet(asObj(jitLib), str("_hotloop")) : NIL;
    if (!isKind(hot, O_CLO)) {
        loadJitBundle();
        jitLib = tabGet(asObj(globals), str("jit"));
        hot = isKind(jitLib, O_TAB) ? tabGet(asObj(jitLib), str("_hotloop")) : NIL;
        if (!isKind(hot, O_CLO)) { proto->calls = 0; return; }
    }
    *slot = FALSE;   // blacklist first: a failing compile never retries
    Value args[4] = { obj(cl), num(floopPc + 1) }, ret[1];
    int nargs = pushLiveFrame(args, 2, regs, nregs);
    jitCompiling++;
    int got = call(hot, args, nargs, ret, 1);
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
        jitHot(cl, 1, regs, nregs);
    }
}
