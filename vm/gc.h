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

// Allocates a zeroed GC-managed object.  May collect.
void *gcAlloc(size_t size, uint8_t kind);

// Store into a heap slot.  A plain store under mark-sweep; the hook is
// where an incremental/generational collector would put its write barrier.
static inline void gcSet(Value *slot, Value v) { *slot = v; }

// Registers a C-side slot as a permanent root.
void gcRoot(Value *slot);

// Registers a mark-phase callback for module-local structures (e.g. the
// string intern table).  Hooks run on every collection and must mark
// everything the module keeps alive, with gcMark / gcMarkObj.
void gcAtMark(void (*fn)(void));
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
