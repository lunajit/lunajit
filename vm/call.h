// lj — dispatch of a Lua call to whatever kind of callable it names.

#pragma once

#include "interp.h"
#include "value.h"

// Free result slots at the buffer a native is about to write.  Every dispatch
// site sets it immediately before invoking the native's function pointer; a
// variable-result native (unpack, string.byte, pcall) reads it on entry and
// fails with "too many results" rather than writing past the caller's frame.
// Natives that do not consult it return at most two values, which the call
// paths reserve.
extern int nativeRetCap;

// A compiled callee runs its machine code directly, skipping call()'s generic
// dispatch; a bail falls back to the interpreter, as call() does.
int callDispatch(Value fn, Value *args, int nargs, Value *out, int want);

// Several declarations follow: callBound() is call() with the physical capacity
// of `ret` stated explicitly.  call() assumes nres itself is that capacity for
// nres >= 0 (callers pass a buffer of at least that size) and NRET for "all
// results"; the interpreter's generic path instead knows the destination ends
// at the frame boundary and passes that capacity.
int callBound(Value fn, Value *args, int nargs, Value *ret, int nres, int cap);

// Nested call() invocations, including compiled code that re-enters through a
// C helper.  This is the C-stack guard for call chains that do not consume an
// interpreter frame per level (metamethod recursion, pcall nesting): the
// interpreter's frame budget (STACK/REGS) plus one C frame per level would
// otherwise exhaust the native stack, where no Lua error can be raised.  It is
// larger than the deepest recursion the frame budget admits through the
// interpreter itself, so it only fires for C-mediated chains.  pcall restores
// the depth it saw on entry, since a longjmp skips the matching decrements.
#define LJ_MAX_CCALL 4000
extern int callDepth;
