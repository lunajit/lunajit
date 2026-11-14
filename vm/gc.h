// lj — garbage collector interface.
//
// A generational, non-moving mark/sweep collector.  Pages are 64 KiB, aligned,
// one size class each (16..256 bytes); larger objects are malloc'd and tracked
// in an address-sorted array.  Objects never move: Values are raw pointer bits
// and the conservative C-stack scan assumes stable addresses.
//
// Sticky marks: `mark == gcEpoch` means marked/old, 0 means young.  A major GC
// flips the epoch (1<->2), marks everything and queues every page for a lazy
// sweep; a minor keeps the epoch, marks from the roots plus the remembered set
// and queues only pages holding young objects.
//
// Stable API (phase 2/4 may code against these names and signatures):
//
//   void gcMarkValue(Value v);
//   void gcMarkObj(void *o);
//   void gcBarrier(GCHead *parent, Value child);

// The object just acquired a malloc'd side buffer; its page then needs the
// normal per-slot sweep (no wholesale dead-page recycle).
void gcSideOwnerAdd(void *obj);
//   void *gcAlloc(size_t size, uint8_t kind);
//   void *gcAllocZeroed(size_t size, uint8_t kind);
//
// The interpreter contributes its precise roots through exactly one function,
// `void interpMarkRoots(void)` (vm/interp.c); gc.c calls it.  Everything else
// that is precise (globals, interned constants, native tables) is registered
// here with gcRoot/gcAtMark and marked by gc.c.  C temporaries need no rooting:
// the C stack is scanned conservatively, registers included via setjmp.  A C
// local that holds an object only through an interior pointer into a malloc'd
// side buffer (a compiled image string's bytes) is the one case the page-wise
// scan cannot resolve, so the few readers keep a volatile tagged reference
// live across the read (vm/vm.c runImage, vm/load.c readImageSafe).
//
// Automatic trigger: a minor when gcDebt exceeds max(8 MiB, live/4), a major
// when the retained set has doubled since the last major.  8 MiB measured
// fastest on gc/churn: 1 MiB collected ten times as often for no gain, and 16 MiB
// raised the footprint enough to lose locality.

#pragma once

#include <stddef.h>

#include "value.h"

// Records the base of the C stack for the conservative scan.  Call first in
// main, with the address of a local.
void gcInit(void *bottom);

// Allocate a GC-managed object of `kind` (O_STR..O_CDV).  May collect first;
// recycled memory is not cleared, so the constructor sets every field the
// collector traverses before the next allocation (gcAllocZeroed zeroes all but
// the header).
void *gcAlloc(size_t size, uint8_t kind);
void *gcAllocZeroed(size_t size, uint8_t kind);

// Force a major collection.  The automatic policy calls this internally for a
// major and uses a minor otherwise.
void gcCollect(void);

// Live bytes (object slots plus side buffers), in KiB from Lua.
size_t gcTotalBytes(void);

// Side buffers: a table's array or hash part, a long string's bytes.  They are
// malloc'd by their constructors rather than by gcAlloc, so they are counted
// here; the next allocation triggers the collection.
extern size_t gcDebt, gcSideBytes;
static inline void gcSideAlloc(size_t bytes) { gcSideBytes += bytes; gcDebt += bytes; }
static inline void gcSideFree(size_t bytes) {
    if (gcSideBytes > bytes) gcSideBytes -= bytes; else gcSideBytes = 0;
}
static inline void gcSideRealloc(size_t oldBytes, size_t newBytes) {
    if (newBytes > oldBytes) gcSideAlloc(newBytes - oldBytes);
    else gcSideFree(oldBytes - newBytes);
}

// The current sticky epoch.  `mark == gcEpoch` means the object survived the
// last collection (old); a new object has mark 0.
extern uint8_t gcEpoch;

static inline bool gcMarked(const GCHead *o) { return o->mark == gcEpoch; }

// Store into a GC-managed slot owned by `parent`.  The generational barrier
// records an old parent that starts pointing at a young object; every table
// store, closed-upvalue store and cdata finalizer store goes through here.
void gcBarrier(GCHead *parent, Value child);

// The object just acquired a malloc'd side buffer; its page then needs the
// normal per-slot sweep (no wholesale dead-page recycle).
void gcSideOwnerAdd(void *obj);
static inline void gcSet(GCHead *parent, Value *slot, Value v) {
    *slot = v;
    // Most stores are into young objects, which the next minor marks anyway.
    if (isObj(v) && __builtin_expect(parent->mark == gcEpoch, 0))
        gcBarrier(parent, v);
}

// Marks for the current collection.  gcMarkObj accepts an object start or any
// interior pointer (the conservative scan hands it raw words); pointers that
// do not address a live slot are ignored.
void gcMarkValue(Value v);
void gcMarkObj(void *o);

// Registers a C-side slot as a permanent root.
void gcRoot(Value *slot);

// Mark-phase callback for module-local structures that are not reachable from
// a registered root (the cdata scalar cache).  Runs on every collection.
void gcAtMark(void (*fn)(void));

// Sweep-phase callback, after marking and before any slot is freed.  The string
// intern table drops entries marking did not reach here.
void gcAtSweep(void (*fn)(void));

// Finalizer support: ffi.gc arms/disarms an entry in the collector's dense
// cdata-finalizer list, so a collection with no armed finalizers scans nothing.
void gcFinalizerArm(CData *c, bool armed);

// Runs every queued finalizer under a protected call, ignoring errors.  Called
// when a frame returns to an empty stack and during gcShutdown.
void gcDrainFinalizers(void);

// Collects, runs all remaining finalizers (including of reachable objects — the
// process is exiting), and frees the heap.  Call once at process exit.
void gcShutdown(void);

// Registers a cleanup callback run by gcShutdown, for module-local buffers that
// live outside the GC heap (e.g. the string intern table).
void gcAtShutdown(void (*fn)(void));

// The interpreter's precise roots.  Defined in vm/interp.c so phase 2 can
// replace the frame/stack walk without touching gc.c.
void interpMarkRoots(void);
