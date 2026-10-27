// lj — private collector state shared by gc.c (allocation) and gc_mark.c
// (mark/sweep).
//
// Nothing here is part of the VM's public contract; gc.h is.

#pragma once

#include <stddef.h>
#include <stdint.h>

#include "value.h"

typedef struct GcLink {
    // Layout-compatible with OBJ_HEADER (vm/value.h) and with Table: kind@0,
    // gcMark@1, gcClass@3, next@8.
    uint8_t kind, gcMark, pad2, gcClass;
    struct GcLink *next;
} GcLink;

// Collect once the heap grows past this many objects.
#ifndef GC_MIN_THRESHOLD
#define GC_MIN_THRESHOLD (1 << 16)
#endif

// LJ_GC_STRESS: collect before every object allocation instead of on the heap
// threshold.  A build passes -DLJ_GC_STRESS; gc.c then starts the threshold at
// zero (gcReserve's `heapCount >= gcThreshold` is always true) and restores it
// after each collection.  A root that exists only in a C local, or that is
// written after a further allocation, is exercised on every step instead of
// only when the threshold happens to trip.  The conservative C-stack scan is
// what makes this safe on the native targets; a wasm build has no stack scan
// and must not use it.  Expect a large slowdown: this is an invariant build,
// not a benchmark build.

#define GC_NCLASS 7
#define GC_DIRECT 0xFF   // gcClass value for oversized malloc'd objects

// The rounded byte size of each size class: what an object of that class costs,
// for the collector's live-byte accounting (collectgarbage("count")).  Defined
// in gc.c.
extern const uint16_t gcClassSize[GC_NCLASS];

// One megabyte of 16-byte-aligned slots, reached by a bump pointer, with a
// bitmap that marks the slots where an allocated object starts.  The bitmap is
// what the conservative C-stack scan probes instead of a hash set of the heap,
// and clearing it when an object dies is what keeps that memory from being
// traced after its side buffers are gone.
//
// Each block also threads its own list of allocated objects.  A sweep therefore
// visits one contiguous megabyte at a time, and a block whose objects all died,
// none were put on a free list and none owned a malloc'd side buffer is
// recycled whole: its bump pointer resets and no object header is touched.
#define GC_BLOCK_CAP   ((size_t)1 << 20)
#define GC_BLOCK_SLOTS (GC_BLOCK_CAP / 16)
#define GC_BLOCK_BITS  (GC_BLOCK_SLOTS / 64)

typedef struct GcBlock {
    struct GcBlock *next;      // every block, for shutdown
    struct GcBlock *freeNext;  // recycled blocks waiting to be bump-filled
    void *raw;                 // malloc result; `data` is aligned inside it
    uint8_t *data;             // GC_BLOCK_CAP bytes, start of one 1 MiB region
    uint64_t *bits;            // one bit per 16-byte slot while it is allocated
    struct GcLink *objects;    // allocated objects in this block, newest first
    uint32_t live;             // objects marked in the current collection
    uint32_t sideBufs;         // side buffers owned by objects in this block
    uint32_t keepWalk;         // objects here whose kinds must be visited
    // Free objects in this block, per size class, and this block's links in
    // the per-class list of blocks that have one.  Keeping the free lists
    // inside their block is what lets a block be recycled even when it holds
    // freed slots: dropping the block drops the lists with it, where a global
    // list would be left with dangling nodes.
    struct GcLink *freeHead[GC_NCLASS];
    struct GcBlock *classPrev[GC_NCLASS], *classNext[GC_NCLASS];
} GcBlock;

extern size_t heapCount, gcThreshold;
// Live object bytes plus side buffers: what collectgarbage("count") reports.
// Computed from the live lists on demand (gc_mark.c), so there is no counter to
// drift when an allocation or a sweep fails halfway.
size_t gcTotalBytes(void);
extern GcBlock *gcClassBlocks[GC_NCLASS];
extern GcBlock *gcBlocks, *gcBumpBlock, *gcFreeBlocks;
extern void *gcBump, *gcBumpEnd;

// Block index: a hash table keyed by the 1 MiB region `data` starts in, so the
// hot membership test is one probe.  `data` is aligned to the block size, so a
// key hit proves the address lies inside that block.
extern GcBlock **gcBlockMap;
extern size_t gcBlockMapMask;
// One-entry cache: allocation and sweeping walk objects in address order within
// a block, so this turns nearly every probe into one range compare.
extern GcBlock *gcBlockCache;

// Oversized objects are malloc'd outside the blocks; the array lists the
// allocated ones and the hash covers them during a collection.  `gcDirectSize`
// holds each entry's requested size, which the class byte cannot supply.
extern GcLink **gcDirect;
extern size_t *gcDirectSize;
extern size_t gcDirectCount, gcDirectCap;

// Live cdata objects: the finalizer pass visits only these instead of the heap.
extern GcLink **gcCdata;
extern size_t gcCdataCount, gcCdataCap;

static inline void gcClassLink(GcBlock *b, int c) {
    b->classPrev[c] = NULL;
    b->classNext[c] = gcClassBlocks[c];
    if (gcClassBlocks[c]) gcClassBlocks[c]->classPrev[c] = b;
    gcClassBlocks[c] = b;
}

static inline void gcClassUnlink(GcBlock *b, int c) {
    if (b->classPrev[c]) b->classPrev[c]->classNext[c] = b->classNext[c];
    else gcClassBlocks[c] = b->classNext[c];
    if (b->classNext[c]) b->classNext[c]->classPrev[c] = b->classPrev[c];
    b->classPrev[c] = b->classNext[c] = NULL;
}

// The C stack base, recorded by gcInit and scanned by markCStack.
extern void *stackBottom;

// Whether `p` is the address of an allocated, not-yet-swept heap object.
bool gcIsHeapObject(const void *p);

static inline GcBlock *gcBlockOf(uintptr_t a) {
    GcBlock *cache = gcBlockCache;
    if (cache && a - (uintptr_t)cache->data < GC_BLOCK_CAP) return cache;
    if (!gcBlockMap) return NULL;
    uint32_t key = (uint32_t)(a >> 20);
    size_t i = (key * 2654435761u) & gcBlockMapMask;
    for (;;) {
        GcBlock *b = gcBlockMap[i];
        if (!b) return NULL;
        if ((uint32_t)((uintptr_t)b->data >> 20) == key) {
            gcBlockCache = b;
            return b;
        }
        i = (i + 1) & gcBlockMapMask;
    }
}

static inline bool gcSlotSet(GcBlock *b, const void *p) {
    // The conservative C-stack scan feeds arbitrary words here.  gcBlockOf's
    // key is the 1 MiB region, and an aligned word can share that key without
    // lying inside this block (or lie before its data); reject the out-of-range
    // case before indexing the bitmap.
    uintptr_t off = (uintptr_t)p - (uintptr_t)b->data;
    if (off >= GC_BLOCK_CAP) return false;
    size_t i = off >> 4;
    return (b->bits[i >> 6] >> (i & 63)) & 1;
}

static inline void gcSlotMark(GcBlock *b, const void *p) {
    size_t i = ((const uint8_t *)p - b->data) >> 4;
    b->bits[i >> 6] |= (uint64_t)1 << (i & 63);
}

static inline void gcSlotClear(GcBlock *b, const void *p) {
    size_t i = ((const uint8_t *)p - b->data) >> 4;
    b->bits[i >> 6] &= ~((uint64_t)1 << (i & 63));
}
