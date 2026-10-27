// lj — entering compiled code: the JitFn call chain.
//
// callJit, jitRunCode and jitRtCall stay in one translation unit on purpose:
// gcc -O2 inlines the callJit -> jitRunCode chain, and the call helper's
// frame-local fast path is the hot path for every compiled call.  Splitting
// them adds a call per compiled call (see the -O2 vs -Os note in the Justfile).
// The marshalling pool is the implementation fragment below; the no-JIT build
// gets the same fragment from scratch.c instead.

#include <stdlib.h>

#include "call.h"
#include "cdata.h"
#include "gc.h"
#include "error.h"
#include "interp.h"
#include "jitruntime.h"
#include "platform.h"
#include "prof.h"
#include "scratch.h"

#if !LJ_HAS_JIT
#error "vm/jitcall.c is only for JIT-enabled builds"
#endif

#define PROF_RT(kind) do { if (profEnabled) profRt(kind); } while (0)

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

// no_sanitize("function"): the target is raw machine code on an mmap'd page,
// which has no CFI cookie for UBSan's function-type check (same reason callJit
// has it).
#if defined(__clang__)
__attribute__((no_sanitize("function")))
#endif
int jitRunCode(Jit *jit, Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    if (!jitEnabled || jit->bails > JIT_MAX_BAILS) return -1;
    jit->calls++;
    // The machine code is shared by every closure of the proto, so it reads
    // upvalues through the closure that was actually called.
    Closure *use = cl ? cl : asObj(jit->fallback);
    return ((JitFn)jit->code)(args, nargs, ret, jit->consts, use, nres);
}

// ---------------------------------------------------------------------------
// The prologue/epilogue helpers emitted code calls.
//
// P0-7: compiled frames recurse on the C stack, which the interpreter's
// stackTop budget knows nothing about.  Each machine frame reserves Value slots
// proportional to its byte size, so the shared budget bounds the C stack the
// compiled recursion can consume and run()'s ordinary nested calls see the same
// pressure.  A throw unwinds the reservation through pcall's stackTop restore;
// a normal return releases it in the epilogue.
// Instrumented builds give every C frame a redzone and much more stack usage
// per compiled call (the machine frame itself is not instrumented, but the
// jitRtCall/jitTryRun helpers on the recursion path are).  Charge more Value
// slots per frame so the budget trips before the sanitizer's stack guard, while
// staying above the interpreter's own 4096-frame depth: scale 3 keeps the
// depth for the smallest frames around 6000, so valid recursion such as 3000
// still matches the interpreter.  Release builds compile this to 1 and keep the
// previous accounting exactly.
#if defined(__SANITIZE_ADDRESS__)
# define JIT_STACK_SCALE 3
#elif defined(__has_feature)
# if __has_feature(address_sanitizer)
#  define JIT_STACK_SCALE 3
# endif
#endif
#ifndef JIT_STACK_SCALE
# define JIT_STACK_SCALE 1
#endif

void jitRtEnterFrame(long cost) {
    if (cost < 1) cost = 1;
    size_t slots = (size_t)cost * JIT_STACK_SCALE;
    if (slots > STACK - stackTop) fail("stack overflow");
    stackTop += slots;
}

uint64_t jitRtLeaveFrame(uint64_t ret, long cost) {
    if (cost > 0) stackTop -= (size_t)cost * JIT_STACK_SCALE;
    return ret;
}

// Release builds charge/release the stack budget inline in the emitted
// prologue/epilogue: two C calls per compiled call is measurable for tiny
// functions.  Only the overflow path is a call, so the hot path is a few
// instructions.  ASan builds keep the helpers above (they apply
// JIT_STACK_SCALE), and codegen picks the inline path only when the frame-root
// registry is absent, i.e. exactly outside sanitizer builds.
const size_t jitStackLimit = STACK;
void jitRtStackOverflow(void) { fail("stack overflow"); }

// P0-6: true when an open upvalue aliases one of the region's interpreter
// registers *and* the region itself touches that register (the compile-time
// mask has one bit per register; bit set = read or written inside the loop).
// A region that can run user code must not hold a private copy of such a slot:
// a callee can change it through the upvalue between the copy-in and copy-back.
// Registers captured but untouched are fine -- jitRtRegionRefresh syncs them
// just before the write-back.  A region cannot create a new upvalue over its
// own frame (CLOSURE is refused inside a region), so the captured set cannot
// change while it owns the loop.
int jitRtRegionCaptured(Value *regs, long nregs, const uint8_t *mask) {
    if (!regs || nregs <= 0 || !mask) return 1;
    if (regs < stack || regs >= stack + STACK) return 1;
    size_t off = (size_t)(regs - stack);
    if (off % REGS) return 1;
    size_t frame = off / REGS;
    if (frame >= MAXFRAMES) return 1;
    for (Upval *upval = openLists[frame]; upval; upval = upval->next) {
        if (upval->slot < regs || upval->slot >= regs + nregs) continue;
        long r = (long)(upval->slot - regs);
        if (mask[r >> 3] & (uint8_t)(1u << (r & 7))) return 1;
    }
    return 0;
}

// Sync captured-but-untouched machine slots from the interpreter frame just
// before a region writes its copy back: a callee may have written the
// interpreter slot through the upvalue, and that value must win.  Registers in
// the touched mask are skipped -- with no user-code op in the region they can
// only have been written by the region itself, whose machine copy is
// authoritative.  `slot0` is the machine frame's address for R[0]; R[r] lives
// at slot0[-r].
void jitRtRegionRefresh(Value *regs, long nregs, Value *slot0, const uint8_t *mask) {
    if (!regs || nregs <= 0 || !slot0 || !mask) return;
    if (regs < stack || regs >= stack + STACK) return;
    size_t off = (size_t)(regs - stack);
    if (off % REGS) return;
    size_t frame = off / REGS;
    if (frame >= MAXFRAMES) return;
    for (Upval *upval = openLists[frame]; upval; upval = upval->next) {
        if (upval->slot < regs || upval->slot >= regs + nregs) continue;
        long r = (long)(upval->slot - regs);
        if (mask[r >> 3] & (uint8_t)(1u << (r & 7))) continue;
        slot0[-r] = regs[r];
    }
}

// H3: a whole-function guard bail after an observable op cannot restart at pc 1.
// Generated code copied its register file (ascending) and supplied the original
// pc, the varargs, the frame top and its open-upvalue chain; runResume adopts
// them and continues the interpreter without replaying the completed prefix.
int jitRtResume(void *cl, Value *regs, long nregs, long pc, Value *va, long nva,
                long top, Upval *open, Value *ret, long nres) {
    // A resumed bail is still a bail for the struct's budget: without the
    // count a function whose guards keep failing would be retried forever.
    Proto *proto = ((Closure *)cl)->proto;
    if (isKind(proto->jit, O_CD)) {
        Jit *jit = (Jit *)((CData *)asObj(proto->jit))->data;
        jit->bails++;
    }
    if (profEnabled) profBail();
    JitResume f;
    f.cl = (Closure *)cl;
    f.regs = regs;
    f.nregs = (int)nregs;
    f.pc = (int)pc;
    f.va = va;
    f.nva = (int)nva;
    f.top = (int)top;
    f.open = open;
    f.ret = ret;
    f.nres = nres;
    return runResume(&f);
}

// jitRtCall marshals small calls in its own frame; anything wider goes through
// the shared pool.  Both sizes are in Values.
#define SMALL_ARGS 8
#define SMALL_OUT  4

// The pool stays in this translation unit so jitRtCall and jitRtCallBig keep
// their existing code generation (an out-of-line pool costs a few bytes).
#include "scratch_impl.h"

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
        Jit *jit;
        got = jitTryRun(fn, args, nargs, out, want, &jit);
        if (got >= 0) {
            if (profEnabled) profJitCall();
            int count = want >= 0 ? want : got;
            if (count > maxout) fail("too many results");
            for (int j = 0; j < count; j++) slotA[-j] = j < got ? out[j] : NIL;
            scratchLeave(scratch);
            return count;
        }
        if (got == JIT_BAIL) jit->bails++;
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
            Jit *jit;
            got = jitTryRun(fn, args, nargs, out, want, &jit);
            if (got >= 0 || got == JIT_BAIL) {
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
