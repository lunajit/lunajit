// lj — the allocation half of the garbage collector.
//
// The heap is a set of 1 MiB blocks; gcAlloc bumps through the current block
// instead of calling malloc per object, and dead objects are recycled through
// size-classed free lists.  Objects never move: Values are raw SIGN|QNAN|ptr
// and the conservative C-stack scan assumes stable addresses.  Marking and
// sweeping live in gc_mark.c.
//
// Each block carries a slot bitmap, maintained by the allocation and sweep
// paths: the conservative scan uses it to tell a heap address from a lookalike
// word, and the sweep walks a block by extents to recycle a wholly dead one in
// one step.

#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "error.h"
#include "gc.h"
#include "gc_internal.h"

#ifdef LJ_GC_STRESS
// Every allocation collects (see gc_internal.h).  gcReserve tests
// `heapCount >= gcThreshold`, so zero makes the test always true.
size_t heapCount, gcThreshold = 0;
#else
size_t heapCount, gcThreshold = GC_MIN_THRESHOLD;
#endif
void *stackBottom;

// Bytes held by malloc'd side buffers (a table's array or hash part, a long
// string's bytes).  The accounting functions are inline in gc.h: the sweep
// calls them once per dead object.
size_t gcSideBytes, gcSideThreshold = (1u << 25);

// A request rounds up to the next class, so a recycled object of a class is
// always at least the size of any request that class serves.  Not static: the
// live-byte total (gcTotalBytes) sums a class size per live object.
const uint16_t gcClassSize[GC_NCLASS] = { 32, 48, 64, 96, 128, 192, 256 };

GcBlock *gcClassBlocks[GC_NCLASS];
void *gcBump, *gcBumpEnd;
GcBlock *gcBlocks, *gcBumpBlock, *gcFreeBlocks, **gcBlockMap, *gcBlockCache;
size_t gcBlockMapMask;

GcLink **gcDirect;
// The requested size of each gcDirect entry, parallel to it: an oversized
// object's cost is not derivable from its class byte.
size_t *gcDirectSize;
size_t gcDirectCount, gcDirectCap;

GcLink **gcCdata;
size_t gcCdataCount, gcCdataCap;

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

// Adds a block to the index.  Blocks arrive once per megabyte of fresh arena,
// so rebuilding the small table here is off the allocation path's hot part.
static void gcBlockIndex(GcBlock *block) {
    size_t blocks = 0;
    if (gcBlockMap)
        for (size_t i = 0; i <= gcBlockMapMask; i++)
            if (gcBlockMap[i]) blocks++;
    size_t have = gcBlockMap ? gcBlockMapMask + 1 : 0;
    size_t need = have;
    while (need < (blocks + 1) * 2) need = need ? need * 2 : 64;
    if (need > have) {
        GcBlock **map = calloc(need, sizeof *map);
        if (!map) fail("out of memory");
        if (gcBlockMap) {
            for (size_t i = 0; i <= gcBlockMapMask; i++) {
                GcBlock *b = gcBlockMap[i];
                if (!b) continue;
                size_t j = ((uintptr_t)b->data >> 20) * 2654435761u & (need - 1);
                while (map[j]) j = (j + 1) & (need - 1);
                map[j] = b;
            }
            free(gcBlockMap);
        }
        gcBlockMap = map;
        gcBlockMapMask = need - 1;
    }
    size_t i = ((uintptr_t)block->data >> 20) * 2654435761u & gcBlockMapMask;
    while (gcBlockMap[i]) i = (i + 1) & gcBlockMapMask;
    gcBlockMap[i] = block;
}

// Allocates and registers a fresh block.  `data` is aligned to the block size
// so an address in the heap maps to exactly one block by its high bits; the
// untouched alignment padding costs address space, not resident pages.
static GcBlock *gcNewBlock(void) {
    size_t bytes = sizeof(GcBlock) + GC_BLOCK_CAP - 1 + GC_BLOCK_CAP
                 + GC_BLOCK_BITS * sizeof(uint64_t);
    GcBlock *block = malloc(bytes);
    if (!block) fail("out of memory");
    block->next = gcBlocks;
    block->freeNext = NULL;
    block->raw = block;
    block->data = (uint8_t *)(((uintptr_t)(block + 1) + GC_BLOCK_CAP - 1)
                              & ~(uintptr_t)(GC_BLOCK_CAP - 1));
    block->bits = (uint64_t *)(block->data + GC_BLOCK_CAP);
    memset(block->bits, 0, GC_BLOCK_BITS * sizeof(uint64_t));
    block->objects = NULL;
    block->live = 0;
    block->sideBufs = block->keepWalk = 0;
    for (int c = 0; c < GC_NCLASS; c++) {
        block->freeHead[c] = NULL;
        block->classPrev[c] = block->classNext[c] = NULL;
    }
    gcBlocks = block;
    gcBlockIndex(block);
    return block;
}

// Bump-allocates an object `size` bytes long (pre-rounded to its class).
static void *gcBumpAlloc(size_t size) {
    GcBlock *block = gcBumpBlock;
    if (!block || (uintptr_t)gcBump + size > (uintptr_t)gcBumpEnd) {
        GcBlock *next = gcFreeBlocks;
        if (next) {
            // Recycled blocks were reset by the sweep: empty bitmap.
            gcFreeBlocks = next->freeNext;
            next->freeNext = NULL;
        } else {
            next = gcNewBlock();
        }
        block = gcBumpBlock = next;
        gcBump = block->data;
        gcBumpEnd = block->data + GC_BLOCK_CAP;
    }
    void *p = gcBump;
    gcBump = (uint8_t *)p + size;
    gcSlotMark(block, p);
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
    GcBlock *block = NULL;
    if (c != GC_DIRECT && (block = gcClassBlocks[c]) != NULL) {
        // Reuse a freed slot from the block that freed one most recently, so
        // a churning heap keeps its working set in the same megabyte.
        o = block->freeHead[c];
        block->freeHead[c] = o->next;
        if (!block->freeHead[c]) gcClassUnlink(block, c);
        // The sweep cleared this slot's bit when the object died; restate it
        // so the conservative scan treats the recycled object as an object.
        gcSlotMark(block, o);
    } else if (c != GC_DIRECT) {
        o = gcBumpAlloc(gcClassSize[c]);
        block = gcBumpBlock;
    } else {
        o = malloc(size);
        if (!o) fail("out of memory");
        // Oversized objects live outside the blocks, so record them for the
        // per-collection direct hash and the sweep.  Their requested size sits
        // in a parallel array: collectgarbage("count") adds it, and the class
        // byte cannot supply it.
        if (gcDirectCount == gcDirectCap) {
            size_t cap = gcDirectCap ? gcDirectCap * 2 : 32;
            GcLink **grown = realloc(gcDirect, cap * sizeof *grown);
            if (!grown) fail("out of memory");
            gcDirect = grown;
            size_t *sizes = realloc(gcDirectSize, cap * sizeof *sizes);
            if (!sizes) fail("out of memory");
            gcDirectSize = sizes;
            gcDirectCap = cap;
        }
        gcDirectSize[gcDirectCount] = size;
        gcDirect[gcDirectCount++] = o;
    }
    o->kind = kind;
    o->gcMark = 0;
    o->gcClass = (uint8_t)c;
    if (block) {
        o->next = block->objects;
        block->objects = o;
    }
    heapCount++;
    if (kind == O_CD) {
        // Oversized and class-sized alike: the finalizer pass needs every
        // cdata, and this array is far shorter than the heap.
        if (gcCdataCount == gcCdataCap) {
            size_t cap = gcCdataCap ? gcCdataCap * 2 : 16;
            GcLink **grown = realloc(gcCdata, cap * sizeof *grown);
            if (!grown) fail("out of memory");
            gcCdata = grown;
            gcCdataCap = cap;
        }
        gcCdata[gcCdataCount++] = o;
    }
    // Kinds that either come off a collector-owned list (O_CD) or own side
    // buffers allocated outside tables.c (O_STR, O_PRO, O_CT) can only be
    // cleaned up by visiting the object, so their blocks stay walkable.  Tables
    // are the exception: gcSideOwnerAdd tracks their buffers per block.
    if (c != GC_DIRECT && (kind == O_STR || kind == O_PRO || kind == O_CT || kind == O_CD))
        gcBlockOf((uintptr_t)o)->keepWalk++;
    return o;
}

void gcSideOwnerAdd(void *obj) {
    GcBlock *block = gcBlockOf((uintptr_t)obj);
    if (block) block->sideBufs++;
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
