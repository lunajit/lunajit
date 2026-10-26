// lj — the bytecode interpreter: the dispatch loop, and the state it owns.
//
// Every call frame gets a fixed window of REGS registers, so any register byte
// in the bytecode is in bounds by construction.  R[0] holds the globals table.

#pragma once

#include <stddef.h>

#include "value.h"

typedef struct CType CType;

extern Value stack[STACK];
extern size_t stackTop;      // first free register slot
extern Value globals;        // the globals table
// Bumped whenever the globals table's contents or its metatable can change.
// A cached lookup into it (TYPEEQ's `_G.type`) then needs one compare to
// validate, instead of a field-cache probe per comparison.
extern uint32_t globalsVersion;
extern Value compilerFn;     // the embedded compiler's compile(), or NIL

// Inflates and runs the embedded bundles, once each, on demand.
void loadJitBundle(void);
void loadCompilerBundle(void);

extern const CType *jitType;  // the jit function struct, registered by ffi.jitbind
// Non-zero while the JIT or the compiler runs: hot counters reset instead of
// triggering, so compiling cannot recursively make its own helpers hot.
extern int jitCompiling;
void jitSetEnabled(int on);   // jit.on()/jit.off()

// A JIT-compiled function is a struct cdata with this exact layout; the Lua-side
// jit writes it (see JitFn in src/jit/init.lua), so the field order must not
// change.
typedef struct {
    void *code;
    Value fallback;
    const void *consts;
    int64_t calls;
    int64_t bails;
} Jit;

// The open-upvalue list of every live frame, one per frame slot, indexed by the
// frame's offset in stack[]/REGS.  A frame's open Upvals are reachable from
// nothing else, so the collector marks the whole array (gcMarkOpenLists).
#define MAXFRAMES (STACK / REGS)
extern Upval *openLists[MAXFRAMES];
void gcMarkOpenLists(void);

// Executes `fn` with `nargs` arguments at `args`, writing at most `nres`
// results into `ret` (nres < 0 means "all of them") and returning how many
// results there were.
int call(Value fn, Value *args, int nargs, Value *ret, int nres);

int run(Closure *cl, Value *args, int nargs, Value *ret, int nres);
