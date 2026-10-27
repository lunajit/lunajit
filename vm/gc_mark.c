// lj — the mark/sweep half of the garbage collector.
//
// Allocation and the block layout live in gc.c; gc_internal.h is the private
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
// against the heap rather than a dereference.
static void **pinned;
static size_t pinnedCount, pinnedCap;

bool gcIsHeapObject(const void *p) {
    uintptr_t a = (uintptr_t)p;
    if (a & 15) return false;
    GcBlock *block = gcBlockOf(a);
    if (block) return gcSlotSet(block, p);
    // Oversized objects are malloc'd outside the arena.  There are few, and
    // this test runs only when the JIT pins an address.
    for (size_t i = 0; i < gcDirectCount; i++)
        if (gcDirect[i] == (GcLink *)p) return true;
    return false;
}

bool gcPinAt(void *addr) {
    if (!addr) return false;
    for (size_t i = 0; i < pinnedCount; i++)
        if (pinned[i] == addr) return true;   // already pinned
    // Pointer comparisons only: gcIsHeapObject's block test is the same reason.
    // A foreign or stale address must not crash the VM.
    if (!gcIsHeapObject(addr)) return false;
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

// Oversized objects live outside the block bitmap, so membership probes this
// hash set, built at the start of each collection.  `directSetMask == 0` means
// there are none, the common case.
//
// False on allocation failure.  The caller must then skip the collection
// entirely: without this set no oversized object could be recognised, so live
// long strings and big cdata would look unreachable.  Failing here, before any
// mark bit is touched, leaves the heap exactly as the last sweep left it.
static GcLink **directSet;
static size_t directSetAlloc, directSetMask;

static bool directSetBuild(void) {
    if (!gcDirectCount) { directSetMask = 0; return true; }
    size_t want = 64;
    while (want < gcDirectCount * 2) want *= 2;
    if (want > directSetAlloc) {
        GcLink **grown = realloc(directSet, want * sizeof *grown);
        if (!grown) return false;
        directSet = grown;
        directSetAlloc = want;
    }
    memset(directSet, 0, want * sizeof *directSet);
    directSetMask = want - 1;
    for (size_t j = 0; j < gcDirectCount; j++) {
        GcLink *o = gcDirect[j];
        size_t i = ((uintptr_t)o >> 4) & directSetMask;
        while (directSet[i]) i = (i + 1) & directSetMask;
        directSet[i] = o;
    }
    return true;
}

static bool directHas(const void *p) {
    if (!directSetMask) return false;
    size_t i = ((uintptr_t)p >> 4) & directSetMask;
    while (directSet[i]) {
        if (directSet[i] == p) return true;
        i = (i + 1) & directSetMask;
    }
    return false;
}

// The gray worklist: objects whose mark bit is set but whose children have not
// been scanned.  Marking used to recurse through children, so a table chain
// built by an ordinary cache (a normal linked structure, ~100k nodes) ran the
// collector off the C stack during an allocation, where no Lua error can be
// raised.  With an explicit worklist the walk depth is bounded by the heap, not
// by the C stack.
//
// The inline slots are enough for the common case and, because a chain leaves
// one entry pending at a time, for deep chains too; only wide tables grow it.
#define GRAY_INLINE 1024
static GcLink *grayInline[GRAY_INLINE];
static GcLink **gray = grayInline;
static size_t grayLen, grayCap = GRAY_INLINE;
// Set when the worklist cannot grow.  Marking must still complete (see
// gcMarkDrain): unwinding here would leave a half-marked heap, and the next
// collection's sweep would treat reachable objects as garbage.
static bool grayOverflow;
// Objects marked in this collection.  The fallback scan uses it to tell whether
// a pass over the heap made progress.
static size_t markCount;

static bool grayPush(GcLink *o) {
    if (grayLen < grayCap) {
        gray[grayLen++] = o;
        return true;
    }
    size_t cap = grayCap * 2;
    GcLink **grown = realloc(gray == grayInline ? NULL : gray, cap * sizeof *grown);
    if (!grown) {
        grayOverflow = true;
        return false;
    }
    if (gray == grayInline) memcpy(grown, grayInline, grayLen * sizeof *grown);
    gray = grown;
    grayCap = cap;
    gray[grayLen++] = o;
    return true;
}

void gcMarkObj(void *p) {
    GcLink *o = p;
    // The membership test only compares pointers, and must run before o is
    // dereferenced, because the conservative scan feeds us garbage words.
    if (!o || ((uintptr_t)o & 15)) return;
    GcBlock *block = gcBlockOf((uintptr_t)o);
    if (block) {
        if (!gcSlotSet(block, o)) return;
    } else if (!directHas(o)) {
        return;
    }
    if (o->gcMark) return;
    o->gcMark = 1;
    if (block) block->live++;
    markCount++;
    // Queue the object for its children to be scanned.  A failed grow only
    // loses the queue entry, never the mark: grayOverflow makes gcMarkDrain
    // finish with its allocation-free scan.
    if (!grayPush(o)) grayOverflow = true;
}

// Queues everything an object keeps alive.  Iterative by construction: this
// never calls itself, so a chain or tree of any depth costs one worklist entry
// rather than one C stack frame.
static void markChildren(GcLink *o) {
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
        // `consts` may still be NULL: readProto stores numConsts before it
        // allocates the array, and a truncated image can fail (and therefore
        // collect) in between while the proto is only a temporary root.
        if (proto->consts)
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
    case O_CDV: {
        CDataRef *ref = (CDataRef *)o;
        gcMarkObj((void *)ref->ct);
        gcMark(ref->owner);
        break;
    }
    }
}

// Completes the mark phase.  The worklist covers everything that could be
// queued; if growing it failed, the allocation-free pass below scans the
// already-marked objects, repeatedly, until a pass marks nothing new.  Each
// extra pass therefore marks at least one more object, and marking always
// completes: a longjmp out of a half-marked heap is what makes the *next*
// collection's sweep free reachable objects, so no failure here may unwind.
static void gcMarkDrain(void) {
    for (;;) {
        while (grayLen) markChildren(gray[--grayLen]);
        if (!grayOverflow) return;
        size_t before = markCount;
        // Marked objects are alive, so reading their children is safe; a dead
        // object is not marked and is not visited (its pointers may be stale).
        for (GcBlock *block = gcBlocks; block; block = block->next) {
            for (GcLink *o = block->objects; o; o = o->next) {
                if (!o->gcMark) continue;
                markChildren(o);
                // Drain as we go: the queue entry that failed to push is then
                // reconsidered in this same pass instead of one object per pass.
                while (grayLen) markChildren(gray[--grayLen]);
            }
        }
        for (size_t i = 0; i < gcDirectCount; i++) {
            GcLink *o = gcDirect[i];
            if (!o->gcMark) continue;
            markChildren(o);
            while (grayLen) markChildren(gray[--grayLen]);
        }
        if (markCount == before) return;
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
    // Most words here are stack data and saved registers, not heap pointers.
    // Reject those inline: an unaligned word cannot be an object, and only a
    // word the block bitmap (or the oversized-object set) calls live goes on to
    // the expensive path.
    for (uintptr_t p = top; p < bottom; p += sizeof(void *)) {
        uintptr_t w = *(uintptr_t *)p;
        if (isObj(w)) w = (uintptr_t)asObj((Value)w);
        if (w & 15) continue;
        GcBlock *block = gcBlockOf(w);
        if (block ? gcSlotSet(block, (void *)w) : directHas((void *)w))
            gcMarkObj((void *)w);
    }
}

// Releases the malloc'd memory an object owns.  Returns the number of side
// buffers released, which is what the block's owner count was raised by for a
// table (see gcSideOwnerAdd).
#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline unsigned gcReleaseFields(GcLink *o) {
    switch (o->kind) {
    case O_TAB: {
        Table *table = (Table *)o;
        unsigned buffers = (table->arr != NULL) + (table->slots != table->small);
        gcSideFree((size_t)table->acap * sizeof(Value));
        free(table->arr);
        if (table->slots != table->small) {
            gcSideFree((size_t)table->cap * sizeof(Slot));
            free(table->slots);
        }
        return buffers;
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
    return 0;
}

#ifdef LJ_GC_FULL_CLEANUP
static void gcFinalize(GcLink *o) {
    gcReleaseFields(o);
}
#endif

// Disarms a dead cdata's finalizer and queues it.  False when the queue node
// cannot be allocated: the caller keeps the finalizer armed and the object
// marked, so the next collection retries instead of a longjmp unwinding out of
// a heap whose marking has already begun.
static bool queueFinalizer(GcLink *o) {
    FinNode *node = malloc(sizeof(FinNode));
    if (!node) return false;
    node->fin = ((CData *)o)->fin;
    ((CData *)o)->fin = NIL;
    node->target = obj(o);
    node->next = finQueue;
    finQueue = node;
    return true;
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

// Recycles a block whose objects are all dead, none on a free list, and none
// owning a side buffer: the whole megabyte becomes bump space again without a
// single object header being read.
static void gcReclaimBlock(GcBlock *block) {
    // Its freed slots are just unused extents now: unlinking the class lists
    // and dropping the heads is all the cleanup they need.
    for (int c = 0; c < GC_NCLASS; c++) {
        if (block->freeHead[c]) {
            gcClassUnlink(block, c);
            block->freeHead[c] = NULL;
        }
    }
    block->objects = NULL;
    block->live = block->sideBufs = block->keepWalk = 0;
    memset(block->bits, 0, GC_BLOCK_BITS * sizeof(uint64_t));
    if (block == gcBumpBlock) {
        // The current bump block is the common case for a churning heap.
        gcBump = block->data;
        gcBumpEnd = block->data + GC_BLOCK_CAP;
    } else {
        block->freeNext = gcFreeBlocks;
        gcFreeBlocks = block;
    }
}

// Sweeps one block by object extents.  `live` accumulates the live count;
// `cdataKeep` compacts the cdata array, whose entries are visited here and in
// the oversized-object pass.
static void gcSweepBlock(GcBlock *block, size_t *live, size_t *cdataKeep) {
    if (block->objects && block->live == 0
        && block->sideBufs == 0 && block->keepWalk == 0) {
        gcReclaimBlock(block);
        return;
    }
    // The block's own list is in address order within one contiguous megabyte,
    // so this is a walk a prefetcher can follow: start the next header's fetch
    // as soon as its address is known and the sweep is not one cold miss per
    // object.
    GcLink *o = block->objects;
    GcLink *keep = NULL;
    if (o) __builtin_prefetch(o);
    while (o) {
        GcLink *next = o->next;
        if (next) __builtin_prefetch(next);
        if (o->gcMark) {
            o->gcMark = 0;
            (*live)++;
            o->next = keep;
            keep = o;
            if (o->kind == O_CD) gcCdata[(*cdataKeep)++] = o;
        } else {
            unsigned buffers = gcReleaseFields(o);
            if (buffers) block->sideBufs = block->sideBufs >= buffers
                                         ? block->sideBufs - buffers : 0;
            gcSlotClear(block, o);
            int c = o->gcClass;
            if (!block->freeHead[c]) gcClassLink(block, c);
            o->next = block->freeHead[c];
            block->freeHead[c] = o;
        }
        o = next;
    }
    block->objects = keep;
}

// Live object bytes plus side buffers: what collectgarbage("count") and gcinfo
// report.  Computed from the live lists on demand rather than kept as a running
// counter -- a diagnostic API may be O(live), while a counter would have to be
// updated by every allocation, free and abort path.
//
// A dead object that has not been swept yet is still in its block's list, and
// its memory is still held, so counting it is the honest answer.
size_t gcTotalBytes(void) {
    size_t bytes = gcSideBytes;
    for (GcBlock *block = gcBlocks; block; block = block->next)
        for (GcLink *o = block->objects; o; o = o->next)
            bytes += gcClassSize[o->gcClass];
    for (size_t i = 0; i < gcDirectCount; i++)
        bytes += gcDirectSize[i];
    return bytes;
}

// A collection runs to completion: every failure inside it is handled in place.
// A longjmp out of here would leave mark bits and block live counts from a
// partial walk, and after a nested collection resets those counts the outer
// sweep can free reachable objects (P1-28).
static bool collecting;

void gcCollect(void) {
    // Before gcInit there is nothing to do yet.  The reentrancy guard is a
    // backstop: nothing in the mark or sweep path allocates GC memory, and a
    // nested collection would destroy the outer walk's mark state.
    if (!stackBottom || collecting) return;
    collecting = true;

    size_t heapBefore = heapCount;

    for (GcBlock *block = gcBlocks; block; block = block->next) block->live = 0;
    // Only the oversized objects need a side set: class-sized ones are covered
    // by their block's bitmap, which costs nothing to consult here.
    if (!directSetBuild()) {
        // Out of memory before a single mark bit was touched.  Leave the heap
        // as the last sweep left it; the allocation that triggered this
        // collection will report the failure itself.
        collecting = false;
        return;
    }

    grayLen = 0;
    grayOverflow = false;
    markCount = 0;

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
    gcMarkDrain();

    // A dead cdata with an armed finalizer stays alive (disarmed and queued)
    // until gcDrainFinalizers runs the callback.  Only cdata can carry a
    // finalizer, and the side array lists them all.
    //
    // This pass runs before the sweep hooks: the string intern table drops
    // entries that marking did not reach, and a string reachable only from a
    // finalizer must still be interned after the sweep (P1-32).
    for (size_t i = 0; i < gcCdataCount; i++) {
        GcLink *o = gcCdata[i];
        if (!o->gcMark && !isNil(((CData *)o)->fin)) {
            Value fin = ((CData *)o)->fin;
            // The callback runs with this cdata as its argument, so everything
            // it can observe must survive the sweep; marking the header alone
            // would free the ctype out from under it.
            gcMarkObj(o);
            if (queueFinalizer(o)) gcMark(fin);
        }
    }
    // The finalizer pass marks the callable and everything under it.
    gcMarkDrain();

    // Structures outside the heap drop their dead members now, while the mark
    // bits are still valid and before anything is freed.
    for (int i = 0; i < sweepHookCount; i++) sweepHooks[i]();

    size_t live = 0, cdataKeep = 0;
    for (GcBlock *block = gcBlocks; block; block = block->next)
        gcSweepBlock(block, &live, &cdataKeep);

    // Oversized objects are individually malloc'd and freed.
    size_t directKeep = 0;
    for (size_t i = 0; i < gcDirectCount; i++) {
        GcLink *o = gcDirect[i];
        if (o->gcMark) {
            o->gcMark = 0;
            live++;
            gcDirect[directKeep] = o;
            gcDirectSize[directKeep] = gcDirectSize[i];
            directKeep++;
            if (o->kind == O_CD) gcCdata[cdataKeep++] = o;
            continue;
        }
        gcReleaseFields(o);
        free(o);
    }
    gcDirectCount = directKeep;
    gcCdataCount = cdataKeep;
    heapCount = live;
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
#ifdef LJ_GC_STRESS
    // Back to one collection per allocation (gcReserve tests >=).
    gcThreshold = 0;
    gcSideThreshold = 0;
#endif
    collecting = false;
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
    for (size_t i = 0; i < gcCdataCount; i++) {
        GcLink *o = gcCdata[i];
        if (!isNil(((CData *)o)->fin)) queueFinalizer(o);
    }
    gcDrainFinalizers();
    free(pinned);
    pinned = NULL;
    pinnedCount = pinnedCap = 0;
    free(directSet);
    directSet = NULL;
    directSetAlloc = directSetMask = 0;
    free(gcBlockMap);
    gcBlockMap = NULL;
    gcBlockMapMask = 0;
    gcBlockCache = NULL;
    for (int i = 0; i < shutdownFnCount; i++) shutdownFns[i]();
#ifdef LJ_GC_FULL_CLEANUP
    // Free every allocated object so a sanitizer run reports no leaks.  Slots
    // whose bit is clear are on a free list: their side buffers were released
    // by the sweep that freed them.
    for (GcBlock *block = gcBlocks; block; block = block->next)
        for (GcLink *o = block->objects; o; o = o->next)
            gcFinalize(o);
    for (size_t i = 0; i < gcDirectCount; i++) {
        gcFinalize(gcDirect[i]);
        free(gcDirect[i]);
    }
#endif
    free(gcDirect);
    gcDirect = NULL;
    free(gcDirectSize);
    gcDirectSize = NULL;
    gcDirectCount = gcDirectCap = 0;
    if (gray != grayInline) free(gray);
    gray = grayInline;
    grayLen = 0;
    grayCap = GRAY_INLINE;
    grayOverflow = false;
    free(gcCdata);
    gcCdata = NULL;
    gcCdataCount = gcCdataCap = 0;
    while (gcBlocks) {
        GcBlock *block = gcBlocks;
        gcBlocks = block->next;
        free(block->raw);
    }
    gcBump = gcBumpEnd = NULL;
    gcBumpBlock = gcFreeBlocks = NULL;
    for (int c = 0; c < GC_NCLASS; c++) gcClassBlocks[c] = NULL;
    heapCount = 0;
    rootCount = 0;
    shutdownFnCount = 0;
}
