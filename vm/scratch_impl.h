// lj — the marshalling-pool implementation (see scratch.h).
//
// Included by exactly one translation unit per build: jitcall.c when the JIT
// is enabled (so the pool and jitRtCall compile together, as they always
// have), and scratch.c in the interpreter-only build.  Keeping the definitions
// in one fragment avoids a second copy of the nesting-depth logic.

#pragma once

// The includer must provide <stdlib.h> (malloc/realloc/free), fail() from
// error.h, and the Scratch type from scratch.h.

// The buffers cannot be locals: a REGS-sized pair is 4 KB per level of
// compiled recursion, which turns deep recursion into a SIGSEGV instead of a
// "stack overflow" error.  They cannot be one static buffer either, because a
// call out of generated code re-enters run() and can reach this helper again
// while the outer invocation still uses its buffer.  So they are a stack of
// slabs keyed by nesting depth, the first SCRATCH_INLINE levels static and the
// rest on the heap.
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

// Checkpoint and restore for a longjmp boundary.  An error thrown out of a
// call skips every scratchLeave between it and pcall, so the depth would stay
// raised for the rest of the process -- and each level above SCRATCH_INLINE is a
// 4 KiB slab, with the depth ratcheting up on every caught error.  nativePcall
// saves the depth before the protected call and restores it on both paths.
//
// Not static: vm/libs.c links to them, and exactly one translation unit per
// build includes this file.
size_t scratchDepthSave(void) { return scratchDepth; }

void scratchDepthRestore(size_t depth) { scratchDepth = depth; }
