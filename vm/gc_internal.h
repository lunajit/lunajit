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

typedef struct GcBlock { struct GcBlock *next; size_t cap; uint8_t data[]; } GcBlock;

// Collect once the heap grows past this many objects.
#ifndef GC_MIN_THRESHOLD
#define GC_MIN_THRESHOLD (1 << 16)
#endif

#define GC_NCLASS 7
#define GC_DIRECT 0xFF   // gcClass value for oversized malloc'd objects

// The heap list and the size-class free lists: written by gcAlloc, walked by
// the sweep.
extern GcLink *heapHead;
extern size_t heapCount, gcThreshold;
extern GcLink *gcFree[GC_NCLASS];
extern GcBlock *gcBlocks;
extern void *gcBump, *gcBumpEnd;

// The C stack base, recorded by gcInit and scanned by markCStack.
extern void *stackBottom;
