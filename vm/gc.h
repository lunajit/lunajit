// lj — garbage collector interface.
//
// Stop-the-world mark-sweep with deferred finalizers.  Marks from
// registered roots (gcRoot), mark hooks (gcAtMark), the Lua stack, the
// finalizer queue, and — conservatively — the C stack, so C temporaries
// need no rooting.  All GC-managed allocations go through gcAlloc; gcSet
// is the write-barrier site, kept as a hook for a future incremental
// collector.

#pragma once

#include "value.h"

// Records the base of the C stack for conservative scanning.
// Call first in main, with the address of a local.
void gcInit(void *stackBottom);

// Allocates a GC-managed object.  May collect.  Recycled memory is not
// cleared, so the constructor must set every field the collector traverses.
void *gcAlloc(size_t size, uint8_t kind);

// Runs the pending collection, if any, without allocating.  Call it before a
// constructor that allocates more than once: gcAlloc hands out recycled
// memory, so a collection landing in the window where a new object is already
// on the heap but only partly initialized would follow the previous object's
// stale pointers out of it.  Inline, because it sits on every allocation.
extern size_t heapCount, gcThreshold;
void gcCollect(void);
// Side buffers: a table's array or hash slots, a long string's bytes.  These
// are malloc'd by their constructors rather than by gcAlloc, so the object
// count alone does not see them -- and a workload that allocates few objects
// but large buffers then never collects while its RSS grows without bound.  The
// tables benchmark is exactly that shape: 20 tables a run, each with an 800 KB
// array, so 16 MB of buffer per run against a threshold that counted 20
// objects.
//
// They get their own byte budget rather than being folded into the object
// count: mixing the two made collections fire on every allocation (a single
// large array outweighed thousands of objects).  The budget is a floor plus the
// number of bytes already allocated, so one big buffer raises it instead of
// re-triggering.
extern size_t gcSideBytes, gcSideThreshold;
void gcSideAlloc(size_t bytes);
void gcSideFree(size_t bytes);
void gcSideRealloc(size_t oldBytes, size_t newBytes);

// The byte budget is checked here rather than where the bytes are counted: a
// side buffer is allocated inside its object's constructor, and collecting
// there would walk an object whose fields are not yet set.  gcReserve runs
// before a new object exists, so the heap is consistent.
static inline void gcReserve(void) {
    if (heapCount >= gcThreshold || gcSideBytes >= gcSideThreshold) gcCollect();
}

// Like gcAlloc, but every byte of the object is zero when it is returned, so
// no collection can follow a stale pointer out of it.  Use this for an object
// whose constructor sets its pointers after further allocations.
void *gcAllocZeroed(size_t size, uint8_t kind);

// Store into a heap slot.  A plain store under mark-sweep; the hook is
// where an incremental/generational collector would put its write barrier.
static inline void gcSet(Value *slot, Value v) { *slot = v; }

// Registers a C-side slot as a permanent root.
void gcRoot(Value *slot);

// A temporary root, for an object a C constructor is still building: between
// the first gcAlloc and the last field assignment there may be further
// allocations, and a collection in that window has no other way to know the
// object is alive.  The conservative C stack scan is not a substitute — the
// pointer may not be in a register or a stack slot the scan can see, and a
// freed constructor argument is silent memory corruption.
//
// gcPushRoot is a stack: push after the object exists, pop when it is fully
// reachable (or stored in a slot the collector already knows about).
void gcPushRoot(void *obj);
void gcPopRoot(void);

// The number of live temporary roots, for a function that has to put the
// stack back the way it found it (bytecode reading does, because a malformed
// image makes it unwind).
size_t gcRootDepth(void);
void gcRootSetDepth(size_t depth);

// A long-lived C frame that owns an object list of its own (the interpreter's
// per-frame open-upvalue list) registers the address of its local and the
// collector reads it on every collection, so the list stays alive while the
// frame runs.  The frame must end it before returning; gcOpenSlotRoot is safe
// to call for a registration that an unwinding error already dropped.
void gcMarkSlotRoot(Obj **slot);
void gcOpenSlotRoot(Obj **slot);

// The number of live slot roots, and a setter to put it back.  A frame that
// registers its local and then leaves through an error never reaches its
// gcOpenSlotRoot, so the next frame reusing that stack address registers a
// second entry; the collector would then read the old address, which now holds
// whatever the new frame put there.  run() restores the depth on every exit.
size_t gcSlotRootDepth(void);
void gcSlotRootSetDepth(size_t depth);

// Registers a mark-phase callback for module-local structures (e.g. the
// string intern table).  Hooks run on every collection and must mark
// everything the module keeps alive, with gcMark / gcMarkObj.
void gcAtMark(void (*fn)(void));

// Registers a sweep-phase callback.  It runs after marking and before the
// sweep frees anything, so a structure that holds objects outside the heap
// list (the string intern table) can drop the members that marking has shown
// to be dead.  An entry left in place would be a dangling pointer.
void gcAtSweep(void (*fn)(void));
void gcMark(Value v);
void gcMarkObj(void *p);

// Runs one full mark-sweep pass, queueing finalizers of dead objects.
void gcCollect(void);

// Runs every queued finalizer.  Called when a frame returns to an empty
// stack and during gcShutdown.
void gcDrainFinalizers(void);

// Collects, runs all remaining finalizers (including of reachable objects —
// the process is exiting), and frees the heap.  Call once at process exit.
void gcShutdown(void);

// Registers a cleanup callback run by gcShutdown, for module-local buffers
// that live outside the GC heap (e.g. the string intern table).
void gcAtShutdown(void (*fn)(void));
