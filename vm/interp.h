// lj — the bytecode interpreter.
//
// Every call frame gets a fixed window of REGS registers, so any register
// byte in the bytecode is in bounds by construction.  R[0] holds the
// globals table.

#pragma once

#include <stddef.h>

#include "value.h"

extern Value stack[STACK];
extern size_t stackTop;      // first free register slot
extern Value globals;        // the globals table
extern Value compilerFn;     // the embedded compiler's compile(), or NIL
extern const CType *jitType; // the jit function struct, registered by ffi.jitbind
void jitSetEnabled(int on);    // jit.on()/jit.off(): hot counters and machine-code dispatch

// The jit runtime helpers: generated code calls these directly (addresses
// published through the jit.rt native); the interpreter shares them.
Value jitRtGettab(Value t, Value k);
void jitRtSettab(Value t, Value k, Value v);
Value jitRtNewtab(void);
Value jitRtConcat(Value x, Value y);
Value jitRtGlobals(void);
Value jitRtLen(Value x);
double jitRtPow(double x, double y);

// Executes `fn` with `nargs` arguments at `args`, writing at most `nres`
// results into `ret` (nres < 0 means "all of them") and returning how many
// results there were.
int call(Value fn, Value *args, int nargs, Value *ret, int nres);
int run(Closure *cl, Value *args, int nargs, Value *ret, int nres);
