// lj — stop-the-world mark-sweep collector behind the gc.h interface.
//
// A collection marks from four sets of roots:
//
//   1. registered roots (gcRoot) and mark hooks (gcAtMark) — C globals and
//      module-local structures like the intern table;
//   2. the Lua register stack up to stackTop;
//   3. the pending-finalizer queue;
//   4. the C stack, scanned conservatively: any word that looks like a heap
//      object (or a NaN-boxed Value holding one) keeps that object alive,
//      so C temporaries need no explicit rooting.  This can retain some
//      garbage by accident; it never frees anything live.
//
// The sweep frees every unmarked object.  A dead object with a finalizer is
// queued instead, and gcDrainFinalizers runs the callback later, where Lua
// code may safely execute.  The mark phase recurses; pathologically deep
// structures could overflow the C stack, an accepted limitation of this
// collector (an explicit mark stack is the fix when it matters).

#include <setjmp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "error.h"
#include "gc.h"
#include "interp.h"

typedef struct GcLink {
    // Layout-compatible with OBJ_HEADER (vm/value.h): kind@0, gcMark@1,
    // next@8.  gcClass@2 sits in the padding the header macro leaves
    // unused; it records the object's size class (see the arena below) so
    // the sweep can recycle the object without knowing its concrete type.
    uint8_t kind, gcMark, gcClass;
    struct GcLink *next;
} GcLink;

// Collect once the heap grows past this many objects (or twice the live
// set after the last collection, whichever is larger).
#ifndef GC_MIN_THRESHOLD
#define GC_MIN_THRESHOLD (1 << 18)
#endif

static GcLink *heapHead;
static size_t heapCount, gcThreshold = GC_MIN_THRESHOLD;
static void *stackBottom;

// ---------------------------------------------------------------- arena
//
// The GC heap is a set of malloc'd blocks; gcAlloc bumps through the
// current block instead of calling malloc per object, and dead objects are
// recycled through size-classed free lists, so the sweep never calls free
// for class-sized objects either.  Only requests larger than the biggest
// class still go through malloc/free directly.  Objects never move: Values
// are raw SIGN|QNAN|ptr, and the conservative C-stack scan assumes stable
// addresses.  Blocks are freed wholesale at shutdown (the "arena, no frees
// during a run" design the README describes).

#define GC_NCLASS 7
// The size classes, small-object sizes the VM allocates most (Str, Upval,
// Closure, CType, Table, Proto and the small cdata/fn types).  A request
// rounds up to the next class; a recycled object of a class is always at
// least the size of any request that class serves.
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

// Bump-allocates from the current block, growing the block list when it
// runs out.  Class requests are pre-rounded, so this keeps 16-byte
// alignment (the class sizes are all multiples of 16).
static void *gcBumpAlloc(size_t size) {
    if ((uintptr_t)gcBump + size > (uintptr_t)gcBumpEnd) {
        size_t cap = size > (1 << 20) ? size : (1 << 20);
        GcBlock *b = malloc(sizeof(GcBlock) + cap);
        if (!b) fail("out of memory");
        b->next = gcBlocks;
        b->cap = cap;
        gcBlocks = b;
        gcBump = b->data;
        gcBumpEnd = b->data + cap;
    }
    void *p = gcBump;
    gcBump = (uint8_t *)gcBump + size;
    return p;
}

// ---------------------------------------------------------------- roots

#define MAX_ROOTS 64
static Value *roots[MAX_ROOTS];
static int rootCount;

void gcRoot(Value *slot) {
    if (rootCount == MAX_ROOTS) fail("gc: too many roots");
    roots[rootCount++] = slot;
}

static void (*markHooks[16])(void);
static int markHookCount;

void gcAtMark(void (*fn)(void)) {
    if (markHookCount == 16) fail("gc: too many mark hooks");
    markHooks[markHookCount++] = fn;
}

// ------------------------------------------------------ finalizer queue

typedef struct FinNode { Value fin, target; struct FinNode *next; } FinNode;
static FinNode *finQueue;

// ------------------------------------------------------------- marking

// Heap membership set, built at the start of each collection, so the
// conservative C-stack scan can tell heap objects from lookalike words.
// The buffer persists across collections; it is only reallocated when the
// heap outgrows it, and zeroed per collection.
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
    // heapSetHas only compares pointers; it must run before o is
    // dereferenced, because the conservative scan feeds us garbage words.
    if (!o || !heapSetHas(o) || o->gcMark) return;
    o->gcMark = 1;
    switch (o->kind) {
    case O_STR:
    case O_NAT:
    case O_FFN:
        break;   // nothing further to mark
    case O_TAB: {
        Table *t = (Table *)o;
        if (t->meta) gcMarkObj(t->meta);
        for (uint32_t i = 0; i < t->acap; i++) gcMark(t->arr[i]);
        for (uint32_t i = 0; i < t->cap; i++) {
            gcMark(t->slots[i].key);
            gcMark(t->slots[i].val);
        }
        break;
    }
    case O_CLO: {
        // proto may be NULL: the closure is reachable while still under
        // construction (runImage/natLoad assign it after readProto).
        Closure *cl = (Closure *)o;
        if (!cl->proto) break;
        gcMarkObj(cl->proto);
        gcMark(cl->jit);
        gcMark(cl->region);
        for (int i = 0; i < cl->proto->numUpvals; i++) gcMarkObj(cl->upvals[i]);
        break;
    }
    case O_PRO: {
        Proto *pr = (Proto *)o;
        for (int i = 0; i <= pr->numConsts; i++) gcMark(pr->consts[i]);
        // The shared hot-compilation state: the machine code keeps its
        // consts blob and fallback closure alive through these.
        gcMark(pr->jit);
        gcMark(pr->region);
        break;
    }
    case O_UPV: {
        Upval *u = (Upval *)o;
        if (u->slot == &u->closed) gcMark(u->closed);
        else if (u->next) gcMarkObj(u->next);   // keep the open list whole
        break;
    }
    case O_CT: {
        CType *ct = (CType *)o;
        if (ct->base) gcMarkObj((void *)ct->base);
        for (int i = 0; ct->fields && i < ct->nfields; i++) gcMarkObj((void *)ct->fields[i].type);
        break;
    }
    case O_CD: {
        CData *c = (CData *)o;
        gcMarkObj((void *)c->ct);
        gcMark(c->fin);
        // A JIT-compiled function holds its fallback closure as a raw Value.
        if (jitType && c->ct == jitType) gcMark(((Jit *)c->data)->fallback);
        break;
    }
    }
}

void gcMark(Value v) { if (isObj(v)) gcMarkObj(asObj(v)); }

// Scans the C stack conservatively.  setjmp spills the registers first, so
// every live C temporary is somewhere in the scanned range.  no_sanitize:
// the scan reads straight across other frames' redzones by design.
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

// ---------------------------------------------------------- finalizers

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
    case O_CLO:   break;  // upvalue-pointer array is inline after Closure
    case O_PRO:   free(((Proto *)o)->upvals); free(((Proto *)o)->consts); free(((Proto *)o)->code);
                  free(((Proto *)o)->lines); free(((Proto *)o)->cols); break;
    case O_CT:    free(((CType *)o)->fields); free(((CType *)o)->sig); break;
    case O_NAT: case O_FFN: case O_CD: case O_UPV: break;
    }
}

// Disarms a dead cdata's finalizer and queues it; the sweep keeps the
// object marked until the drain runs.
static void queueFinalizer(GcLink *o) {
    FinNode *n = malloc(sizeof(FinNode));
    if (!n) fail("out of memory");
    n->fin = ((CData *)o)->fin;
    ((CData *)o)->fin = NIL;
    n->target = obj(o);
    n->next = finQueue;
    finQueue = n;
}

void gcDrainFinalizers(void) {
    static bool draining;   // finalizers can allocate and collect
    if (draining) return;
    draining = true;
    while (finQueue) {
        // Keep this node linked until its callback returns. A finalizer is
        // allowed to allocate, which can run gcCollect recursively; the
        // queue is a GC root, so this keeps both the callable and its target
        // alive across that collection. Popping first leaves them reachable
        // only through C temporaries, which is not a sound rooting strategy.
        FinNode *n = finQueue;
        Value r = NIL;
        call(n->fin, &n->target, 1, &r, 1);
        // A collection during the callback can prepend further finalizers.
        // Unlink this node in place rather than restoring finQueue from
        // n->next and accidentally dropping those new queue entries.
        FinNode **link = &finQueue;
        while (*link != n) link = &(*link)->next;
        *link = n->next;
        free(n);
    }
    draining = false;
}

// ------------------------------------------------------------ collect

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
    for (int i = 0; i < markHookCount; i++) markHooks[i]();
    for (size_t i = 0; i < stackTop; i++) gcMark(stack[i]);
    for (FinNode *n = finQueue; n; n = n->next) { gcMark(n->fin); gcMark(n->target); }
    markCStack();

    // A dead cdata with an armed finalizer stays alive (disarmed and
    // queued) until gcDrainFinalizers runs the callback. Queueing is a
    // separate pass before the sweep, and the callback is marked as well:
    // it is reachable only through the dead cdata, so the same collection
    // would otherwise free it — in any heap-list order.
    for (GcLink *o = heapHead; o; o = o->next) {
        if (!o->gcMark && o->kind == O_CD && !isNil(((CData *)o)->fin)) {
            Value fin = ((CData *)o)->fin;
            // The finalizer will run with this cdata as its argument, so
            // keep everything the callback can observe alive through the
            // sweep: the ctype (valueToPtr reads c->ct), the callable,
            // and any jit fallback.  Marking the header alone frees the
            // ctype out from under the pending callback.
            gcMarkObj(o);
            queueFinalizer(o);
            gcMark(fin);
        }
    }

    size_t live = 0;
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
        gcFinalize(o);
        // Recycle class-sized objects on their class's free list (their
        // sub-buffers are already gone); only oversized objects are freed.
        if (o->gcClass == GC_DIRECT) free(o);
        else { o->next = gcFree[o->gcClass]; gcFree[o->gcClass] = o; }
    }
    // Adapt the threshold: a collection that found most of the heap dead is
    // a churn workload (allocate-and-discard), where the arena's free lists
    // recycle anyway — collect less often so the full-heap walk is paid in
    // bulk instead of on a tiny live set.  Otherwise keep the live set
    // bounded: collect when the heap doubles the live set (or the floor).
    if (live * 4 < heapBefore) gcThreshold = heapBefore * 2;
    else gcThreshold = live * 2 > GC_MIN_THRESHOLD ? live * 2 : GC_MIN_THRESHOLD;
}

// -------------------------------------------------------- allocation

#if defined(__GLIBC__)
extern void *__libc_stack_end;   // base of the main thread's stack
#endif

void gcInit(void *bottom) {
    // `bottom` is a live word in main's frame, so it bounds the portion of
    // the downward-growing stack that can contain VM temporaries.  Scanning
    // all the way to __libc_stack_end also walks unused stack pages on glibc,
    // which makes allocation-heavy programs spend substantial time in GC.
    // The ordinary C root scan remains conservative within the live range.
    stackBottom = bottom;
}

void *gcAlloc(size_t size, uint8_t kind) {
    if (heapCount >= gcThreshold) gcCollect();
    // A recycled object of the right class when one is free, else a bump
    // from the arena (class requests) or a bare malloc (oversized).  The
    // constructors initialize every field, so recycling is safe; only the
    // mark bit needs clearing, as with a fresh allocation.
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

// ------------------------------------------------------------ shutdown

static void (*shutdownFns[16])(void);
static int shutdownFnCount;

void gcAtShutdown(void (*fn)(void)) {
    if (shutdownFnCount == 16) fail("gc: too many shutdown hooks");
    shutdownFns[shutdownFnCount++] = fn;
}

// Full per-object cleanup at shutdown (gcFinalize + freeing the oversized
// objects): only needed under a sanitizer, where leaked memory is reported.
// Otherwise the OS reclaims the process's memory at exit, and the
// per-object work would cost a full heap walk for no observable effect.
#if defined(__SANITIZE_ADDRESS__)
#define LJ_GC_FULL_CLEANUP 1
#elif defined(__clang__) && defined(__has_feature)
#if __has_feature(address_sanitizer)
#define LJ_GC_FULL_CLEANUP 1
#endif
#endif

void gcShutdown(void) {
    // No mark-sweep at exit: everything dies, so the collector's liveness
    // distinction is moot.  Queue every armed finalizer directly (the
    // sweep would otherwise remove the dead cdata before this walk), run
    // them, then free the heap.
    for (GcLink *o = heapHead; o; o = o->next)
        if (o->kind == O_CD && !isNil(((CData *)o)->fin)) queueFinalizer(o);
    gcDrainFinalizers();
    free(heapSet);
    heapSet = NULL;
    heapSetCap = 0;
    for (int i = 0; i < shutdownFnCount; i++) shutdownFns[i]();
#ifdef LJ_GC_FULL_CLEANUP
    // Free every object so a sanitizer run reports no leaks.  The arena
    // blocks are freed below either way (single mallocs; the free lists
    // live inside them).
    while (heapHead) {
        GcLink *o = heapHead;
        heapHead = o->next;
        gcFinalize(o);
        if (o->gcClass == GC_DIRECT) free(o);
    }
#endif
    while (gcBlocks) {
        GcBlock *b = gcBlocks;
        gcBlocks = b->next;
        free(b);
    }
    gcBump = gcBumpEnd = NULL;
    heapCount = 0;
    rootCount = 0;
    shutdownFnCount = 0;
}
