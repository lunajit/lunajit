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

// Nested C-mediated call() work: interpreted entries, natives, foreign calls
// and __call hops.  This is the C-stack guard for chains that do not consume an
// interpreter frame per level (metamethod recursion, pcall nesting): the
// interpreter's frame budget (STACK/REGS) alone would let them exhaust the
// native stack, where no Lua error can be raised.  A successful compiled
// dispatch is *not* charged -- its machine frame reserves stackTop slots via
// jitRtEnterFrame (P0-7), which is the budget that also keeps legitimate
// compiled recursion independent of this limit.  Release builds stop at
// LJ_MAX_CCALL; ASan builds use a lower compile-time cap because every C frame
// is several times larger (see call.c).  pcall restores the depth it saw on
// entry, since a longjmp skips the matching decrements.
#define LJ_MAX_CCALL 4000
extern int callDepth;
void callDepthEnter(void);
void callDepthLeave(void);
