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
#if defined(LJ_GC_AUDIT)
#include <stdlib.h>
#endif
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "error.h"
#include "gc.h"
#include "interp.h"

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


typedef struct GcLink {
    // Layout-compatible with OBJ_HEADER (vm/value.h): kind@0, gcMark@1,
    // next@8.  gcClass sits in the header padding and records the object's size
    // class (see the arena below), so the sweep can recycle it without knowing
    // its concrete type.
    //
    // It is at offset 3, NOT 2.  Offset 2 is claimed by Table.flags (see the
    // struct comment in value.h) and newTable writes it -- `t->flags = 0` -- so
    // a class byte there was zeroed by every table constructor.  The sweep then
    // read class 0 for a 128-byte table, pushed it onto the 32-byte free list,
    // and every later table allocation missed and extended the arena instead of
    // recycling: a workload allocating tables grew without bound and the
    // benchmark suite hit "not enough memory".  Offset 3 is padding in Table
    // (flags@2, pad@3, and `pad` is never written) and unused elsewhere.
    uint8_t kind, gcMark, pad2, gcClass;
    struct GcLink *next;
} GcLink;

// Collect once the heap grows past this many objects (or the live-set multiple
// the adaptation below picks, whichever is larger).  The floor is a latency
// knob, not a correctness one: a collection costs a full heap walk, so a low
// floor trades RSS for time spent walking heaps that are mostly garbage.  The
// value here is set from measurement — at 1<<17 a closure/allocation-heavy
// benchmark runs at the speed it did when the collector never ran in its
// lifetime, while a string-churn workload peaks at ~33 MB instead of 157 MB
// (LuaJIT: 6.5 MB, PUC Lua: 6.4 MB).  Dropping it to 1<<14 halves that memory
// again and costs ~1.7x on the same benchmark.
#ifndef GC_MIN_THRESHOLD
#define GC_MIN_THRESHOLD (1 << 16)
#endif

static GcLink *heapHead;
size_t heapCount, gcThreshold = GC_MIN_THRESHOLD;
static void *stackBottom;

// Side-buffer accounting (see gc.h).
size_t gcSideBytes, gcSideThreshold = (1u << 25);
// Note the bytes; do NOT collect here.  A side buffer is allocated by its
// object's constructor, which calls this before the pointer field that owns the
// buffer is set -- collecting inside the constructor walks an object whose
// fields are still NULL.  The budget is checked in gcReserve instead, which
// runs before a new object exists and the heap is consistent.
void gcSideAlloc(size_t bytes) { gcSideBytes += bytes; }
void gcSideFree(size_t bytes) {
    if (gcSideBytes > bytes) gcSideBytes -= bytes; else gcSideBytes = 0;
}
void gcSideRealloc(size_t oldBytes, size_t newBytes) {
    if (newBytes > oldBytes) gcSideAlloc(newBytes - oldBytes);
    else gcSideFree(oldBytes - newBytes);
}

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

// Objects a C constructor is still building (see gc.h).  A stack, because the
// constructors nest: reading a chunk's bytecode builds a Proto for every
// nested function inside the one that contains it.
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

// Object slots a live C frame points at directly.  The frame cannot be walked
// (it is a C stack frame with locals the compiler is free to keep in
// registers), so the frame registers the address of its own local and the
// collector reads it: gcMarkSlotRoot(&open) keeps whatever `open` currently
// holds alive for as long as the frame runs, and openSlotRoot(&open) ends it.
#define MAX_SLOT_ROOTS 64
static Obj **slotRoots[MAX_SLOT_ROOTS];
static size_t slotRootCount;

// Not a stack: run() frames are entered and left in order, but a longjmp can
// skip the exits, so openSlotRoot searches from the top and a frame that is
// gone can never be left behind in the middle of the list.
void gcMarkSlotRoot(Obj **slot) {
    for (size_t i = 0; i < slotRootCount; i++)
        if (slotRoots[i] == slot) return;   // a frame re-registering its local
    if (slotRootCount == MAX_SLOT_ROOTS) fail("gc: too many slot roots");
    slotRoots[slotRootCount++] = slot;
}

size_t gcSlotRootDepth(void) { return slotRootCount; }
void gcSlotRootSetDepth(size_t depth) { if (depth <= slotRootCount) slotRootCount = depth; }

void gcOpenSlotRoot(Obj **slot) {
    for (size_t i = slotRootCount; i > 0; i--) {
        if (slotRoots[i - 1] == slot) {
            for (size_t j = i; j < slotRootCount; j++) slotRoots[j - 1] = slotRoots[j];
            slotRootCount--;
            return;
        }
    }
}

static void (*markHooks[16])(void);
static int markHookCount;

void gcAtMark(void (*fn)(void)) {
    if (markHookCount == 16) fail("gc: too many mark hooks");
    markHooks[markHookCount++] = fn;
}

// Hooks that run between marking and freeing.  A structure that holds objects
// outside the heap list — the string intern table — uses this to drop the
// members marking has shown to be dead, before the sweep frees their memory:
// an entry left in place would make the next allocation return a pointer to a
// freed object, and reading it during the sweep would read freed bytes.
static void (*sweepHooks[8])(void);
static int sweepHookCount;

void gcAtSweep(void (*fn)(void)) {
    if (sweepHookCount == 8) fail("gc: too many sweep hooks");
    sweepHooks[sweepHookCount++] = fn;
}

// ------------------------------------------------------ finalizer queue

typedef struct FinNode { Value fin, target; struct FinNode *next; } FinNode;
static FinNode *finQueue;

// ------------------------------------------------------------- marking

// Heap membership set, built at the start of each collection, so the
// conservative C-stack scan can tell heap objects from lookalike words.  The
// buffer persists across collections; it is only reallocated when the heap
// outgrows it, and zeroed per collection.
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
    case O_CLO:   break;  // upvalue-pointer array is inline after Closure
    case O_PRO:   free(((Proto *)o)->upvals); free(((Proto *)o)->consts); free(((Proto *)o)->code);
                  free(((Proto *)o)->lines); free(((Proto *)o)->cols); break;
    case O_CT:    free(((CType *)o)->fields); free(((CType *)o)->sig); break;
    case O_NAT: case O_FFN: case O_CD: case O_UPV: break;
    }
}
#endif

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
    for (size_t i = 0; i < tempRootCount; i++) gcMarkObj(tempRoots[i]);
    for (size_t i = 0; i < slotRootCount; i++) gcMarkObj(*slotRoots[i]);
    for (int i = 0; i < markHookCount; i++) markHooks[i]();
    for (size_t i = 0; i < stackTop; i++) gcMark(stack[i]);
    for (FinNode *n = finQueue; n; n = n->next) { gcMark(n->fin); gcMark(n->target); }
    markCStack();
    // Structures outside the heap list drop their dead members now, while the
    // mark bits are still valid and before anything is freed.
    for (int i = 0; i < sweepHookCount; i++) sweepHooks[i]();

#if defined(LJ_GC_AUDIT)
    // Debugging aid (LJ_GC_AUDIT=1, sanitizer builds): a proto that was
    // collected while a live closure still names it is a use-after-free that
    // otherwise only shows up as a wild read much later.  Every closure that
    // survives the sweep must still reach a proto that survives it too.
    for (GcLink *o = heapHead; o; o = o->next) {
        if (o->kind != O_CLO || !o->gcMark) continue;
        Proto *pr = ((Closure *)o)->proto;
        if (!pr) continue;
        if (pr->gcMark) continue;
        fprintf(stderr, "GC AUDIT: live closure %p names unmarked proto %p (nops=%u, code=%p)\n",
                (void *)o, (void *)pr, pr->numOps, (void *)pr->code);
        abort();
    }
#endif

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
    // The free lists are rebuilt as tails and spliced in once at the end: the
    // per-object prepend this replaces wrote a global on every dead object, and
    // that store is pure overhead in a loop whose whole job is walking memory
    // the sweep is already touching.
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
        // Inlined gcFinalize: most objects own no side buffer at all (Closures
        // keep their upvalue pointer array inline, Upvals and natives own
        // nothing), and for those the call plus its switch was the entire cost
        // of freeing them.  The sweep is 40% of a collection on an
        // allocation-heavy benchmark, so this path is worth keeping flat.
        switch (o->kind) {
        case O_TAB: {
            Table *t = (Table *)o;
            gcSideFree((size_t)t->acap * sizeof(Value));
            if (t->slots != t->small) { gcSideFree((size_t)t->cap * sizeof(Slot)); free(t->slots); }
            if (t->arr) free(t->arr);
            break;
        }
        case O_STR: {
            Str *st = (Str *)o;
            if (st->data != st->small) { gcSideFree((size_t)st->len + 1); free(st->data); }
            break;
        }
        case O_PRO: {
            Proto *pr = (Proto *)o;
            free(pr->upvals); free(pr->consts); free(pr->code);
            free(pr->lines); free(pr->cols);
            break;
        }
        case O_CT: {
            CType *ct = (CType *)o;
            free(ct->fields); free(ct->sig);
            break;
        }
        default: break;   // O_CLO, O_UPV, O_NAT, O_FFN, O_CD own nothing here
        }
        // Recycle class-sized objects on their class's free list (their
        // sub-buffers are already gone); only oversized objects are freed.
        if (o->gcClass == GC_DIRECT) free(o);
        else {
            int c = o->gcClass;
            if (newTail[c]) newTail[c]->next = o;
            else gcFree[c] = o;
            o->next = NULL;
            newTail[c] = o;
        }
    }
    // The byte budget: enough room for another run's buffers, never below the
    // floor, so a workload whose buffers are most of its allocation collects on
    // them and one with a single large buffer does not thrash.
    gcSideThreshold = gcSideBytes + (1u << 24);

    // Adapt the threshold: how much garbage to tolerate before collecting.
    //
    // A collection costs a full heap walk, so the threshold is a latency knob,
    // and collecting at a fixed object count makes a workload with a small live
    // set pay for a walk over a heap that is almost entirely garbage.  The rule
    // below bounds the *ratio* of garbage to live data instead, which is what
    // peak memory actually depends on:
    //
    //   * a mostly-alive heap collects once it doubles, so residency tracks the
    //     live set;
    //   * a mostly-garbage heap recycles through the arena's size-class free
    //     lists in between, so holding garbage is cheap and it can go further —
    //     bounded by CHURN_MULTIPLE, or a workload that allocates thousands of
    //     objects per iteration would double the threshold forever and never
    //     settle.
    //
    // GC_MIN_THRESHOLD is the floor, so a program with a handful of live
    // objects does not collect on every allocation.
    //
    // The multiplier is the one real dial on residency for a mostly-garbage
    // heap, and it was set by measurement.  A workload that allocates heavily
    // and keeps almost nothing -- a loop building and dropping closures, or one
    // building and dropping strings -- lands in the churn branch with a live set
    // in the low thousands, so this cap alone decides how much garbage is held.
    //
    // Small is better on both axes, which is not the usual tradeoff and was not
    // obvious: at 6 the string-churn workload holds 54 MB and runs in 0.29 s,
    // and at 1 it holds 11.7 MB and runs in 0.20 s.  Holding less garbage wins
    // on time as well as memory because a collection's cost is a walk of the
    // whole heap, so fewer dead objects per walk more than pays for the extra
    // walks -- and the smaller heap stays in cache, which is where most of the
    // speedup comes from.  This makes the long-standing comment that a low
    // multiplier costs time wrong for this collector; that was measured when
    // the threshold question was framed differently.
    //
    // The one workload that preferred a large cap was `closures` (7.4 ms at 6,
    // 11.0 ms at 1, stable across runs).  It is the exception because it
    // allocates ~300k objects and keeps ~2.6k, so at a low cap it collects
    // three times instead of once and pays the per-collection fixed costs three
    // times.  Every other benchmark is flat across the whole range, and 11.0 ms
    // still beats LuaJIT's 9.1 ms by less than the memory win is worth: 42 MB
    // back on a workload that is the explicit memory goal.
    //
    // The curve was checked at 1, 2, 3, 4, 6, 8, 16 and 32; residency tracks
    // the cap and time is flat below 3, so nothing above 2 is ever worth the
    // memory.
    enum { CHURN_MULTIPLE = 1 };
    size_t churnCap = GC_MIN_THRESHOLD * CHURN_MULTIPLE;
    if (live * 4 < heapBefore) {
        gcThreshold = churnCap;
    } else {
        size_t keep = live * 2;
        gcThreshold = keep > GC_MIN_THRESHOLD ? keep : GC_MIN_THRESHOLD;
    }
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
    gcReserve();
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

void *gcAllocZeroed(size_t size, uint8_t kind) {
    // gcAlloc already reserves — it collects before it hands out memory, which
    // is the property the constructors rely on — so calling gcReserve here as
    // well was a second threshold test on every object of these kinds.
    void *p = gcAlloc(size, kind);
    // From the first byte past the header: the header carries the heap link
    // and the mark bit, which gcAlloc has just written and the collector will
    // read on the way back out.  These bytes are load-bearing, not a sanitizer
    // courtesy: several constructors leave fields for the collector to read as
    // nil before they get round to storing them.
    memset((uint8_t *)p + sizeof(Obj), 0, size - sizeof(Obj));
    return p;
}

// ------------------------------------------------------------ shutdown

static void (*shutdownFns[16])(void);
static int shutdownFnCount;

void gcAtShutdown(void (*fn)(void)) {
    if (shutdownFnCount == 16) fail("gc: too many shutdown hooks");
    shutdownFns[shutdownFnCount++] = fn;
}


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
