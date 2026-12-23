// State of a thread, of the garbage collector and of the VM.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/object.h"

// Resizable string buffer. Details are in core/buf.h.
#define SBufHeader \
	char *w, *e, *b; \
	MRef L
typedef struct SBuf {
	SBufHeader;
} SBuf;

// -- Metamethods and other roots ----------------------------------------------

#if LJ_52 || LJ_HASFFI
#define MMDEF_PAIRS(_) _(pairs) _(ipairs)
#else
#define MMDEF_PAIRS(_)
#define MM_pairs  255
#define MM_ipairs 255
#endif

// Metamethods. ORDER MM
// Only the first six (fast) metamethods are negative cached (max. 8).
// The ones from add to bnot must be in ORDER ARITH.
// The last ones are used in the standard libraries.
// clang-format off
#define MMDEF(_) \
	_(index) _(newindex) _(gc) _(mode) _(eq) _(len) \
	_(lt) _(le) _(concat) _(call) \
	_(add) _(sub) _(mul) _(div) _(mod) _(pow) _(unm) _(idiv) \
	_(band) _(bor) _(bxor) _(shl) _(shr) _(sar) _(bnot) \
	_(metatable) _(tostring) _(new) MMDEF_PAIRS(_)
// clang-format on

typedef enum {
#define MMENUM(name) MM_##name,
	MMDEF(MMENUM)
#undef MMENUM
		MM__MAX,
	MM____ = MM__MAX,
	MM_FAST = MM_len
} MMS;

// Modules written in Lua which run on private threads.
typedef enum {
	PRIVATE_COMPILE, // Lua compiler.
#if LJ_HASFFI
	PRIVATE_CPARSE, // C declaration parser.
#endif
	PRIVATE__MAX
} PrivateID;

// GC root IDs.
typedef enum {
	GCROOT_MMNAME, // Metamethod names.
	GCROOT_MMNAME_LAST = GCROOT_MMNAME + MM__MAX - 1,
	GCROOT_BASEMT, // Metatables for base types.
	GCROOT_BASEMT_NUM = GCROOT_BASEMT + ~LJ_TNUMX,
	GCROOT_IO_INPUT,  // Userdata for default I/O input file.
	GCROOT_IO_OUTPUT, // Userdata for default I/O output file.
#if LJ_HASFFI
	GCROOT_FFI_FIN, // FFI finalizer table.
#endif
	GCROOT_FFI_CBTHREAD,  // Thread for callbacks from outside of the VM.
	GCROOT_PRIVATE,       // Innermost running private thread.
	GCROOT_PRIVATE_PROTO, // Prototypes of the private modules.
	GCROOT_PRIVATE_LAST = GCROOT_PRIVATE_PROTO + PRIVATE__MAX - 1,
	GCROOT_MAX
} GCRootID;

// -- State of the VM ----------------------------------------------------------

// VM states. The ones after GC are only used by a JIT compiler.
enum {
	LJ_VMST_INTERP, // Interpreter.
	LJ_VMST_C,      // C function.
	LJ_VMST_GC,     // Garbage collector.
	LJ_VMST_EXIT,   // Trace exit handler.
	LJ_VMST_RECORD, // Trace recorder.
	LJ_VMST_OPT,    // Optimizer.
	LJ_VMST_ASM,    // Assembler.
	LJ_VMST__MAX
};

#define setvmstate(g, st) ((g)->vmstate = ~LJ_VMST_##st)

// Garbage collector state.
typedef struct GCState {
	GCSize total;         // Memory currently allocated.
	GCSize threshold;     // Memory threshold.
	uint8_t currentwhite; // Current white color.
	uint8_t state;        // GC state.
	uint8_t unused0;
	uint8_t lightudnum; // Number of lightuserdata segments - 1.
	MSize sweepstr;     // Sweep position in string table.
	GCRef root;         // List of all collectable objects.
	MRef sweep;         // Sweep position in root list.
	GCRef gray;         // List of gray objects.
	GCRef grayagain;    // List of objects for atomic traversal.
	GCRef weak;         // List of weak tables (to be cleared).
	GCRef mmudata;      // List of userdata (to be finalized).
	GCSize debt;        // Debt (how much GC is behind schedule).
	GCSize estimate;    // Estimate of memory actually in use.
	MSize stepmul;      // Incremental GC step granularity.
	MSize pause;        // Pause between successive GC cycles.
#if LJ_64
	MRef lightudseg; // Upper bits of lightuserdata segments.
#endif
} GCState;

// String interning state.
typedef struct StrInternState {
	GCRef *tab;       // String hash table anchors.
	MSize mask;       // String hash mask (size of hash table - 1).
	MSize num;        // Number of strings in hash table.
	StrID id;         // Next string ID.
	uint8_t idreseed; // String ID reseed counter.
	uint8_t second;   // String interning table uses secondary hashing.
	uint8_t unused1;
	uint8_t unused2;
	LJ_ALIGN(8) uint64_t seed; // Random string seed.
} StrInternState;

// Global state, shared by all threads of a Lua universe.
struct global_State {
	lua_Alloc allocf;             // Memory allocator.
	void *allocd;                 // Memory allocator data.
	GCState gc;                   // Garbage collector.
	GCstr strempty;               // Empty string.
	uint8_t stremptyz;            // Zero terminator of empty string.
	uint8_t hookmask;             // Hook mask.
	uint8_t dispatchmode;         // Dispatch mode.
	uint8_t vmevmask;             // VM event mask.
	StrInternState str;           // String interning.
	volatile int32_t vmstate;     // VM state or current JIT code trace number.
	GCRef mainthref;              // Link to main thread.
	SBuf tmpbuf;                  // Temporary string buffer.
	TValue tmptv;                 // Temporary TValue.
	Node nilnode;                 // Fallback 1-element hash part (nil key and value).
	TValue registrytv;            // Anchor for registry.
	GCRef vmthref;                // Link to VM thread.
	GCupval uvhead;               // Head of double-linked list of all open upvalues.
	int32_t hookcount;            // Instruction hook countdown.
	int32_t hookcstart;           // Start count for instruction hook counter.
	lua_Hook hookf;               // Hook function.
	lua_CFunction wrapf;          // Wrapper for C function calls.
	lua_CFunction panic;          // Called as a last resort for errors.
	BCIns bc_cfunc_int;           // Bytecode for internal C function calls.
	BCIns bc_cfunc_ext;           // Bytecode for external C function calls.
	GCRef cur_L;                  // Currently executing lua_State.
	MRef jit_base;                // Current JIT code L->base or NULL.
	MRef ctype_state;             // Pointer to C type state.
	uint32_t ccalls;              // Current nesting level of calls from C.
	PRNGState prng;               // Global PRNG state.
	GCRef gcroot[GCROOT_MAX];     // GC roots.
	GCRef prividle[PRIVATE__MAX]; // Unused private threads (weak).
};

// Per-thread state object.
struct lua_State {
	GCHeader;
	uint8_t dummy_ffid; // Fake FF_C for curr_funcisL() on dummy frames.
	uint8_t status;     // Thread status.
	MRef glref;         // Link to global state.
	GCRef gclist;       // GC chain.
	TValue *base;       // Base of currently executing function.
	TValue *top;        // First free slot in the stack.
	MRef maxstack;      // Last free slot in the stack.
	MRef stack;         // Stack base.
	GCRef openupval;    // List of open upvalues in the stack.
	GCRef env;          // Thread environment (table of globals).
	void *cframe;       // End of C stack frame chain.
	MSize stacksize;    // True stack size (incl. LJ_STACK_EXTRA).
	uint32_t multres;   // Number of multiple results+1 (interpreter only).
};

static LJ_AINLINE global_State *G(const lua_State *L) { return mref(L->glref, global_State); }

static LJ_AINLINE TValue *registry(const lua_State *L) { return &G(L)->registrytv; }

// A nil value which is not on the stack.
static LJ_AINLINE TValue *niltvg(global_State *g) {
	lj_assertG(tvisnil(&g->nilnode.val), "nil value has been changed");
	return &g->nilnode.val;
}

static LJ_AINLINE TValue *niltv(const lua_State *L) { return niltvg(G(L)); }

static LJ_AINLINE GCstr *mmname_str(global_State *g, MMS mm) {
	return (GCstr *)gcref(g->gcroot[GCROOT_MMNAME + mm]);
}

// Metatable of a base type, given by its tag or a value.
static LJ_AINLINE GCRef *basemt_it(global_State *g, uint32_t it) {
	return &g->gcroot[GCROOT_BASEMT + ~it];
}

static LJ_AINLINE GCRef *basemt_obj(global_State *g, cTValue *o) {
	return &g->gcroot[GCROOT_BASEMT + itypemap(o)];
}

// -- Hooks --------------------------------------------------------------------

// Hook event masks are defined in lua.h.
#define HOOK_EVENTMASK    0x0f
#define HOOK_ACTIVE       0x10
#define HOOK_ACTIVE_SHIFT 4
#define HOOK_VMEVENT      0x20
#define HOOK_GC           0x40
#define HOOK_PROFILE      0x80

static LJ_AINLINE bool hook_active(const global_State *g) {
	return (g->hookmask & HOOK_ACTIVE) != 0;
}

static LJ_AINLINE void hook_enter(global_State *g) { g->hookmask |= HOOK_ACTIVE; }

static LJ_AINLINE void hook_entergc(global_State *g) {
	g->hookmask = (g->hookmask | HOOK_ACTIVE | HOOK_GC) & ~HOOK_PROFILE;
}

static LJ_AINLINE void hook_vmevent(global_State *g) { g->hookmask |= HOOK_ACTIVE | HOOK_VMEVENT; }

static LJ_AINLINE void hook_leave(global_State *g) { g->hookmask &= ~HOOK_ACTIVE; }

static LJ_AINLINE uint8_t hook_save(const global_State *g) { return g->hookmask & ~HOOK_EVENTMASK; }

static LJ_AINLINE void hook_restore(global_State *g, uint8_t h) {
	g->hookmask = (g->hookmask & HOOK_EVENTMASK) | h;
}
