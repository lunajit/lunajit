// lj — the interpreter-only build's JIT entry points and Lua facade.
//
// This unit is linked instead of jitcall.c, jithot.c, and jit_natives.c when
// LJ_HAS_JIT is 0 (see vm/platform.h and the Justfile's `build-nojit`).  It
// cannot emit code: the hot gate (jitOn/jitTick) is always closed, so the
// interpreter never asks for a compile, and no Jit cdata can be created.
//
// The Lua-visible `jit` table keeps its shape for the standard library:
// on/off are no-ops, rt is an empty helper table, iscompiled is false, and
// compile fails with a clear error instead of a nil-call (PLAN.md §6.1).  The
// full Lua-side facade is F06's contract; this is the minimum that makes the
// interpreter-only binary usable and self-explanatory.

#include <string.h>

#include "cdata.h"
#include "error.h"
#include "interp.h"
#include "jitruntime.h"
#include "natives.h"
#include "natives_internal.h"
#include "platform.h"
#include "strings.h"
#include "tables.h"

#if LJ_HAS_JIT
#error "vm/jit_stub.c is only for builds with LJ_HAS_JIT=0"
#endif

int jitEnabled = 0;
int jitCompiling;

bool jitOn(void) { return false; }

void jitSetEnabled(int on) { (void)on; }

int jitTick(Closure *cl) {
    (void)cl;
    return 0;
}

void jitHot(Closure *cl, int fromLoop, Value *regs, int nregs) {
    (void)cl; (void)fromLoop; (void)regs; (void)nregs;
}

void jitHotLoop(Closure *cl, int floopPc, Value *regs, int nregs) {
    (void)cl; (void)floopPc; (void)regs; (void)nregs;
}

int jitRunCode(Jit *jit, Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    (void)jit; (void)cl; (void)args; (void)nargs; (void)ret; (void)nres;
    return JIT_SKIP;
}

int callJit(CData *jitData, Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    // No compiled cdata can exist here, but a direct call still has to run
    // something: fall back to the interpreter exactly like a bail would.
    Jit *jit = (Jit *)jitData->data;
    Closure *use = cl ? cl : asObj(jit->fallback);
    return run(use, args, nargs, ret, nres);
}

int jitRtCall(Value fn, const Value *argA, int nargs, Value *slotA, int want, int maxout) {
    (void)fn; (void)argA; (void)nargs; (void)slotA; (void)want; (void)maxout;
    fail("JIT is not available in this build");
    return 0;
}

// --- the Lua facade ---------------------------------------------------------

NAT(nativeJitActive) { (void)args; (void)nargs; RET(0, FALSE); return 1; }

NAT(nativeJitCompile) {
    (void)args; (void)nargs; (void)ret;
    fail("JIT is not available on this platform");
    return 0;
}

NAT(nativeJitIsCompiled) {
    (void)args; (void)nargs;
    RET(0, FALSE);
    return 1;
}

NAT(nativeJitNoop) {
    (void)args; (void)nargs; (void)ret;
    return 0;
}

NAT_PUB(nativeJitOn) {
    (void)args; (void)nargs; (void)ret;
    return 0;
}

NAT_PUB(nativeJitOff) {
    (void)args; (void)nargs; (void)ret;
    return 0;
}

NAT_PUB(nativeJitRt) {
    (void)args; (void)nargs;
    RET(0, obj(newTable()));
    return 1;
}

NAT_PUB(nativeJitBind) {
    (void)ret;
    // Keep the same argument validation as the JIT build; only the final
    // "register this code" step is absent here.
    if (!isKind(ARG(0), O_CD)) fail("ffi.jitbind expects a struct cdata");
    CData *cdata = asObj(ARG(0));
    if (cdata->ct->ct != CT_STRUCT || cdata->ct->size < sizeof(Jit))
        fail("ffi.jitbind expects the jit function struct (code, fallback, consts, calls, bails)");
    if (!isKind(ARG(1), O_CLO)) fail("ffi.jitbind expects a closure as the fallback");
    fail("ffi.jitbind is not available in this build");
    return 0;
}

NAT_PUB(nativeJitIndex) {
    if (isKind(ARG(1), O_STR)) {
        const char *name = ((Str *)asObj(ARG(1)))->data;
        if (!strcmp(name, "compile")) {
            RET(0, obj(newNative(nativeJitCompile)));
            return 1;
        }
        if (!strcmp(name, "_active")) {
            RET(0, obj(newNative(nativeJitActive)));
            return 1;
        }
        if (!strcmp(name, "iscompiled")) {
            RET(0, obj(newNative(nativeJitIsCompiled)));
            return 1;
        }
        if (!strcmp(name, "_hot") || !strcmp(name, "_hotloop")) {
            RET(0, obj(newNative(nativeJitNoop)));
            return 1;
        }
    }
    RET(0, NIL);
    return 1;
}
