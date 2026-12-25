// Bytecode interpreter.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// Every opcode has one body, which is compiled in one of two shapes:
//
// - Tail shape: every opcode is a function, which ends with a tail call to
//   the handler of the next instruction. The VM state lives in argument
//   registers. Needs a compiler with musttail and preserve_none.
//
// - Switch shape: every opcode is a case of one big switch. It is compiled
//   twice: the fast copy never looks at hooks and the hook copy checks for
//   them before every instruction. See vm/interp/loop.h.
//   The fast copy leaves for the hook copy after calls, slow paths and in all
//   loops, if any hook has been set.
//
// Conventions for all handlers:
// - PC points after the current instruction, RD holds the D operand.
// - Function headers get BASE = new base and RD = nargs+1. The frame link
//   (PC of the caller or frame type and delta) is in BASE[-1].
// - Slow paths which may throw, collect garbage or run a hook must store
//   BASE to L->base and PC to the C frame. The Lua stack may be reallocated.

#include "vm/interp/operand.h"
#include "vm/interp/slow.h"
#if LJ_VM_TAIL
#include "vm/interp/tail.h"
#else
#include "vm/interp/switch.h"
#endif
#include "vm/interp/bodies.h"

#if LJ_VM_TAIL

OP(RET);
OPC(RETURN);
OPX(TGETINDEX);
OPX(TGETBASEMT);
OPX(TGETHASH);
#if LJ_HASFFI
OPX(TGETCDV);
OPX(TGETCDB);
OPX(TGETCDS);
OPX(TSETCDV);
OPX(TSETCDB);
OPX(TSETCDS);
OPX(TGETCLIB);
OPX(CALLCD);
#endif
OPX(LENTAB);
OPX(FFBYTEAT);
OPX(FFRES);
OPX(FFFALLBACK);
OPX(FFIPAIRSHASH);
OPC(TRAP);

#include "vm/interp/ops.h"
// Must follow the bytecode instructions, since calls between both are hot.
#include "vm/interp/fastfunc.h"

// -- Hooks --------------------------------------------------------------------

// Dispatch target for instruction and line hooks.
OPC(INSHOOK) {
	UNUSED(ra);
	UNUSED(rd);
	base = vm_inshook(L, base, pc);
	REDISPATCH;
}

// Dispatch target for return hooks.
OPC(RETHOOK) {
	UNUSED(ra);
	UNUSED(rd);
	base = vm_rethook(L, base, pc);
	REDISPATCH;
}

// Dispatch target for call hooks.
OPC(CALLHOOK) {
	base = vm_callhook(L, base, pc, rd);
	ra = PC_RA(pc);
	rd = (VMOpnd)(L->top - base) + 1;
	DISPATCHTO(lj_vm_ops[bc_op(pc[-1])], ra, rd);
}

// Dispatch target for profiler hook.
OPC(PROFHOOK) {
	UNUSED(ra);
	UNUSED(rd);
	base = vm_profhook(L, base, pc);
	pc--; // Re-dispatch to dynamic instruction.
	NEXT;
}

// Bytecode instructions which are only used by the JIT compiler.
OPC(TRAP) {
	UNUSED(base);
	UNUSED(pc);
	UNUSED(kbase);
	UNUSED(disp);
	UNUSED(L);
	UNUSED(ra);
	UNUSED(rd);
	lj_assertL(0, "bad bytecode instruction");
	__builtin_trap();
}

// -- Dispatch targets ---------------------------------------------------------

#define op_IFORL  op_FORL
#define op_IITERL op_ITERL
#define op_ILOOP  op_LOOP
#define op_IFUNCF op_FUNCF
#define op_IFUNCV op_FUNCV
#define op_JFORI  op_TRAP
#define op_JFORL  op_TRAP
#define op_JITERL op_TRAP
#define op_JLOOP  op_TRAP
#define op_JFUNCF op_TRAP
#define op_JFUNCV op_TRAP

// Static dispatch targets, in the same order as the dispatch table.
const ASMFunction lj_vm_ops[LJ_VMOP__MAX] = {
#define BCOPDEF(name, ma, mb, mc, mt) (ASMFunction) op_##name,
	BCDEF(BCOPDEF)
#undef BCOPDEF
#define FFOPDEF(name) (ASMFunction) op_ff_##name,
		FFASMDEF(FFOPDEF)
#undef FFOPDEF
			(ASMFunction) op_INSHOOK,
	(ASMFunction)op_RETHOOK, (ASMFunction)op_CALLHOOK, (ASMFunction)op_PROFHOOK};

// -- Entry point --------------------------------------------------------------

VMCONV int lj_vm_run_call(lua_State *L) {
	const ASMFunction *disp = L2GG(L)->dispatch;
	TValue *base = L->base;
	const TValue *kbase = NULL;
	const BCIns *pc = FUNCPC(CURFUNC());
	BCIns ins = *pc++;
	// Dispatch the function header.
	return ((VMHandler *)disp[bc_op(ins)])VMPASS((VMOpnd)bc_a(ins), (VMOpnd)(L->top - base) + 1);
}

VMCONV int lj_vm_run_ret(lua_State *L, TValue *o) {
	const ASMFunction *disp = L2GG(L)->dispatch;
	TValue *base = L->base;
	const TValue *kbase = NULL;
	const BCIns *pc = FRAMEPC(base);
	return op_RETURN VMPASS((VMOpnd)(o - base), (VMOpnd)(L->top - o) + 1);
}

VMCONV int lj_vm_run_err(lua_State *L) {
	const ASMFunction *disp = L2GG(L)->dispatch;
	TValue *base = L->base;
	const TValue *kbase = NULL;
	const BCIns *pc = FRAMEPC(base);
	setboolV(base - 1, 0);
	return op_RETURN VMPASS((VMOpnd)-1, 3);
}

#else

// This copy never looks at hooks.
#define VM_HOOKS   0
#define VMRUN_NAME vm_run_fast
#include "vm/interp/loop.h"

#if LJ_HASHOOK
#define VM_HOOKS   1
#define VMRUN_NAME vm_run_hook
#include "vm/interp/loop.h"
#endif

// -- Entry point --------------------------------------------------------------

int lj_vm_run(lua_State *L, int how, TValue *o) {
	VMRun r;
	TValue *base = L->base;
	global_State *g = G(L);
	int status;
	r.L = L;
	r.kbase = NULL;
	r.ra = 0;
	if (how == LJ_VMRUN_CALL) {
		r.pc = FUNCPC(CURFUNC());
		r.rd = (VMOpnd)(L->top - base) + 1;
		r.how = VMRUN_ENTER;
	} else {
		r.pc = FRAMEPC(base);
		r.how = VMRUN_RET;
		if (how == LJ_VMRUN_RET) {
			r.ra = (VMOpnd)(o - base);
			r.rd = (VMOpnd)(L->top - o) + 1;
		} else {
			setboolV(base - 1, 0);
			r.ra = (VMOpnd)-1;
			r.rd = 3;
		}
	}
#if LJ_HASHOOK
#define VMRUN(r) (LJ_UNLIKELY(g->dispatchmode) ? vm_run_hook((r)) : vm_run_fast((r)))
#else
#define VMRUN(r) (UNUSED(g), vm_run_fast((r)))
#endif
	// Two calls, since wasm-opt inlines functions with a single caller.
	status = VMRUN(&r);
	while (LJ_UNLIKELY(status == VMRUN_AGAIN))
		status = VMRUN(&r);
#undef VMRUN
	return status;
}

#endif
