// lj — profiler mode (LJ_PROFILE=1).
//
// Counts interpreted bytecode executions per op and per pc (hot paths),
// attributes JIT-region runs back to the ops they cover (so hot loops stay
// visible after they compile to machine code), and tallies the slow paths:
// table hash/growth writes, metamethod resolution, arithmetic metamethods,
// the JIT's runtime helpers, and JIT bails. Compile failures — the JIT's
// NYI paths — are recorded by the Lua-side jit bundle into jit._failures
// and printed by the report. Everything is a no-op unless LJ_PROFILE is set.

#pragma once

#include "bytecode.h"
#include "value.h"

extern int profEnabled;

// Reads LJ_PROFILE once; call early in main. Registers a GC mark hook so
// protos referenced by the hot-pc map survive to the report.
void profInit(void);

// Shared with profExec below.
extern uint64_t profExecCount;
void profHotAdd(Proto *p, uint32_t pc, uint64_t n);

// One interpreted op executed. The per-op count is exact; the per-pc hot
// map is sampled (every 64th op) to keep profiling overhead reasonable.
// One slot per opcode; MODK is the last op in the enum (bytecode.h), so
// the array covers every op the interpreter and the JIT can execute.  Keep
// this in sync with bytecode.h — an OOB write here would land on the
// other profiler statics (bails/fnCompiled/regionCompiled).
extern uint64_t profOps[MODK + 1];
// The per-op gate.  `if (profEnabled)` here is a load of a mutable global plus
// a test-and-branch at EVERY dispatch in the interpreter, inlined at all 46
// handlers -- measured at 2.1 instructions per executed op, about 11% of
// interpreted execution.  Profiling is a development tool turned on by
// LJ_PROFILE before the VM runs anything, so the gate is compiled in only for
// the translation units that report on it; everywhere else the compiler folds
// the whole call away.  Build with -DLJ_PROFILE_BUILD to get the instrumented
// form for diagnostics.
#if !defined(LJ_PROFILE_BUILD)
static inline void profExec(Proto *p, uint8_t op, uint32_t pc) {
    (void)p; (void)op; (void)pc;
}
#else
static inline void profExec(Proto *p, uint8_t op, uint32_t pc) {
    if (profEnabled) {
        profOps[op]++;
        if ((++profExecCount & 63) == 0) profHotAdd(p, pc, 1);
    }
}
#endif

// A JIT region ran `iters` more iterations of the numeric for-loop whose
// FLOOP sits at hiPc (0-based): attribute the body ops (FPREP+1 .. FLOOP)
// once per iteration and the FPREP once per region entry. `hiPc` is the
// 0-based pc; the region range is recovered from the FLOOP's back-edge.
void profRegion(Proto *p, int hiPc, uint64_t iters);

// A whole-function machine-code call ran, and a region/function compile
// succeeded (counted once per proto at trigger time).
void profJitCall(void);
void profCompiledRegion(void);
void profCompiledFn(void);

// A JIT bail: guard failure inside machine code.
void profBail(void);

// Slow-path events (see SLOW_* in prof.c); no-ops when profiling is off.
void profSlow(int kind);
#define SLOW_TABSET 0    // table write that needed the full tabSet path
#define SLOW_INDEX 1     // index(): metamethod chains, non-tables
#define SLOW_NEWINDEX 2  // newindex(): __newindex chains, non-tables
#define SLOW_METABIN 3   // metaBin(): arithmetic/concat metamethods

// The jitRt* helpers, in the order they are instrumented in interp.c; the
// profiler counts calls into each (the generated code's slow path).
enum {
    RT_GETTAB, RT_SETTAB, RT_NEWTAB, RT_CONCAT, RT_LEN, RT_POW, RT_GLOBALS,
    RT_STR, RT_CALL, RT_VARARG, RT_VPACK, RT_SETLIST, RT_CLOSURE, RT_CLOSE,
    RT_PTRBOX, RT_STRBOX, RT_COUNT
};

// A call into a jitRt* runtime helper from generated code (RT_* above).
void profRt(int kind);

// Prints the report to stderr. Safe to call anytime after openLibs; guards
// itself against the startup and shutdown states.
void profPrint(void);
