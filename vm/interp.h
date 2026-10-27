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

// Closes every open upvalue belonging to a frame at or above `stackOffset`,
// including the lists suspended in inline-call states, and clears those
// publication cells.  pcall uses it before restoring stackTop after an error:
// the abandoned frames' slots are about to stop being marked (P0-5), so an
// upvalue left pointing into them would dangle.  Called with the stackTop the
// protected call started from, so frames below it keep their open lists.
void closeUpvalsFrom(size_t stackOffset);

// Compiled frames keep their open-upvalue list head in their machine frame
// (src/jit/emit/init.lua), which a longjmp abandons.  jitRtClosure registers
// every list it sees; a protected boundary takes a serial before running and
// closes every list registered after it on error.  The serial orders frames by
// entry, so lists belonging to frames below the boundary are untouched.
uint64_t jitOpenMark(void);
void jitOpenUnwind(uint64_t mark);
// Retires the registry entry for a machine-frame chain whose ownership has
// moved (runResume adopts it into the interpreter frame).  Does not close it.
void jitOpenForgetList(Upval *open);

// Live compiled-frame register roots.  Generated code registers the contiguous
// range of Value slots its machine frame keeps live; the collector marks them
// explicitly, so a sanitizer/optimized layout that hides them from the
// conservative C-stack scan cannot free a live table or closure.
//
// Slot layout expected by the API: `regs` points at the lowest-addressed Value
// of a contiguous run and `nregs` is its length; the call only ever reads
// regs[0..nregs-1].  Emit's slots descend from slot0 (R[r] at slot0[-r]), so
// `regs = slot0 - (nregs - 1)` with `nregs = last-register + 2` covers R[0..n]
// when n is the highest register the frame can hold; passing the machine
// frame's whole Value-slot area is fine, and non-Value spilt words are ignored
// by the marker.
//
// jitFrameMark() returns the current serial; a protected boundary saves it
// before entering code and calls jitFrameUnwind(mark) on error to drop frames
// entered after the boundary.  jitFrameLeave(regs) retires one frame on the
// normal path and must be called with the same `regs` pointer in the epilogue
// (before rbp/rsp are restored).  Registration may allocate (catchable
// "out of memory"); marking never does.
uint64_t jitFrameMark(void);
void jitFrameEnter(Value *regs, int nregs);
void jitFrameLeave(Value *regs);
void jitFrameUnwind(uint64_t mark);

// One whole-function JIT bail: continue `cl` in the interpreter from op `pc`
// (1-based, the proto's original pc space) with the register file and open
// upvalues the machine code was holding.  See runResume().
typedef struct {
    Closure *cl;
    Value *regs;      // ascending: regs[r] is R[r], nregs entries; need not
                      // alias stack[]
    int nregs;        // plan.frameReg + 1 (<= REGS)
    int pc;           // 1-based op in cl->proto->code to resume at
    Value *va;        // varargs, points after numParams in the original args
    int nva;
    int top;          // the frame's `top` value at the bail
    Upval *open;      // machine frame's open-upvalue chain (may be NULL)
    Value *ret;       // result buffer, run()'s contract
    long nres;        // -1 = keep all; otherwise run()'s nres
} JitResume;

// Resumes a bailed whole-function compile without replaying its completed
// prefix: allocates a normal frame above stackTop, copies f->regs, adopts
// f->open (rebinding slots into the new frame), and enters the dispatch loop at
// f->pc.  Results follow run()'s RET contract.  The caller's JIT stack
// reservation for the machine frame stays counted; a throw unwinds it through
// pcall as usual.
int runResume(const JitResume *f);

// Executes `fn` with `nargs` arguments at `args`, writing at most `nres`
// results into `ret` (nres < 0 means "all of them") and returning how many
// results there were.
int call(Value fn, Value *args, int nargs, Value *ret, int nres);

int run(Closure *cl, Value *args, int nargs, Value *ret, int nres);
