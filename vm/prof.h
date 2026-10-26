// lj — profiler mode (LJ_PROFILE=1).
//
// Counts interpreted ops per op and per pc, attributes JIT-region runs back to
// the ops they cover, and tallies the slow paths: full table writes, metamethod
// resolution, the JIT's runtime helpers, and JIT bails.  Everything is a no-op
// unless LJ_PROFILE is set.

#pragma once

#include <stdint.h>

#include "bytecode.h"
#include "value.h"

extern int profEnabled;

// Reads LJ_PROFILE once; call early in main.  Registers a GC mark hook so the
// protos the hot-pc map references survive to the report.
void profInit(void);

#ifdef LJ_PROFILE_BUILD
// Both are shared by every translation unit that executes bytecode, so they can
// only be defined in prof.c.
extern uint64_t profOps[OP_COUNT];
extern uint64_t profExecCount;
void profHotAdd(Proto *p, uint32_t pc, uint64_t n);

// One interpreted op executed.  The per-op count is exact; the per-pc hot map is
// sampled every 64th op to keep the overhead reasonable.
static inline void profExec(Proto *p, uint8_t op, uint32_t pc) {
    if (profEnabled) {
        profOps[op]++;
        if ((++profExecCount & 63) == 0) profHotAdd(p, pc, 1);
    }
}
#else
// The dispatch loop records nothing at all in a build without LJ_PROFILE_BUILD.
static inline void profExec(Proto *p, uint8_t op, uint32_t pc) {
    (void)p; (void)op; (void)pc;
}
#endif

// A JIT region ran `iters` more iterations of the numeric for-loop whose FLOOP
// sits at hiPc (0-based): the body ops are attributed from the back-edge target.
void profRegion(Proto *p, int hiPc, uint64_t iters);

// Slow-path events, one counter each.
void profSlow(int kind);
#define SLOW_TABSET 0    // a table write that needed the full tabSet path
#define SLOW_INDEX 1     // tableIndex(): metamethod chains, non-tables
#define SLOW_NEWINDEX 2  // newindex(): __newindex chains, non-tables
#define SLOW_METABIN 3   // metaBin(): arithmetic/concat metamethods

// A call into a jitRt* runtime helper from generated code: the generated code's
// slow path out of machine code.  The order must match RT_NAMES in prof.c.
enum {
    RT_GETTAB, RT_SETTAB, RT_NEWTAB, RT_CONCAT, RT_LEN, RT_POW, RT_GLOBALS,
    RT_STR, RT_CALL, RT_VARARG, RT_VPACK, RT_SETLIST, RT_CLOSURE, RT_CLOSE,
    RT_PTRBOX, RT_STRBOX, RT_NEWREC, RT_COUNT
};
void profRt(int kind);

// A whole-function machine-code call ran, and a region or whole-function compile
// succeeded.
void profJitCall(void);
void profCompiledRegion(void);
void profCompiledFn(void);

// A guard failure inside machine code.
void profBail(void);

// Prints the report to stderr.
void profPrint(void);
