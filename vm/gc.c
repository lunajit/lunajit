// lj — the allocation half of the garbage collector.
//
// The heap is a set of malloc'd blocks; gcAlloc bumps through the current block
// instead of calling malloc per object, and dead objects are recycled through
// size-classed free lists.  Objects never move: Values are raw SIGN|QNAN|ptr and
// the conservative C-stack scan assumes stable addresses.  Marking and sweeping
// live in gc_mark.c.

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "error.h"
#include "gc.h"
#include "gc_internal.h"

size_t heapCount, gcThreshold = GC_MIN_THRESHOLD;
GcLink *heapHead;
void *stackBottom;

size_t gcSideBytes, gcSideThreshold = (1u << 25);

// Notes the bytes, and does not collect: called from an object's constructor
// before the field that owns the buffer is set.
void gcSideAlloc(size_t bytes) { gcSideBytes += bytes; }
void gcSideFree(size_t bytes) {
    if (gcSideBytes > bytes) gcSideBytes -= bytes; else gcSideBytes = 0;
}
void gcSideRealloc(size_t oldBytes, size_t newBytes) {
    if (newBytes > oldBytes) gcSideAlloc(newBytes - oldBytes);
    else gcSideFree(oldBytes - newBytes);
}

// A request rounds up to the next class, so a recycled object of a class is
// always at least the size of any request that class serves.
static const uint16_t gcClassSize[GC_NCLASS] = { 32, 48, 64, 96, 128, 192, 256 };

GcLink *gcFree[GC_NCLASS];
void *gcBump, *gcBumpEnd;
GcBlock *gcBlocks;

// Maps ceil(size / 16) -- sizes grouped in 16-byte buckets -- to a class in
// gcClassSize.  A 17-entry table rather than a compare chain on the allocation
// path: 32/48/64/96/128/192/256 are classes 0..6, and anything a request rounds
// up to within the arena lands in the same bucket as before.  Index 0 is the
// size==0 case, which is class 0 like every other request up to 32 bytes.
// Alignment is unchanged: gcClassSize stays 16-byte aligned and gcBumpAlloc
// still hands out class-sized (pre-rounded) requests.
static const uint8_t gcClassOf16[17] = {
    0,0,0, 1, 2, 3,3, 4,4, 5,5,5,5, 6,6,6,6
};

// The size class of a request, or GC_DIRECT when it exceeds the arena.
static int gcClassOf(size_t size) {
    return size > 256 ? GC_DIRECT : gcClassOf16[(size + 15) >> 4];
}

#ifndef NDEBUG
// One-time check of the table against every class boundary, plus the point
// where requests leave the arena.  Called from gcInit only, so it is never on
// the allocation path; a build defining NDEBUG compiles it out.
static void gcCheckClassOf(void) {
    static const struct { size_t size; int cls; } cases[] = {
        { 0, 0 },   { 1, 0 },   { 32, 0 },  { 33, 1 },   { 48, 1 },   { 49, 2 },
        { 64, 2 },  { 65, 3 },  { 96, 3 },  { 97, 4 },   { 128, 4 },  { 129, 5 },
        { 192, 5 }, { 193, 6 }, { 256, 6 }, { 257, GC_DIRECT }
    };
    for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++)
        if (gcClassOf(cases[i].size) != cases[i].cls)
            fail("gc: size class table is wrong at a class boundary");
}
#endif

// Bump-allocates from the current block, growing the block list when it runs
// out.  Class requests are pre-rounded, so this keeps 16-byte alignment.
static void *gcBumpAlloc(size_t size) {
    if ((uintptr_t)gcBump + size > (uintptr_t)gcBumpEnd) {
        size_t cap = size > (1 << 20) ? size : (1 << 20);
        GcBlock *block = malloc(sizeof(GcBlock) + cap);
        if (!block) fail("out of memory");
        block->next = gcBlocks;
        block->cap = cap;
        gcBlocks = block;
        gcBump = block->data;
        gcBumpEnd = block->data + cap;
    }
    void *p = gcBump;
    gcBump = (uint8_t *)gcBump + size;
    return p;
}

void gcInit(void *bottom) {
#ifndef NDEBUG
    gcCheckClassOf();
#endif
    // `bottom` is a live word in main's frame, so it bounds the portion of the
    // downward-growing stack that can contain VM temporaries.
    stackBottom = bottom;
}

void *gcAlloc(size_t size, uint8_t kind) {
    gcReserve();
    // A recycled object of the right class when one is free, else a bump from
    // the arena (class requests) or a bare malloc (oversized).  The constructors
    // initialize every field, so only the mark bit needs clearing.
    int c = gcClassOf(size);
    GcLink *o;
    if (c != GC_DIRECT && (o = gcFree[c])) {
        gcFree[c] = o->next;
    } else if (c != GC_DIRECT) {
        o = gcBumpAlloc(gcClassSize[c]);
    } else {
        o = malloc(size);
        if (!o) fail("out of memory");
    }
    o->kind = kind;
    o->gcMark = 0;
    o->gcClass = (uint8_t)c;
    o->next = heapHead;
    heapHead = o;
    heapCount++;
    return o;
}

void *gcAllocZeroed(size_t size, uint8_t kind) {
    // gcAlloc already reserves, so the caller's allocation point is the one that
    // can collect.
    void *p = gcAlloc(size, kind);
    // From the first byte past the header, which carries the heap link and the
    // mark bit.  These bytes are load-bearing: several constructors leave fields
    // for the collector to read as nil before they get round to storing them.
    memset((uint8_t *)p + sizeof(Obj), 0, size - sizeof(Obj));
    return p;
}
