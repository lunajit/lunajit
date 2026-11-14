#include "call.h"

#include "error.h"
#include "ffi.h"
#include "interp.h"
#include "meta.h"
#include "scratch.h"
#include "value.h"

// See call.h.  Initialised to a full frame so an unusual native invocation
// cannot read an uninitialised value; every dispatch site overwrites it.
int nativeRetCap = NRET;

// See call.h.  A longjmp skips the matching decrements, so every protected
// boundary (nativePcall) checkpoints and restores it.
int callDepth;

// ASan grows every C frame (redzones, spills) by several times, while the
// release limit below is sized for the uninstrumented stack.  A compile-time
// cap keeps the depth guard reachable under ASan: interpreted metamethod
// chains and pcall nesting must still fail with a catchable "stack overflow"
// rather than the sanitizer's own stack-overflow report.  The release build is
// unchanged.
#if defined(__SANITIZE_ADDRESS__)
#define LJ_ASAN_BUILD 1
#elif defined(__has_feature)
#  if __has_feature(address_sanitizer)
#    define LJ_ASAN_BUILD 1
#  endif
#endif
#ifndef LJ_ASAN_BUILD
#define LJ_ASAN_BUILD 0
#endif

#if LJ_ASAN_BUILD
#define LJ_MAX_CCALL_SANITIZED 512
#endif

static int ccallLimit(void) {
    // The compiler runs Lua helpers through call(); give a compile triggered
    // late in a deep program headroom so it does not turn into a spurious
    // stack error, while still bounding a compile that recurses through
    // user-replaceable globals.
#if LJ_ASAN_BUILD
    return LJ_MAX_CCALL_SANITIZED + (compiling ? 128 : 0);
#else
    return LJ_MAX_CCALL + (compiling ? 2048 : 0);
#endif
}

static void chargeCall(void) {
    if (callDepth >= ccallLimit()) fail("stack overflow");
    callDepth++;
}

// Charges one interpreted entry.
static int runCharged(Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    chargeCall();
    int got = run(cl, args, nargs, ret, nres);
    callDepth--;
    return got;
}


int callDispatch(Value fn, Value *args, int nargs, Value *out, int want) {
    // call() already dispatches a compiled closure to its machine code, with
    // the same fallback; keeping a second copy here only duplicated the test.
    return call(fn, args, nargs, out, want);
}

// The physical-capacity-aware worker.  `cap` is how many Values `ret` can
// hold.  A caller that passes nres >= 0 always has at least nres slots, which
// call() relies on; the interpreter's generic call path states the exact
// frame remainder instead.
static int callCore(Value fn, Value *args, int nargs, Value *ret, int nres, int cap) {
    if (isKind(fn, O_CLO)) {
        Closure *cl = asObj(fn);
        return runCharged(cl, args, nargs, ret, nres);
    }
    if (isKind(fn, O_FFN)) {
        chargeCall();
        int got = ffiCall(asObj(fn), args, nargs, nres == 0 ? NULL : ret);
        callDepth--;
        return nres == 0 ? 0 : got;
    }
    if (isKind(fn, O_NAT)) {
        Native *native = asObj(fn);
        // Native bodies do not push an interpreter frame.  Their Lua re-entry
        // (pcall, sort/gsub callbacks, load's compiler call) goes through
        // call() and charges the depth there; charging the wrapper as well
        // added a per-call cost to hot pure natives such as ffi.copy/fill.
        // pcall charges explicitly because pcall(pcall, ...) can recurse
        // without any Lua frame in between.
        // A native must never write past the caller's result area.  Fixed
        // result natives are contractually limited to the two values the
        // call paths reserve; a four-value stack buffer covers them without
        // the shared scratch pool (the hot ffi.copy/fill path from compiled
        // code asks for one result).  Variable-result natives use the full
        // frame or the pool and read nativeRetCap.
        if (!(native->flags & NAT_RESULT_CAP)) {
            // Fixed-result natives are contractually limited to the two
            // values the call paths reserve, but use a full result area so an
            // unexpected extra value cannot overwrite the C frame.  The
            // buffer is reused: a native writes its results only as it
            // returns, so nested fixed-native calls cannot overlap.
            static Value out[NRET];
            int got = native->fn(args, nargs, out);
            if (got < 0) got = 0;
            if (got > NRET) fail("too many results");
            if (nres >= 0) {
                if (got > nres) got = nres;
            } else if (got > cap) {
                fail("too many results");
            }
            for (int i = 0; i < got; i++) ret[i] = out[i];
            return got;
        }
        if (cap >= NRET) {
            if (native->flags & NAT_RESULT_CAP) nativeRetCap = NRET;
            int got = native->fn(args, nargs, ret);
            if (got < 0) got = 0;
            if (got > NRET) got = NRET;
            if (nres >= 0 && got > nres) got = nres;
            return got;
        }
        Scratch *scratch = scratchEnter();
        Value *out = scratch->out;
        if (native->flags & NAT_RESULT_CAP) nativeRetCap = NRET;
        int got = native->fn(args, nargs, out);
        if (got < 0) got = 0;
        if (got > NRET) got = NRET;
        if (nres >= 0) {
            if (got > nres) got = nres;
        } else if (got > cap) {
            // The caller asked for every result but the destination ends at
            // the frame boundary: a clean error instead of the write past it
            // this path used to make (P0-16).
            scratchLeave(scratch);
            fail("too many results");
        }
        for (int i = 0; i < got; i++) ret[i] = out[i];
        scratchLeave(scratch);
        return got;
    }
    Value handler = getmeta(fn, MM_CALL);
    if (!isNil(handler)) {
        // From the shared pool rather than this frame: a REGS-sized local would
        // be 2 KB on every call(), including the native and foreign calls that
        // never reach here, and the __call chain re-enters this function.
        Scratch *scratch = scratchEnter();
        Value *buf = scratch->args;
        if (nargs > REGS - 1) fail("too many arguments");
        buf[0] = fn;
        for (int i = 0; i < nargs; i++) buf[i + 1] = args[i];
        // The buffer must live for the whole nested call: __call receives it as
        // its argument list, and a vararg callee reads them from it.
        chargeCall();
        int got = callBound(handler, buf, nargs + 1, ret, nres, cap);
        callDepth--;
        scratchLeave(scratch);
        return got;
    }
    fail("attempt to call a non-function value");
    return 0;
}

// call() saves nothing here: the depth is charged at each dispatch site in
// callCore (interpreted run, native, foreign, __call).
static int callImpl(Value fn, Value *args, int nargs, Value *ret, int nres, int cap) {
    int got;
    if (nres < 0 && cap < NRET) {
        // "All results" into a destination narrower than a frame: collect in
        // the pool, then copy only what fits, failing cleanly if more came
        // back.  This is the only shape where a non-native callee could
        // otherwise write past `ret`.
        Scratch *scratch = scratchEnter();
        got = callCore(fn, args, nargs, scratch->out, -1, NRET);
        if (got > cap) {
            scratchLeave(scratch);
            fail("too many results");
        }
        for (int i = 0; i < got; i++) ret[i] = scratch->out[i];
        scratchLeave(scratch);
    } else {
        got = callCore(fn, args, nargs, ret, nres, cap);
    }
    return got;
}

int call(Value fn, Value *args, int nargs, Value *ret, int nres) {
    // nres is the destination capacity whenever it is non-negative: every
    // caller in the tree passes a buffer (or a frame remainder) at least that
    // large.  nres == 0 still needs room for one Value, because callForeign
    // writes its single result before the caller drops it.
    int cap = nres > 0 ? nres : (nres == 0 ? 1 : NRET);
    return callImpl(fn, args, nargs, ret, nres, cap);
}

int callBound(Value fn, Value *args, int nargs, Value *ret, int nres, int cap) {
    if (cap < 0) cap = 0;
    return callImpl(fn, args, nargs, ret, nres, cap);
}

// pcall's body is a native but can recurse directly through itself; charge it
// explicitly since native dispatch no longer does.  A longjmp restores the
// saved depth in nativePcall, so a missing leave is harmless.
void callDepthEnter(void) { chargeCall(); }
void callDepthLeave(void) { callDepth--; }
