// Interpreter: switch shape. Every opcode is a case in vm/interp/loop.h.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "vm/interp/slow.h"

// All handlers continue at the same place, which fetches the next instruction.
// This is better for WebAssembly, since fewer variables are live there. And
// there must only be one way into this loop, because WebAssembly has no goto.
// The operands are decoded by the handlers. Function headers are dispatched
// separately.
#define VM_ONEFETCH (LJ_TARGET_WASM || VM_HOOKS)

#define DECODE() \
	do { \
		if (VM_ONEFETCH) { \
			ra = PC_RA(pc); \
			rd = PC_RD(pc); \
		} \
	} while (0)

#define OP(name) \
	case BC_##name: \
		if (VM_ONEFETCH) \
			pc++; \
		DECODE(); \
		goto op_##name; \
		op_##name:
#define OPX(name)    op_##name:
#define OPC(name)    op_##name:
#define JUMPOP(name) goto op_##name
// Function headers.
#define OPH(name) VMHEADER(BC_##name, op_##name)

// Ways to continue in the interpreter. The state is kept in VMRun.
enum {
	VMRUN_NEXT,  // Dispatch the next instruction.
	VMRUN_ENTER, // Dispatch the function header.
	VMRUN_REDO,  // Dispatch the current instruction, bypass hooks.
	VMRUN_RET,   // Return. Needs PC = frame link.
	VMRUN_FFRES  // Return from a fast function. Ditto.
};

// State of the interpreter, except for BASE in L->base.
typedef struct VMRun {
	lua_State *L;
	const BCIns *pc;
	const TValue *kbase;
	VMOpnd ra, rd;
	int how;
#if LJ_VM_REENTER
	uint32_t budget; // Loop iterations and calls until leaving.
#endif
} VMRun;

// Returned if the interpreter needs to be entered again.
#define VMRUN_AGAIN (-1)

// Leave this copy of the interpreter and continue in the matching one.
#define SWITCHCOPY(how_) \
	do { \
		r->how = (how_); \
		if ((how_) == VMRUN_RET) \
			r->ra = ra; \
		if ((how_) != VMRUN_NEXT) \
			r->rd = rd; \
		goto switchcopy; \
	} while (0)

// The fast copy must check for hooks after everything which can set a hook,
// i.e. most C calls. And in every loop, because a signal handler can set
// a hook, too. The hook copy checks before every instruction.
#define HOOKSET() (*(volatile uint8_t *)&gl->dispatchmode != 0)
#define MODECHECK(how) \
	do { \
		if (LJ_HASHOOK && !VM_HOOKS && LJ_UNLIKELY(HOOKSET())) \
			SWITCHCOPY(how); \
	} while (0)
#if LJ_VM_REENTER
// There are no signals. But the engine needs a chance to replace the code.
#define LOOPCHECK() \
	do { \
		if (!VM_HOOKS && LJ_UNLIKELY(--r->budget == 0)) \
			SWITCHCOPY(VMRUN_REDO); \
	} while (0)
#else
#define LOOPCHECK() MODECHECK(VMRUN_REDO)
#endif

#define NEXT \
	do { \
		if (!VM_ONEFETCH) { \
			BCIns ins_ = *pc++; \
			ra = bc_a(ins_); \
			rd = bc_d(ins_); \
			op = bc_op(ins_); \
			goto execute; \
		} \
		goto fetch; \
	} while (0)
#define ENTER \
	do { \
		if (!VM_ONEFETCH) { \
			BCIns ins_ = *pc++; \
			ra = bc_a(ins_); \
			op = bc_op(ins_); \
			goto execute; \
		} \
		goto enter; \
	} while (0)
// Ditto, but from a function header or a return. This must not jump back to
// the dispatch of function headers, since that would be another way into a loop.
#define ENTERAGAIN \
	do { \
		if (!VM_ONEFETCH) \
			ENTER; \
		r->how = VMRUN_ENTER; \
		r->pc = pc; \
		r->rd = rd; \
		pc = &vm_entry[2]; \
		goto fetch; \
	} while (0)
#define REDISPATCH \
	do { \
		pc--; \
		skiphook = 1; \
		NEXT; \
	} while (0)

#define SLOW(name)    goto slow_##name
#define LEAVE(status) return (status)

#define BRANCH(cond) \
	do { \
		if ((cond)) \
			TAKEN(); \
		else \
			pc++; \
		NEXT; \
	} while (0)

#define DISP2G() (gl)

// IDs of fast functions with a handler.
enum {
#define FFENUM(name) ASMFF_##name,
	FFASMDEF(FFENUM)
#undef FFENUM
		ASMFF__MAX
};

// Pseudo-instructions to enter the interpreter in the middle.
enum { VMOP_RETURN = BC__MAX + ASMFF__MAX, VMOP_FFRES, VMOP_ENTER };
static const BCIns vm_entry[] = {VMOP_RETURN, VMOP_FFRES, VMOP_ENTER};
