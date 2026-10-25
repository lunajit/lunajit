// lj — the mark/sweep half of the garbage collector.
//
// Allocation and the C-stack base live in gc.c; gc_internal.h is the private
// interface between them.

#include <setjmp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "error.h"
#include "gc.h"
#include "gc_internal.h"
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

#define MAX_ROOTS 64
#define MAX_TEMP_ROOTS 256

Value *roots[MAX_ROOTS];
int rootCount;

// Objects rooted by raw address for the process lifetime.  The JIT bakes an
// upvalue-resolved FFun's address and boxed Value into machine code, and the
// collector traces neither (a Jit marks only its fallback), so the address is
// all that keeps the object alive.  A plain Value array cannot be used here:
// the pinned object is the FFun itself, and the address may be stale or bogus
// by the time Lua hands it over, so the pin is an object pointer checked
// against the heap list rather than a dereference.
static void **pinned;
static size_t pinnedCount, pinnedCap;

bool gcPinAt(void *addr) {
    if (!addr) return false;
    for (size_t i = 0; i < pinnedCount; i++)
        if (pinned[i] == addr) return true;   // already pinned
    // Pointer comparisons only: gcMarkObj's heap-set check is the same
    // reason.  A foreign or stale address must not crash the VM.
    GcLink *o = heapHead;
    while (o && o != addr) o = o->next;
    if (!o) return false;
    if (pinnedCount == pinnedCap) {
        size_t cap = pinnedCap ? pinnedCap * 2 : 64;
        void **grown = realloc(pinned, cap * sizeof *grown);
        if (!grown) return false;   // compile falls back; never fatal
        pinned = grown;
        pinnedCap = cap;
    }
    pinned[pinnedCount++] = addr;
    return true;
}

void gcRoot(Value *slot) {
    if (rootCount == MAX_ROOTS) fail("gc: too many roots");
    roots[rootCount++] = slot;
}

Obj *tempRoots[MAX_TEMP_ROOTS];
size_t tempRootCount;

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
        // Only slots below `alen` are ever written (tabSet's append path stores
        // at alen+1 and raises the border in the same step), so the tail up to
        // acap holds uninitialized memory and must not be read, let alone
        // marked: gcMark would feed a garbage word to the heap-set probe.
        for (uint32_t i = 0; i < table->alen; i++) gcMark(table->arr[i]);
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
        for (int i = 0; i < cl->proto->numUpvals; i++) gcMarkObj(cl->upvals[i]);
        break;
    }
    case O_PRO: {
        Proto *proto = (Proto *)o;
        for (int i = 0; i <= proto->numConsts; i++) gcMark(proto->consts[i]);
        // The machine code keeps its consts blob and fallback closure alive.
        gcMark(proto->jit);
        gcMark(proto->region);
        gcMark(proto->region2);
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
    for (size_t i = 0; i < pinnedCount; i++) gcMarkObj(pinned[i]);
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
    free(pinned);
    pinned = NULL;
    pinnedCount = pinnedCap = 0;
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
