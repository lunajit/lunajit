// Instruction dispatch handling.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"
#include "vm/bc.h"

// This solves a circular dependency problem -- bump as needed. Sigh.
#define GG_NUM_ASMFF 57

#define GG_LEN_DDISP (BC__MAX + GG_NUM_ASMFF)
#define GG_LEN_SDISP BC_FUNCF
#define GG_LEN_DISP  (GG_LEN_DDISP + GG_LEN_SDISP)

// Global state, main thread and extra fields are allocated together.
typedef struct GG_State {
	lua_State L;    // Main thread.
	global_State g; // Global state.
#if LJ_VM_TAIL
	ASMFunction dispatch[GG_LEN_DISP]; // Instruction dispatch tables.
#endif
	BCIns bcff[GG_NUM_ASMFF]; // Bytecode for ASM fast functions.
} GG_State;

#define GG_OFS(field) ((int)offsetof(GG_State, field))
#define G2GG(gl)      ((GG_State *)((char *)(gl) - GG_OFS(g)))
#define L2GG(L)       (G2GG(G(L)))
#define GG_DISP2G     (GG_OFS(g) - GG_OFS(dispatch))

// Internal dispatch mode bits.
#define DISPMODE_CALL 0x01 // Override call dispatch.
#define DISPMODE_RET  0x02 // Override return dispatch.
// Builtin metamethods may only be skipped, if no hook can see their calls.
#define DISPMODE_SEESCALLS (DISPMODE_CALL | DISPMODE_RET)
#define DISPMODE_INS  0x04 // Override instruction dispatch.
#define DISPMODE_PROF 0x40 // Profiling active.

#if LJ_VM_TAIL
// Static dispatch targets of the interpreter: bytecode instructions, ASM fast
// functions and hooks. Must match the order in vm/interp.c.
enum {
	LJ_VMOP_INSHOOK = GG_LEN_DDISP,
	LJ_VMOP_RETHOOK,
	LJ_VMOP_CALLHOOK,
	LJ_VMOP_PROFHOOK,
	LJ_VMOP__MAX
};
LJ_DATA const ASMFunction lj_vm_ops[LJ_VMOP__MAX];

#define lj_vm_inshook  (lj_vm_ops[LJ_VMOP_INSHOOK])
#define lj_vm_rethook  (lj_vm_ops[LJ_VMOP_RETHOOK])
#define lj_vm_callhook (lj_vm_ops[LJ_VMOP_CALLHOOK])
#define lj_vm_profhook (lj_vm_ops[LJ_VMOP_PROFHOOK])
#endif

// Dispatch table management.
LJ_FUNC void lj_dispatch_init(GG_State *GG);
LJ_FUNC void lj_dispatch_update(global_State *g, int nolock);

// Instruction dispatch callback for hooks or when recording.
LJ_FUNCA void lj_dispatch_ins(lua_State *L, const BCIns *pc);
LJ_FUNCA void lj_dispatch_call(lua_State *L);
#if LJ_HASPROFILE
LJ_FUNCA void lj_dispatch_profile(lua_State *L, const BCIns *pc);
#endif

#if LJ_HASFFI && !defined(LJ_BUILDVM)
// Save/restore errno and GetLastError() around hooks, exits and recording.
#include <errno.h>
#if LJ_TARGET_WINDOWS
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#define ERRNO_SAVE \
	int olderr = errno; \
	DWORD oldwerr = GetLastError();
#define ERRNO_RESTORE \
	errno = olderr; \
	SetLastError(oldwerr);
#else
#define ERRNO_SAVE    int olderr = errno;
#define ERRNO_RESTORE errno = olderr;
#endif
#else
#define ERRNO_SAVE
#define ERRNO_RESTORE
#endif
