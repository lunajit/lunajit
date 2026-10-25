// lj — entering compiled code: the JitFn call chain and the marshalling pool.
//
// callJit, jitRunCode and jitRtCall stay in one translation unit on purpose:
// gcc -O2 inlines the callJit -> jitRunCode chain, and the call helper's
// frame-local fast path is the hot path for every compiled call.  Splitting
// them adds a call per compiled call (see the -O2 vs -Os note in the Justfile).

#include <stdlib.h>

#include "call.h"
#include "error.h"
#include "interp.h"
#include "jitruntime.h"
#include "prof.h"
#include "scratch.h"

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

int jitRunCode(Jit *jit, Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    if (!jitEnabled || jit->bails > JIT_MAX_BAILS) return -1;
    jit->calls++;
    // The machine code is shared by every closure of the proto, so it reads
    // upvalues through the closure that was actually called.
    Closure *use = cl ? cl : asObj(jit->fallback);
    return ((JitFn)jit->code)(args, nargs, ret, jit->consts, use, nres);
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
