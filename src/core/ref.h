// References to memory and GC objects, and the rules for write barriers.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/arch.h"
#include "core/def.h"

typedef uint32_t MSize;  // Size of a GC object.
typedef uint64_t GCSize; // Size of all memory.

// -- Memory references --------------------------------------------------------

typedef struct MRef {
	uintptr_t ptr;
} MRef;

#define mref(r, t) ((t *)(void *)(r).ptr)
#define mrefu(r)   ((r).ptr)

#define setmref(r, p)  ((r).ptr = (uintptr_t)(void *)(p))
#define setmrefu(r, u) ((r).ptr = (uintptr_t)(u))
#define setmrefr(r, v) ((r).ptr = (v).ptr)

// -- GC object references -----------------------------------------------------

typedef struct GCRef {
	uintptr_t gcptr;
} GCRef;

// Common header of all collectable objects. Leaves room for 2 more bytes, so use
// these for fields with less than 32 bits.
#define GCHeader \
	GCRef nextgc; \
	uint8_t marked; \
	uint8_t gct

typedef union GCobj GCobj;

#define gcref(r)  ((GCobj *)(r).gcptr)
#define gcrefu(r) ((r).gcptr)

#define setgcref(r, gc) ((r).gcptr = (uintptr_t)&(gc)->gch)
#define setgcrefu(r, u) ((r).gcptr = (uintptr_t)(u))
#define setgcrefnull(r) ((r).gcptr = 0)
#define setgcrefr(r, v) ((r).gcptr = (v).gcptr)

#define gcnext(gc) (gcref((gc)->gch.nextgc))

// IMPORTANT NOTE:
//
// All uses of the setgcref* macros MUST be accompanied with a write barrier.
//
// This is to ensure the integrity of the incremental GC. The invariant
// to preserve is that a black object never points to a white object.
// I.e. never store a white object into a field of a black object.
//
// It's ok to LEAVE OUT the write barrier ONLY in the following cases:
// - The source is not a GC object (NULL).
// - The target is a GC root. I.e. everything in global_State.
// - The target is a lua_State field (threads are never black).
// - The target is a stack slot, see setgcV et al.
// - The target is an open upvalue, i.e. pointing to a stack slot.
// - The target is a newly created object (i.e. marked white). But make
//   sure nothing invokes the GC inbetween.
// - The target and the source are the same object (self-reference).
// - The target already contains the object (e.g. moving elements around).
//
// The most common case is a store to a stack slot. All other cases where
// a barrier has been omitted are annotated with a NOBARRIER comment.
//
// The same logic applies for stores to table slots (array part or hash
// part). ALL uses of lj_tab_set* require a barrier for the stored value
// *and* the stored key, based on the above rules. In practice this means
// a barrier is needed if *either* of the key or value are a GC object.
//
// It's ok to LEAVE OUT the write barrier in the following special cases:
// - The stored value is nil. The key doesn't matter because it's either
//   not resurrected or lj_tab_newkey() will take care of the key barrier.
// - The key doesn't matter if the *previously* stored value is guaranteed
//   to be non-nil (because the key is kept alive in the table).
// - The key doesn't matter if it's guaranteed not to be part of the table,
//   since lj_tab_newkey() takes care of the key barrier. This applies
//   trivially to new tables, but watch out for resurrected keys. Storing
//   a nil value leaves the key in the table!
//
// In case of doubt use lj_gc_anybarriert() as it's rather cheap. It's used
// by the interpreter for all table stores.
//
// Note: In contrast to Lua's GC, LuaJIT's GC does *not* specially mark
// dead keys in tables. The reference is left in, but it's guaranteed to
// be never dereferenced as long as the value is nil. It's ok if the key is
// freed or if any object subsequently gets the same address.
//
// Not destroying dead keys helps to keep key hash slots stable. This avoids
// specialization back-off for HREFK when a value flips between nil and
// non-nil and the GC gets in the way. It also allows safely hoisting
// HREF/HREFK across GC steps. Dead keys are only removed if a table is
// resized (i.e. by NEWREF) and xREF must not be CSEd across a resize.
//
// The trade-off is that a write barrier for tables must take the key into
// account, too. Implicitly resurrecting the key by storing a non-nil value
// may invalidate the incremental GC invariant.
