// lj — garbage collector interface.
//
// A stop-the-world mark-sweep collector with deferred finalizers.  Marks from
// registered roots (gcRoot), mark hooks (gcAtMark), the interpreter stack, the
// finalizer queue, and — conservatively — the C stack, so C temporaries need no
// explicit rooting.  gcSet is the write-barrier site, kept as a hook for a
// future incremental collector.

#pragma once

#include "value.h"

// Records the base of the C stack for conservative scanning.  Call first in
// main, with the address of a local.
void gcInit(void *stackBottom);

// Both allocate a GC-managed object and may collect.  Recycled memory is not
// cleared, so the constructor must set every field the collector traverses
// before the next allocation; gcAllocZeroed is for an object whose pointers are
// set after further allocations.
void *gcAlloc(size_t size, uint8_t kind);
void *gcAllocZeroed(size_t size, uint8_t kind);

extern size_t heapCount, gcThreshold;
// Runs the pending collection, if any, without allocating.
void gcCollect(void);

// Side buffers: a table's array or hash slots, a long string's bytes.  These are
// malloc'd by their constructors rather than by gcAlloc, so they get their own
// byte budget, checked in gcReserve below.
extern size_t gcSideBytes, gcSideThreshold;
void gcSideAlloc(size_t bytes);
void gcSideFree(size_t bytes);
void gcSideRealloc(size_t oldBytes, size_t newBytes);

// The budget is checked here rather than where the bytes are counted: a side
// buffer is allocated inside its object's constructor, where collecting would
// walk an object whose fields are not yet set.
static inline void gcReserve(void) {
    if (heapCount >= gcThreshold || gcSideBytes >= gcSideThreshold) gcCollect();
}

// Store into a heap slot: a plain store under mark-sweep, and the place an
// incremental/generational collector would put its write barrier.
static inline void gcSet(Value *slot, Value v) { *slot = v; }

// Registers a C-side slot as a permanent root.
void gcRoot(Value *slot);

// A temporary root for an object a C constructor is still building: the
// conservative C stack scan is not a substitute.  A stack, because the
// constructors nest.
void gcPushRoot(void *obj);
void gcPopRoot(void);

// The number of live temporary roots, for a function that has to put the stack
// back the way it found it (bytecode reading does, because a malformed image
// makes it unwind).
size_t gcRootDepth(void);
void gcRootSetDepth(size_t depth);

// Registers a mark-phase callback for module-local structures (the string intern
// table, the interpreter's open-upvalue lists).  Hooks run on every collection
// and must mark everything the module keeps alive.
void gcAtMark(void (*fn)(void));

// Registers a sweep-phase callback, which runs after marking and before the
// sweep frees anything: a structure that holds objects outside the heap list can
// drop the members marking has shown to be dead, before their memory goes.
void gcAtSweep(void (*fn)(void));

void gcMark(Value v);
void gcMarkObj(void *p);

// Runs every queued finalizer.  Called when a frame returns to an empty stack
// and during gcShutdown.
void gcDrainFinalizers(void);

// Collects, runs all remaining finalizers (including of reachable objects — the
// process is exiting), and frees the heap.  Call once at process exit.
void gcShutdown(void);

// Registers a cleanup callback run by gcShutdown, for module-local buffers that
// live outside the GC heap (e.g. the string intern table).
void gcAtShutdown(void (*fn)(void));
