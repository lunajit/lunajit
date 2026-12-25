// Interpreter: function with the big switch. A template with these parameters:
//   VM_HOOKS    check for hooks before every instruction
//   VMRUN_NAME  name of the function
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#if VM_ONEFETCH
#define VMHEADER(op, label) \
	label:
#else
#define VMHEADER(op, label) \
	case op: \
	label: \
		__attribute__((unused));
#endif
static LJ_NOINLINE int VMRUN_NAME(VMRun *r) {
	lua_State *L = r->L;
	TValue *base = L->base;
	const TValue *kbase = r->kbase;
	const BCIns *pc = r->pc;
	global_State *gl = G(L);
	VMOpnd ra, rd = r->rd;
	VMOpnd op;
	int skiphook = 0;
#if LJ_TARGET_WASM
	const Node *hn; // Search for a string key in a hash chain.
	const GCstr *hs;
	GCtab *ht;
#endif
#if LJ_VM_REENTER
	r->budget = LJ_VM_REENTER;
#endif
	UNUSED(skiphook);
	switch (r->how) {
	case VMRUN_NEXT: break;
	case VMRUN_REDO:
		pc--;
		skiphook = 1;
		if (bc_op(*pc) >= GG_LEN_SDISP)
			pc = &vm_entry[2];
		break;
	case VMRUN_ENTER: pc = &vm_entry[2]; break;
	case VMRUN_RET: pc = &vm_entry[0]; break;
	default: pc = &vm_entry[1]; break;
	}
	NEXT;
switchcopy:
	L->base = base;
	r->pc = pc;
	r->kbase = kbase;
	return VMRUN_AGAIN;
// Return from a slow path.
#define SLOWRET(enter_) \
	CALLLOAD(); \
	base = L->base; \
	if (LJ_LIKELY(pc != NULL)) { \
		MODECHECK(VMRUN_NEXT); \
		NEXT; \
	} \
	rd = (VMOpnd)(L->top - base) + 1; \
	kbase = vm_kbase_below(base, kbase); \
	pc = FUNCPC(CURFUNC()); \
	MODECHECK(VMRUN_ENTER); \
	enter_
slowret:
	SLOWRET(ENTER);
slowfuncret:
	SLOWRET(ENTERAGAIN);
#undef SLOWRET
fetch:
	__attribute__((unused));
	// The handlers increment the PC. Otherwise both values would be live.
	op = *(const uint8_t *)pc;
#if VM_HOOKS
	if (op >= VMOP_RETURN) {
		// Keep SKIPHOOK for VMOP_ENTER.
	} else if (skiphook) {
		skiphook = 0;
	} else {
		uint32_t mode = *(volatile uint8_t *)&gl->dispatchmode;
		if (mode == 0) {
			pc++;
			SWITCHCOPY(VMRUN_REDO);
		} else if ((mode & DISPMODE_PROF)) {
			base = vm_profhook(L, base, pc + 1);
			NEXT; // Dispatch again. Another hook may still be active.
		} else if ((mode & DISPMODE_INS)) {
			if (LJ_LIKELY(gl->hookmask == LUA_MASKCOUNT && gl->hookcount != 1))
				gl->hookcount--;
			else
				base = vm_inshook(L, base, pc + 1);
		} else if ((mode & DISPMODE_RET) && bc_isret((BCOp)op)) {
			base = vm_rethook(L, base, pc + 1);
		}
	}
#endif
execute:
	__attribute__((unused));
	switch (op) {
#include "vm/interp/ops.h"
// Must follow the bytecode instructions, since calls between both are hot.
#include "vm/interp/fastfunc.h"

	// Pseudo-instructions, see above.
	case VMOP_RETURN:
		pc = r->pc;
		ra = r->ra;
		rd = r->rd;
		goto op_RETURN;
	case VMOP_FFRES:
		pc = r->pc;
		rd = r->rd;
		goto op_FFRES;
	case VMOP_ENTER:
		pc = r->pc;
		if (r->how == VMRUN_REDO)
			pc--;
		rd = r->rd;
		ENTER;

	default: lj_assertL(0, "bad bytecode instruction"); __builtin_trap();
	}

#if LJ_TARGET_WASM
tgetstr_next:
	while ((hn = nextnode(hn))) {
		if (LJ_LIKELY(ISKEY(hn, k, hs))) {
			uint64_t v = hn->val.u64;
			if (LJ_UNLIKELY(v == NILV))
				break;
			base[ra].u64 = v;
			NEXT;
		}
	}
tgetstr_nil:
	if (LJ_LIKELY(NOMM(tabref(ht->metatable), MM_index))) {
		base[ra].u64 = NILV;
		NEXT;
	}
	if (PC_OP(pc) == BC_TGETS)
		JUMPOP(TGETINDEX);
	SLOW(tget);

tsetstr_next:
	do {
		if (!(hn = nextnode(hn)))
			SLOW(tset);
	} while (LJ_UNLIKELY(!ISKEY(hn, k, hs)));
tsetstr_nil:
	if (LJ_UNLIKELY(hn->val.u64 == NILV) && !NOMM(tabref(ht->metatable), MM_newindex))
		SLOW(tset);
	if (LJ_UNLIKELY(isblack(obj2gco(ht))))
		lj_gc_barrierback(gl, ht);
	((Node *)hn)->val = base[ra];
	NEXT;
#endif

#define VMSLOW(name, decode, cont) \
	slow_##name : __attribute__((unused)); \
	decode; \
	CALLSAVE(); \
	pc = vm_##name(L, base, CALLPC(), kbase, rd); \
	goto cont;
#define VMSLOWINS(name)  VMSLOW(name, DECODE(), slowret)
#define VMSLOWCALL(name) VMSLOW(name, (void)0, slowret)
#define VMSLOWFUNC(name) VMSLOW(name, (void)0, slowfuncret)
	VMSLOWINSDEF(VMSLOWINS)
	VMSLOWCALLDEF(VMSLOWCALL)
	VMSLOWFUNCDEF(VMSLOWFUNC)
#undef VMSLOW
#undef VMSLOWINS
#undef VMSLOWCALL
#undef VMSLOWFUNC

#if VM_ONEFETCH
enter: // Dispatch a function header. Keeps RD = nargs+1.
	op = *(const uint8_t *)pc++;
#if VM_HOOKS
	if (skiphook) {
		skiphook = 0;
	} else {
		uint32_t mode = *(volatile uint8_t *)&gl->dispatchmode;
		if (mode == 0)
			SWITCHCOPY(VMRUN_REDO);
		if ((mode & DISPMODE_CALL)) {
			base = vm_callhook(L, base, pc, rd);
			rd = (VMOpnd)(L->top - base) + 1;
		}
	}
#endif
	ra = PC_RA(pc);
	if (LJ_LIKELY(op == BC_FUNCF))
		goto op_FUNCF;
	switch (op) {
	case BC_FUNCV: goto op_FUNCV;
	case BC_FUNCC: goto op_FUNCC;
	case BC_FUNCCW: goto op_FUNCCW;
#define FFENTER(name) \
	case BC__MAX + ASMFF_##name: goto op_ff_##name;
		FFASMDEF(FFENTER)
#undef FFENTER
	default: lj_assertL(0, "bad function header"); __builtin_trap();
	}
#else
enter:
	__attribute__((unused));
	__builtin_unreachable();
#endif
}

#undef VMHEADER
#undef VM_HOOKS
#undef VMRUN_NAME
