#include <setjmp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "error.h"
#include "gc.h"
#include "interp.h"

// Full per-object cleanup at shutdown, for a sanitizer build that reports the
// leaks; otherwise the OS reclaims the process's memory at exit.
#if defined(__SANITIZE_ADDRESS__)
#define LJ_GC_FULL_CLEANUP 1
#elif defined(__clang__) && defined(__has_feature)
#if __has_feature(address_sanitizer)
#define LJ_GC_FULL_CLEANUP 1
#endif
#endif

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

static GcLink *heapHead;
size_t heapCount, gcThreshold = GC_MIN_THRESHOLD;
static void *stackBottom;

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

// The heap is a set of malloc'd blocks; gcAlloc bumps through the current block
// instead of calling malloc per object, and dead objects are recycled through
// size-classed free lists.  Objects never move: Values are raw SIGN|QNAN|ptr and
// the conservative C-stack scan assumes stable addresses.

#define GC_NCLASS 7
// A request rounds up to the next class, so a recycled object of a class is
// always at least the size of any request that class serves.
static const uint16_t gcClassSize[GC_NCLASS] = { 32, 48, 64, 96, 128, 192, 256 };
#define GC_DIRECT 0xFF   // gcClass value for oversized malloc'd objects

static GcLink *gcFree[GC_NCLASS];
static void *gcBump, *gcBumpEnd;

typedef struct GcBlock { struct GcBlock *next; size_t cap; uint8_t data[]; } GcBlock;
static GcBlock *gcBlocks;

// The size class of a request, or GC_DIRECT when it exceeds the arena.
static int gcClassOf(size_t size) {
    for (int i = 0; i < GC_NCLASS; i++)
        if (size <= gcClassSize[i]) return i;
    return GC_DIRECT;
}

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

#define MAX_ROOTS 64
static Value *roots[MAX_ROOTS];
static int rootCount;

void gcRoot(Value *slot) {
    if (rootCount == MAX_ROOTS) fail("gc: too many roots");
    roots[rootCount++] = slot;
}

#define MAX_TEMP_ROOTS 256
static Obj *tempRoots[MAX_TEMP_ROOTS];
static size_t tempRootCount;

void gcPushRoot(void *obj) {
    if (tempRootCount == MAX_TEMP_ROOTS) fail("gc: too many temporary roots");
    tempRoots[tempRootCount++] = obj;
}

void gcPopRoot(void) {
    if (tempRootCount) tempRootCount--;
}

size_t gcRootDepth(void) { return tempRootCount; }
void gcRootSetDepth(size_t depth) { tempRootCount = depth; }

static void (*markHooks[16])(void);
static int markHookCount;

void gcAtMark(void (*fn)(void)) {
    if (markHookCount == 16) fail("gc: too many mark hooks");
    markHooks[markHookCount++] = fn;
}

static void (*sweepHooks[8])(void);
static int sweepHookCount;

void gcAtSweep(void (*fn)(void)) {
    if (sweepHookCount == 8) fail("gc: too many sweep hooks");
    sweepHooks[sweepHookCount++] = fn;
}

typedef struct FinNode { Value fin, target; struct FinNode *next; } FinNode;
static FinNode *finQueue;

// Heap membership set, built at the start of each collection so the conservative
// C-stack scan can tell heap objects from lookalike words.
static GcLink **heapSet;
static size_t heapSetCap;

static void heapSetInsert(GcLink *o) {
    size_t i = (uintptr_t)o >> 4 & (heapSetCap - 1);
    while (heapSet[i]) i = (i + 1) & (heapSetCap - 1);
    heapSet[i] = o;
}

static bool heapSetHas(GcLink *o) {
    size_t i = (uintptr_t)o >> 4 & (heapSetCap - 1);
    while (heapSet[i] && heapSet[i] != o) i = (i + 1) & (heapSetCap - 1);
    return heapSet[i] == o;
}

void gcMarkObj(void *p) {
    GcLink *o = p;
    // heapSetHas only compares pointers, and must run before o is dereferenced,
    // because the conservative scan feeds us garbage words.
    if (!o || !heapSetHas(o) || o->gcMark) return;
    o->gcMark = 1;
    switch (o->kind) {
    case O_STR:
    case O_NAT:
    case O_FFN:
        break;
    case O_TAB: {
        Table *table = (Table *)o;
        if (table->meta) gcMarkObj(table->meta);
        for (uint32_t i = 0; i < table->acap; i++) gcMark(table->arr[i]);
        for (uint32_t i = 0; i < table->cap; i++) {
            gcMark(table->slots[i].key);
            gcMark(table->slots[i].val);
        }
        break;
    }
    case O_CLO: {
        Closure *cl = (Closure *)o;
        // proto may be NULL: the closure is reachable while still under
        // construction (readProto assigns it after the allocation).
        if (!cl->proto) break;
        gcMarkObj(cl->proto);
        gcMark(cl->jit);
        gcMark(cl->region);
        for (int i = 0; i < cl->proto->numUpvals; i++) gcMarkObj(cl->upvals[i]);
        break;
    }
    case O_PRO: {
        Proto *proto = (Proto *)o;
        for (int i = 0; i <= proto->numConsts; i++) gcMark(proto->consts[i]);
        // The machine code keeps its consts blob and fallback closure alive.
        gcMark(proto->jit);
        gcMark(proto->region);
        break;
    }
    case O_UPV: {
        Upval *upval = (Upval *)o;
        if (upval->slot == &upval->closed) gcMark(upval->closed);
        else if (upval->next) gcMarkObj(upval->next);   // keep the open list whole
        break;
    }
    case O_CT: {
        CType *ctype = (CType *)o;
        if (ctype->base) gcMarkObj((void *)ctype->base);
        for (int i = 0; ctype->fields && i < ctype->nfields; i++)
            gcMarkObj((void *)ctype->fields[i].type);
        break;
    }
    case O_CD: {
        CData *cdata = (CData *)o;
        gcMarkObj((void *)cdata->ct);
        gcMark(cdata->fin);
        if (jitType && cdata->ct == jitType) gcMark(((Jit *)cdata->data)->fallback);
        break;
    }
    }
}

void gcMark(Value v) { if (isObj(v)) gcMarkObj(asObj(v)); }

// Scans the C stack conservatively.  setjmp spills the registers first, so every
// live C temporary is somewhere in the scanned range.  no_sanitize: the scan
// reads straight across other frames' redzones by design.
#if defined(__clang__) || defined(__GNUC__)
__attribute__((no_sanitize("address")))
#endif
static void markCStack(void) {
    jmp_buf jb;
    memset(&jb, 0, sizeof jb);
    setjmp(jb);
    uintptr_t top = (uintptr_t)&jb & ~(sizeof(void *) - 1);
    uintptr_t bottom = (uintptr_t)stackBottom;
    for (uintptr_t p = top; p < bottom; p += sizeof(void *)) {
        uintptr_t w = *(uintptr_t *)p;
        if (isObj(w)) gcMarkObj(asObj(w));
        else gcMarkObj((void *)w);
    }
}

#ifdef LJ_GC_FULL_CLEANUP
static void gcFinalize(GcLink *o) {
    switch (o->kind) {
    case O_STR: {
        Str *s = (Str *)o;
        if (s->data != s->small) free(s->data);
        break;
    }
    case O_TAB: {
        Table *t = (Table *)o;
        free(t->arr);
        if (t->slots != t->small) free(t->slots);
        break;
    }
    case O_CLO:   break;  // the upvalue-pointer array is inline after Closure
    case O_PRO:   free(((Proto *)o)->upvals); free(((Proto *)o)->consts); free(((Proto *)o)->code);
                  free(((Proto *)o)->lines); free(((Proto *)o)->cols); break;
    case O_CT:    free(((CType *)o)->fields); free(((CType *)o)->sig); break;
    case O_NAT: case O_FFN: case O_CD: case O_UPV: break;
    }
}
#endif

// Disarms a dead cdata's finalizer and queues it.
static void queueFinalizer(GcLink *o) {
    FinNode *node = malloc(sizeof(FinNode));
    if (!node) fail("out of memory");
    node->fin = ((CData *)o)->fin;
    ((CData *)o)->fin = NIL;
    node->target = obj(o);
    node->next = finQueue;
    finQueue = node;
}

void gcDrainFinalizers(void) {
    static bool draining;   // finalizers can allocate and collect
    if (draining) return;
    draining = true;
    while (finQueue) {
        // The node stays linked until its callback returns: a finalizer may
        // allocate, and the queue is a GC root that keeps both the callable and
        // its target alive across that collection.
        FinNode *node = finQueue;
        Value r = NIL;
        call(node->fin, &node->target, 1, &r, 1);
        // A collection during the callback can prepend further finalizers, so
        // unlink this node in place.
        FinNode **link = &finQueue;
        while (*link != node) link = &(*link)->next;
        *link = node->next;
        free(node);
    }
    draining = false;
}

void gcCollect(void) {
    if (!stackBottom) return;   // before gcInit: nothing to do yet

    size_t heapBefore = heapCount;

    size_t want = 16;
    while (want < heapCount * 2) want *= 2;
    if (want > heapSetCap) {
        free(heapSet);
        heapSet = malloc(want * sizeof(GcLink *));
        if (!heapSet) fail("out of memory");
        heapSetCap = want;
    }
    memset(heapSet, 0, heapSetCap * sizeof(GcLink *));
    for (GcLink *o = heapHead; o; o = o->next) heapSetInsert(o);

    for (int i = 0; i < rootCount; i++) gcMark(*roots[i]);
    for (size_t i = 0; i < tempRootCount; i++) gcMarkObj(tempRoots[i]);
    for (int i = 0; i < markHookCount; i++) markHooks[i]();
    for (size_t i = 0; i < stackTop; i++) gcMark(stack[i]);
    for (FinNode *node = finQueue; node; node = node->next) {
        gcMark(node->fin);
        gcMark(node->target);
    }
    markCStack();
    // Structures outside the heap list drop their dead members now, while the
    // mark bits are still valid and before anything is freed.
    for (int i = 0; i < sweepHookCount; i++) sweepHooks[i]();

    // A dead cdata with an armed finalizer stays alive (disarmed and queued)
    // until gcDrainFinalizers runs the callback.
    for (GcLink *o = heapHead; o; o = o->next) {
        if (!o->gcMark && o->kind == O_CD && !isNil(((CData *)o)->fin)) {
            Value fin = ((CData *)o)->fin;
            // The callback runs with this cdata as its argument, so everything
            // it can observe must survive the sweep; marking the header alone
            // would free the ctype out from under it.
            gcMarkObj(o);
            queueFinalizer(o);
            gcMark(fin);
        }
    }

    size_t live = 0;
    // The free lists are rebuilt as tails and spliced in once at the end.
    GcLink *newTail[GC_NCLASS];
    for (int c = 0; c < GC_NCLASS; c++) newTail[c] = NULL;
    GcLink **link = &heapHead;
    while (*link) {
        GcLink *o = *link;
        if (o->gcMark) {
            o->gcMark = 0;
            live++;
            link = &o->next;
            continue;
        }
        *link = o->next;
        heapCount--;
        switch (o->kind) {
        case O_TAB: {
            Table *table = (Table *)o;
            gcSideFree((size_t)table->acap * sizeof(Value));
            if (table->slots != table->small) {
                gcSideFree((size_t)table->cap * sizeof(Slot));
                free(table->slots);
            }
            if (table->arr) free(table->arr);
            break;
        }
        case O_STR: {
            Str *s = (Str *)o;
            if (s->data != s->small) { gcSideFree((size_t)s->len + 1); free(s->data); }
            break;
        }
        case O_PRO: {
            Proto *proto = (Proto *)o;
            free(proto->upvals); free(proto->consts); free(proto->code);
            free(proto->lines); free(proto->cols);
            break;
        }
        case O_CT: {
            CType *ctype = (CType *)o;
            free(ctype->fields); free(ctype->sig);
            break;
        }
        default: break;   // O_CLO, O_UPV, O_NAT, O_FFN, O_CD own nothing here
        }
        // Class-sized objects go on their class's free list; only oversized ones
        // are freed.
        if (o->gcClass == GC_DIRECT) free(o);
        else {
            int c = o->gcClass;
            if (newTail[c]) newTail[c]->next = o;
            else gcFree[c] = o;
            o->next = NULL;
            newTail[c] = o;
        }
    }
    gcSideThreshold = gcSideBytes + (1u << 24);

    // The threshold bounds the ratio of garbage to live data, which is what peak
    // memory depends on: a mostly-alive heap collects once it doubles, and a
    // mostly-garbage heap recycles through the arena's free lists in between, so
    // it can go further without doubling the threshold forever.
    enum { CHURN_MULTIPLE = 1 };
    if (live * 4 < heapBefore) {
        gcThreshold = GC_MIN_THRESHOLD * CHURN_MULTIPLE;
    } else {
        size_t keep = live * 2;
        gcThreshold = keep > GC_MIN_THRESHOLD ? keep : GC_MIN_THRESHOLD;
    }
}

void gcInit(void *bottom) {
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

static void (*shutdownFns[16])(void);
static int shutdownFnCount;

void gcAtShutdown(void (*fn)(void)) {
    if (shutdownFnCount == 16) fail("gc: too many shutdown hooks");
    shutdownFns[shutdownFnCount++] = fn;
}

void gcShutdown(void) {
    // No mark-sweep at exit: queue every armed finalizer directly, run them,
    // then free the heap.
    for (GcLink *o = heapHead; o; o = o->next)
        if (o->kind == O_CD && !isNil(((CData *)o)->fin)) queueFinalizer(o);
    gcDrainFinalizers();
    free(heapSet);
    heapSet = NULL;
    heapSetCap = 0;
    for (int i = 0; i < shutdownFnCount; i++) shutdownFns[i]();
#ifdef LJ_GC_FULL_CLEANUP
    // Free every object so a sanitizer run reports no leaks.
    while (heapHead) {
        GcLink *o = heapHead;
        heapHead = o->next;
        gcFinalize(o);
        if (o->gcClass == GC_DIRECT) free(o);
    }
#endif
    while (gcBlocks) {
        GcBlock *block = gcBlocks;
        gcBlocks = block->next;
        free(block);
    }
    gcBump = gcBumpEnd = NULL;
    heapCount = 0;
    rootCount = 0;
    shutdownFnCount = 0;
}
