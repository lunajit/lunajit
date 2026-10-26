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

int callDispatch(Value fn, Value *args, int nargs, Value *out, int want) {
    // call() already dispatches a compiled closure to its machine code, with
    // the same fallback; keeping a second copy here only duplicated the test.
    return call(fn, args, nargs, out, want);
}

int call(Value fn, Value *args, int nargs, Value *ret, int nres) {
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
        Value out[NRET];
        int got = ((Native *)asObj(fn))->fn(args, nargs, out);
        if (nres >= 0 && got > nres) got = nres;
        for (int i = 0; i < got; i++) ret[i] = out[i];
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
        int got = call(handler, buf, nargs + 1, ret, nres);
        scratchLeave(scratch);
        return got;
    }
    fail("attempt to call a non-function value");
    return 0;
}
