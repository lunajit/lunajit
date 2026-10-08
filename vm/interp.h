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

// Inflates and runs the embedded bundles, once each, on demand.
void loadJitBundle(void);
void loadCompilerBundle(void);
extern const CType *jitType; // the jit function struct, registered by ffi.jitbind
// Guards the JIT's own compilation (jitHot/jitHotLoop reset hot counters while
// it is set): compiling must not recursively make its own helpers hot.
extern int jitCompiling;
void jitSetEnabled(int on);    // jit.on()/jit.off(): hot counters and machine-code dispatch
void jitCompileEnter(void);    // suppress hot compilation in JIT/compiler infrastructure
void jitCompileLeave(void);

// A JIT-compiled function is a struct cdata with this exact layout; the
// Lua-side jit writes it (see JitFn in src/jit/init.lua — the field order
// must not change):
//   +0  code      machine code with the jit calling convention (below)
//   +8  fallback  the interpreted closure, traced by the GC
//   +16 consts    the constant Values the generated code loads
//   +24 calls     how often the machine code ran
//   +32 bails     how often it bailed out to the interpreter
typedef struct {
    void *code;
    Value fallback;
    const void *consts;
    int64_t calls;
    int64_t bails;
} Jit;

// The jit runtime helpers: generated code calls these directly (addresses
// published through the jit.rt native); the interpreter shares them.
Value jitRtGettab(Value t, Value k);
void jitRtSettab(Value t, Value k, Value v);
Value jitRtNewtab(int asize, int hsize);
Value jitRtConcat(Value x, Value y);
Value jitRtGlobals(void);
Value jitRtLen(Value x);
double jitRtPow(double x, double y);
int jitRtCall(Value fn, const Value *argA, int nargs, Value *slotA, int want, int maxout);
int jitRtVararg(Value *slotA, const Value *va, int nva);
Value jitRtVarargPack(const Value *va, int nva);
void jitRtSetlist(Value t, Value idx, const Value *slotB, int count);
Value jitRtSetlistK(Value t, const Value *src, int count);
Value jitRtClosure(Value proto, Closure *parent, Value *slot0, Upval **open);
Value jitRtNewrec(Value fn, const Value *vals, int n, const Value *names);
void jitRtClose(Upval **open, Value *slotA);
Value jitRtPtrbox(void *p);
Value jitRtStrbox(const char *p);

// Executes `fn` with `nargs` arguments at `args`, writing at most `nres`
// results into `ret` (nres < 0 means "all of them") and returning how many
// results there were.
int call(Value fn, Value *args, int nargs, Value *ret, int nres);
// Allocates the closure and its upvalue-pointer array in one GC object.
// The `upvals` field remains a pointer to preserve the JIT's reflected layout.
Closure *newClosure(Proto *proto);

int run(Closure *cl, Value *args, int nargs, Value *ret, int nres);
