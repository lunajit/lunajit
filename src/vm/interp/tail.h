// Interpreter: tail shape. Every opcode is a function.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "vm/interp/slow.h"

#define VMTAIL __attribute__((musttail)) return

typedef VMCONV int VMHandler(VMARGS);

#define VMPASS(ra, rd) (base, pc, kbase, disp, L, ra, rd)

#define OP(name)              static VMCONV int op_##name(VMARGS)
#define OPX(name)             static LJ_NOINLINE VMCONV int op_##name(VMARGS)
#define OPC(name)             static VM_COLD VMCONV int op_##name(VMARGS)
#define OPH(name)             OP(name)
#define JUMPOP(name)          VMTAIL op_##name VMPASS(ra, rd)
#define DISPATCHTO(f, ra, rd) VMTAIL((VMHandler *)(f)) VMPASS(ra, rd)

// Dispatch next instruction.
#define NEXT \
	do { \
		BCIns ins_ = *pc++; \
		DISPATCHTO(disp[bc_op(ins_)], (VMOpnd)bc_a(ins_), (VMOpnd)bc_d(ins_)); \
	} while (0)
// Dispatch function header. Keeps RD = nargs+1.
#define ENTER \
	do { \
		BCIns ins_ = *pc++; \
		DISPATCHTO(disp[bc_op(ins_)], (VMOpnd)bc_a(ins_), rd); \
	} while (0)
#define ENTERAGAIN ENTER
// Dispatch the current instruction again, but bypass the hooks.
#define REDISPATCH \
	do { \
		BCIns ins_ = pc[-1]; \
		DISPATCHTO(disp[GG_LEN_DDISP + bc_op(ins_)], (VMOpnd)bc_a(ins_), (VMOpnd)bc_d(ins_)); \
	} while (0)

#define SLOW(name)    VMTAIL slow_##name VMPASS(ra, rd)
#define LEAVE(status) return (status)

#define BRANCH(cond) \
	do { \
		if ((cond)) { \
			TAKEN(); \
			NEXT; \
		} else { \
			pc++; \
			NEXT; \
		} \
	} while (0)

#define DISP2G() ((global_State *)((char *)(uintptr_t)disp + GG_DISP2G))

// Hooks are checked by the dispatch table.
#define MODECHECK(how) ((void)0)
#define LOOPCHECK()    ((void)0)

#define VMSLOWWRAP(name) \
	static VM_COLD VMCONV int slow_##name(VMARGS) { \
		UNUSED(ra); \
		pc = vm_##name(L, base, pc, kbase, rd); \
		base = L->base; \
		if (LJ_LIKELY(pc != NULL)) \
			NEXT; \
		rd = (VMOpnd)(L->top - base) + 1; \
		kbase = vm_kbase_below(base, kbase); \
		pc = FUNCPC(CURFUNC()); \
		ENTER; \
	}
VMSLOWINSDEF(VMSLOWWRAP)
VMSLOWCALLDEF(VMSLOWWRAP)
VMSLOWFUNCDEF(VMSLOWWRAP)
#undef VMSLOWWRAP
