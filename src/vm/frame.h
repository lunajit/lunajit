// Stack frames.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"
#include "vm/bc.h"

// Target for error handling. The compiler builtins only save the frame, the
// stack pointer and the resume address. setjmp() saves all callee-saved
// registers and more.
#if LJ_TARGET_X64
typedef void *CFrameJmpBuf[5];
#define cframe_setjmp(buf)  __builtin_setjmp((buf))
#define cframe_longjmp(buf) __builtin_longjmp((buf), 1)
#elif LJ_TARGET_WINDOWS
// Without a frame longjmp() doesn't unwind the C stack.
#include <setjmp.h>
typedef jmp_buf CFrameJmpBuf;
#define cframe_setjmp(buf)  (_setjmp((buf)) || (((_JUMP_BUFFER *)(buf))->Frame = 0, 0))
#define cframe_longjmp(buf) longjmp((buf), 1)
#else
#include <setjmp.h>
typedef jmp_buf CFrameJmpBuf;
#define cframe_setjmp(buf)  _setjmp((buf))
#define cframe_longjmp(buf) longjmp((buf), 1)
#endif

// -- Lua stack frame ----------------------------------------------------------

// Frame type markers in LSB of PC (4-byte aligned) or delta (8-byte aligned:
//
//    PC  00  Lua frame
// delta 001  C frame
// delta 010  Continuation frame
// delta 011  Lua vararg frame
// delta 101  cpcall() frame
// delta 110  ff pcall() frame
// delta 111  ff pcall() frame with active hook
enum {
	FRAME_LUA,
	FRAME_C,
	FRAME_CONT,
	FRAME_VARG,
	FRAME_LUAP,
	FRAME_CP,
	FRAME_PCALL,
	FRAME_PCALLH
};
#define FRAME_TYPE  3
#define FRAME_P     4
#define FRAME_TYPEP (FRAME_TYPE | FRAME_P)

// Two-slot frame info, required for 64 bit PC/GCRef:
//
//                   base-2  base-1      |  base  base+1 ...
//                  [func   PC/delta/ft] | [slots ...]
//                  ^-- frame            | ^-- base   ^-- top
//
// Continuation frames:
//
//   base-4  base-3  base-2  base-1      |  base  base+1 ...
//  [cont      PC ] [func   PC/delta/ft] | [slots ...]
//                  ^-- frame            | ^-- base   ^-- top
// Continuations are the slots below a continuation frame. The interpreter knows
// what to do for each of them.
enum {
	LJ_CONT_TAILCALL,     // Tail call from C function.
	LJ_CONT_FFI_CALLBACK, // Return from an FFI callback.
	LJ_CONT_CAT,          // Continue with concatenation.
	LJ_CONT_RA,           // Store result in RA from instruction.
	LJ_CONT_NOP,          // Do nothing, just continue execution.
	LJ_CONT_CONDT,        // Branch if result is true.
	LJ_CONT_CONDF,        // Branch if result is false.
	LJ_CONT_HOOK          // Continue from hook yield.
};

static LJ_AINLINE GCobj *frame_gc(cTValue *f) { return gcval(f - 1); }

static LJ_AINLINE GCfunc *frame_func(cTValue *f) { return &frame_gc(f)->fn; }

static LJ_AINLINE ptrdiff_t frame_ftsz(cTValue *f) { return (ptrdiff_t)f->ftsz; }

static LJ_AINLINE const BCIns *frame_pc(cTValue *f) { return (const BCIns *)(uintptr_t)f->u64; }

static LJ_AINLINE void setframe_gc(TValue *f, GCobj *o, uint32_t it) { setgcVraw(f, o, it); }

static LJ_AINLINE void setframe_ftsz(TValue *f, int64_t sz) { f->ftsz = sz; }

static LJ_AINLINE void setframe_pc(TValue *f, const BCIns *pc) { f->u64 = u64ptr(pc); }

static LJ_AINLINE uint32_t frame_type(cTValue *f) { return frame_ftsz(f) & FRAME_TYPE; }

static LJ_AINLINE uint32_t frame_typep(cTValue *f) { return frame_ftsz(f) & FRAME_TYPEP; }

static LJ_AINLINE bool frame_islua(cTValue *f) { return frame_type(f) == FRAME_LUA; }

static LJ_AINLINE bool frame_isc(cTValue *f) { return frame_type(f) == FRAME_C; }

static LJ_AINLINE bool frame_iscont(cTValue *f) { return frame_typep(f) == FRAME_CONT; }

static LJ_AINLINE bool frame_isvarg(cTValue *f) { return frame_typep(f) == FRAME_VARG; }

static LJ_AINLINE ptrdiff_t frame_sized(cTValue *f) { return frame_ftsz(f) & ~FRAME_TYPEP; }

static LJ_AINLINE const BCIns *frame_contpc(cTValue *f) { return frame_pc(f - 2); }

static LJ_AINLINE uint64_t frame_contv(cTValue *f) { return f[-3].u64; }

static LJ_AINLINE bool frame_iscont_fficb(cTValue *f) {
	return LJ_HASFFI && frame_contv(f) == LJ_CONT_FFI_CALLBACK;
}

static LJ_AINLINE TValue *frame_prevl(cTValue *f) {
	return (TValue *)f - (2 + bc_a(frame_pc(f)[-1]));
}

static LJ_AINLINE TValue *frame_prevd(cTValue *f) { return (TValue *)((char *)f - frame_sized(f)); }

// This does not skip over FRAME_VARG.
static LJ_AINLINE TValue *frame_prev(cTValue *f) {
	return frame_islua(f) ? frame_prevl(f) : frame_prevd(f);
}

// -- C stack frame ------------------------------------------------------------

// Every entry to the interpreter from C creates one of these C frames. They
// form a chain, starting at L->cframe. See lj_vm_enter() in vm/vmcall.c.
typedef struct CFrame {
	struct CFrame *self; // Consistency check for the external unwinder.
	void *prev;          // Previous L->cframe.
	lua_State *L;
	const BCIns *pc;    // Last saved PC of the Lua function on top.
	int32_t nres;       // Number of wanted results+1 or -savestack(L->top).
	int32_t errf;       // Error function or -1 if inherited.
	uint32_t multres;   // Saved L->multres of the interrupted frame.
	uint32_t ccalls;    // Nesting level of this frame.
	uint32_t oldccalls; // Nesting level of the interrupted frame.
	uint32_t foreign;   // A user callback without a Lua frame is active.
	int32_t status;     // Reason for the jump to jb.
#if LJ_ABI_WIN
	void *exrec; // Exception record, if it's caught by this frame.
#endif
	CFrameJmpBuf jb; // Target for error handling.
} CFrame;

// L->cframe is a CFrame, but has flags in its lowest bits.
static LJ_AINLINE CFrame *cframe(void *cf) { return (CFrame *)cf; }

// Flags in the lowest bits of L->cframe.
#define CFRAME_RESUME    1
#define CFRAME_UNWIND_FF 2 // Only used by the unwinder.
#define CFRAME_RAWMASK   (~(intptr_t)(CFRAME_RESUME | CFRAME_UNWIND_FF))

static LJ_AINLINE CFrame *cframe_raw(void *cf) { return (CFrame *)((intptr_t)cf & CFRAME_RAWMASK); }

static LJ_AINLINE bool cframe_canyield(void *cf) { return ((intptr_t)cf & CFRAME_RESUME) != 0; }

static LJ_AINLINE bool cframe_unwind_ff(void *cf) { return ((intptr_t)cf & CFRAME_UNWIND_FF) != 0; }

// Restore the state of the interrupted frame. Must be called for every C
// frame which is left. The error handling does this for skipped frames.
static LJ_AINLINE void cframe_leave(CFrame *cf) {
	lua_State *L = cf->L;
	L->multres = cf->multres;
	G(L)->ccalls = cf->oldccalls;
}
