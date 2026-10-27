#include "call.h"

#include "cdata.h"
#include "error.h"
#include "ffi.h"
#include "interp.h"
#include "jitruntime.h"
#include "meta.h"
#include "prof.h"
#include "scratch.h"
#include "value.h"

// See call.h.  Initialised to a full frame so an unusual native invocation
// cannot read an uninitialised value; every dispatch site overwrites it.
int nativeRetCap = NRET;

// See call.h.  A longjmp skips the decrements below, so every protected
// boundary (nativePcall) checkpoints and restores it.
int callDepth;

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
        Proto *proto = cl->proto;
        Value jitValue = proto->jit;
        if (isKind(jitValue, O_CD)) {
            Jit *jit = NULL;
            int got = jitTryRun(fn, args, nargs, ret, nres, &jit);
            if (got >= 0) {
                if (nres >= 0 && got > nres) got = nres;
                if (profEnabled) profJitCall();
                return got;
            }
            // The bail is charged exactly as callJit charges it.  The code
            // already ran, so interpret instead of asking for it again.
            if (got == JIT_BAIL && jitEnabled && jit->bails <= JIT_MAX_BAILS) jit->bails++;
            return run(cl, args, nargs, ret, nres);
        }
        if (isNil(jitValue) && jitEnabled && jitTick(cl)) jitHot(cl, 0, args, nargs);
        return run(cl, args, nargs, ret, nres);
    }
    if (isKind(fn, O_FFN)) return callForeign(asObj(fn), args, nargs, ret, nres);
    if (isKind(fn, O_NAT)) {
        Native *native = asObj(fn);
        // A native must never write past the caller's result area.  When that
        // area is a whole frame (the common case, including every call from
        // compiled code) it writes straight into `ret`; otherwise the results
        // land in the marshalling pool first and only the ones that fit are
        // copied out.  The native always sees a full frame of room, so a
        // long result list is either truncated by the caller's nres or fails
        // the capacity check here -- never an out-of-frame write.
        if (cap >= NRET) {
            nativeRetCap = NRET;
            int got = native->fn(args, nargs, ret);
            if (got < 0) got = 0;
            if (got > NRET) got = NRET;
            if (nres >= 0 && got > nres) got = nres;
            return got;
        }
        Scratch *scratch = scratchEnter();
        Value *out = scratch->out;
        nativeRetCap = NRET;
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
    if (isKind(fn, O_CD) && jitType && ((CData *)asObj(fn))->ct == jitType)
        return callJit(asObj(fn), NULL, args, nargs, ret, nres);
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
        int got = callBound(handler, buf, nargs + 1, ret, nres, cap);
        scratchLeave(scratch);
        return got;
    }
    fail("attempt to call a non-function value");
    return 0;
}

// Counts every call() re-entry, compiled or interpreted.  A chain that recurses
// through C (metamethod dispatch, pcall, a callback native) grows the native
// stack once per level even when no interpreter frame is pushed; this bounds
// it at a point comfortably inside the C stack, long before the frame budget or
// a signal would decide the outcome.  Restored by nativePcall on unwind.
static int callImpl(Value fn, Value *args, int nargs, Value *ret, int nres, int cap) {
    // The compiler itself runs Lua helpers through call().  Give a compile
    // triggered late in a deep program headroom over the user's budget (so it
    // cannot turn into a spurious stack error) while still bounding a compile
    // that recurses through user-replaceable globals.
    int limit = jitCompiling ? LJ_MAX_CCALL + 2048 : LJ_MAX_CCALL;
    if (callDepth >= limit) fail("stack overflow");
    callDepth++;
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
    callDepth--;
    return got;
}

int call(Value fn, Value *args, int nargs, Value *ret, int nres) {
    // nres is the destination capacity whenever it is non-negative: every
    // caller in the tree passes a buffer (or a frame remainder) at least that
    // large.  nres == 0 still needs room for one Value, because callForeign and
    // the JIT write their single result before the caller drops it.
    int cap = nres > 0 ? nres : (nres == 0 ? 1 : NRET);
    return callImpl(fn, args, nargs, ret, nres, cap);
}

int callBound(Value fn, Value *args, int nargs, Value *ret, int nres, int cap) {
    if (cap < 0) cap = 0;
    return callImpl(fn, args, nargs, ret, nres, cap);
}
