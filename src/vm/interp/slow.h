// Interpreter: slow paths and hooks. All of them are real functions.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "vm/interp/operand.h"

// -- Slow paths ---------------------------------------------------------------

// Slow paths complete the current instruction. They return the PC of the
// next instruction with the current base in L->base. Or they return NULL,
// if a function needs to be called: then L->base is the new base, L->top the
// end of the arguments and the frame link has already been stored.

// Prepare a call to the function below NB. OBASE is the base of the caller.
static const BCIns *vm_docall(lua_State *L, TValue *obase, TValue *nb, MSize nargs, uint64_t link) {
	if (LJ_UNLIKELY(!tvisfunc(nb - 2))) {
		L->base = obase;
		vm_savepc(L, (const BCIns *)(uintptr_t)link);
		lj_meta_call(L, nb - 2, nb + nargs);
		nargs++;
	}
	nb[-1].u64 = link;
	L->base = nb;
	L->top = nb + nargs;
	return NULL;
}

// Call metamethod. The continuation has already been stored.
static const BCIns *vm_callmeta(lua_State *L, const BCIns *pc, TValue *nb, MSize nargs) {
	TValue *base = L->base;
	nb[-3].u64 = (uint64_t)(uintptr_t)pc;
	return vm_docall(L, base, nb, nargs, (uint64_t)((char *)nb - (char *)base) + FRAME_CONT);
}

// Resolve call again after a function wants to tail call BASE[-2].
static const BCIns *vm_calltail(lua_State *L, TValue *base, MSize nargs, uint64_t link) {
	TValue *obase;
	if ((link & FRAME_TYPE) == FRAME_LUA)
		obase = base - (PC_RA((uintptr_t)link) + 2);
	else
		obase = (TValue *)((char *)base - (link & ~(uint64_t)FRAME_TYPEP));
	return vm_docall(L, obase, base, nargs, link);
}

static VM_COLD const BCIns *vm_tget(VMSLOWARGS) {
	BCIns ins = pc[-1];
	cTValue *o, *k, *v;
	TValue tvk;
	UNUSED(rd);
	switch (bc_op(ins)) {
	case BC_GGET: {
		TValue *tvo = &G(L)->tmptv;
		settabV(L, tvo, tabref(CURFUNC()->l.env));
		o = tvo;
		setstrV(L, &tvk, KSTR(bc_d(ins)));
		k = &tvk;
		break;
	}
	case BC_TGETS:
		o = base + bc_b(ins);
		setstrV(L, &tvk, KSTR(bc_c(ins)));
		k = &tvk;
		break;
	case BC_TGETB:
		o = base + bc_b(ins);
		setnumV(&tvk, (lua_Number)bc_c(ins));
		k = &tvk;
		break;
	default:
		o = base + bc_b(ins);
		k = base + bc_c(ins);
		break;
	}
	L->base = base;
	vm_savepc(L, pc);
#if LJ_HASFFI
	if (tviscdata(o) || tvisudata(o)) {
		int res = lj_cdata_tget(L, base + bc_a(ins), o, k);
		if (res) {
			if (res > 1)
				lj_gc_check_fixtop(L);
			return pc;
		}
	}
#endif
	v = lj_meta_tget(L, o, k);
	if (v) {
		base = L->base;
		copyTV(L, base + bc_a(ins), v);
		return pc;
	}
	return vm_callmeta(L, pc, L->top, 2);
}

static VM_COLD const BCIns *vm_tset(VMSLOWARGS) {
	BCIns ins = pc[-1];
	cTValue *o, *k;
	TValue *v;
	TValue tvk;
	UNUSED(rd);
	switch (bc_op(ins)) {
	case BC_GSET: {
		TValue *tvo = &G(L)->tmptv;
		settabV(L, tvo, tabref(CURFUNC()->l.env));
		o = tvo;
		setstrV(L, &tvk, KSTR(bc_d(ins)));
		k = &tvk;
		break;
	}
	case BC_TSETS:
		o = base + bc_b(ins);
		setstrV(L, &tvk, KSTR(bc_c(ins)));
		k = &tvk;
		break;
	case BC_TSETB:
		o = base + bc_b(ins);
		setnumV(&tvk, (lua_Number)bc_c(ins));
		k = &tvk;
		break;
	default:
		o = base + bc_b(ins);
		k = base + bc_c(ins);
		break;
	}
	L->base = base;
	vm_savepc(L, pc);
#if LJ_HASFFI
	if (tviscdata(o) && lj_cdata_tset(L, o, k, base + bc_a(ins)))
		return pc;
#endif
	if (tvisstr(k) && tvistab(o)) {
		GCtab *mt = tabref(tabV(o)->metatable);
		if (!mt || (mt->nomm & (1u << MM_newindex))) {
			// Without __newindex the fast path stores to all existing keys.
			copyTV(L, lj_tab_newkey(L, tabV(o), k), base + bc_a(ins));
			return pc;
		}
	}
	v = lj_meta_tset(L, o, k);
	base = L->base;
	if (v) {
		// NOBARRIER: lj_meta_tset ensures the table is not black.
		copyTV(L, v, base + bc_a(ins));
		return pc;
	}
	copyTV(L, L->top + 2, base + bc_a(ins));
	return vm_callmeta(L, pc, L->top, 3);
}

static VM_COLD const BCIns *vm_tgetr(VMSLOWARGS) {
	BCIns ins = pc[-1];
	GCtab *t = tabV(base + bc_b(ins));
	cTValue *v = lj_tab_getinth(t, vm_num2int(numV(base + bc_c(ins))));
	UNUSED(kbase);
	UNUSED(rd);
	if (v)
		copyTV(L, base + bc_a(ins), v);
	else
		setnilV(base + bc_a(ins));
	L->base = base;
	return pc;
}

static VM_COLD const BCIns *vm_tsetr(VMSLOWARGS) {
	BCIns ins = pc[-1];
	GCtab *t = tabV(base + bc_b(ins));
	int32_t k = vm_num2int(numV(base + bc_c(ins)));
	UNUSED(kbase);
	UNUSED(rd);
	L->base = base;
	vm_savepc(L, pc);
	lj_gc_anybarriert(L, t);
	TValue *v = (uint32_t)k < t->asize ? arrayslot(t, k) : lj_tab_setinth(L, t, k);
	copyTV(L, v, L->base + bc_a(ins));
	return pc;
}

static VM_COLD const BCIns *vm_tsetm(VMSLOWARGS) {
	TValue *o = base + bc_a(pc[-1]);
	GCtab *t = tabV(o - 1);
	uint32_t i = kbase[rd].u32.lo, n = L->multres - 1;
	L->base = base;
	if (n) {
		if (i + n > t->asize) {
			vm_savepc(L, pc);
			lj_tab_reasize(L, t, i + n);
			o = L->base + bc_a(pc[-1]);
		}
		lj_gc_anybarriert(L, t);
		TValue *d = arrayslot(t, i);
		do {
			copyTV(L, d, o);
			d++;
			o++;
		} while (--n);
	}
	return pc;
}

// Conditional branch for comparisons. PC points to the JMP.
static LJ_AINLINE const BCIns *vm_condbranch(const BCIns *pc, int cond) {
	return cond ? pc + 1 + bc_j(*pc) : pc + 1;
}

// Finish comparison. The metamethod handler returned 0, 1 or a new base.
static const BCIns *vm_condres(lua_State *L, const BCIns *pc, TValue *res) {
	if ((uintptr_t)res > 1)
		return vm_callmeta(L, pc, res, 2);
	return vm_condbranch(pc, (int)(uintptr_t)res);
}

static VM_COLD const BCIns *vm_comp(VMSLOWARGS) {
	BCIns ins = pc[-1];
	TValue *o1 = base + bc_a(ins), *o2 = base + bc_d(ins);
	UNUSED(kbase);
	UNUSED(rd);
	L->base = base;
	if (tvisnum(o1) && tvisnum(o2)) // At least one of them is a NaN.
		return vm_condbranch(pc, bc_op(ins) & 1);
	vm_savepc(L, pc);
	return vm_condres(L, pc, lj_meta_comp(L, o1, o2, bc_op(ins)));
}

static VM_COLD const BCIns *vm_equal(VMSLOWARGS) {
	BCIns ins = pc[-1];
	TValue *o1 = base + bc_a(ins), *o2 = base + bc_d(ins);
	UNUSED(kbase);
	UNUSED(rd);
	L->base = base;
	vm_savepc(L, pc);
	return vm_condres(L, pc, lj_meta_equal(L, gcV(o1), gcV(o2), bc_op(ins) & 1));
}

static VM_COLD const BCIns *vm_equal_cd(VMSLOWARGS) {
	UNUSED(kbase);
	UNUSED(rd);
	L->base = base;
#if LJ_HASFFI
	vm_savepc(L, pc);
	return vm_condres(L, pc, lj_meta_equal_cd(L, pc[-1]));
#else
	return vm_condbranch(pc, bc_op(pc[-1]) & 1);
#endif
}

static VM_COLD const BCIns *vm_istype(VMSLOWARGS) {
	UNUSED(kbase);
	L->base = base;
	vm_savepc(L, pc);
	lj_meta_istype(L, bc_a(pc[-1]), (BCReg)rd);
	return pc;
}

static VM_COLD const BCIns *vm_arith(VMSLOWARGS) {
	BCIns ins = pc[-1];
	BCOp op = bc_op(ins);
	MMS mm = bcmode_mm(op);
	cTValue *b, *c;
	UNUSED(rd);
	if (op == BC_UNM) {
		b = c = base + bc_d(ins);
	} else if (op >= BC_ADDVN && op <= BC_MODVN) {
		b = base + bc_b(ins);
		c = kbase + bc_c(ins);
	} else if (op >= BC_ADDNV && op <= BC_MODNV) {
		b = kbase + bc_c(ins);
		c = base + bc_b(ins);
	} else {
		b = base + bc_b(ins);
		c = base + bc_c(ins);
	}
	L->base = base;
	vm_savepc(L, pc);
	if (mm == MM_div && bc_isx(*pc)) { // Floor division is a pair.
		mm = MM_idiv;
		ins = *pc++;
	}
	TValue *res = lj_meta_arith(L, base + bc_a(ins), b, c, mm);
	return res ? vm_callmeta(L, pc, res, 2) : pc;
}

static VM_COLD const BCIns *vm_bitop(VMSLOWARGS) {
	BCIns ins = pc[-1];
	BCOp op = bc_op(ins);
	cTValue *b = base + (op == BC_BNOT ? bc_d(ins) : bc_b(ins));
	cTValue *c = base + (op == BC_BNOT ? bc_d(ins) : bc_c(ins));
	UNUSED(kbase);
	UNUSED(rd);
	L->base = base;
	vm_savepc(L, pc);
	TValue *res = lj_meta_bitop(L, base + bc_a(ins), b, c, op);
	return res ? vm_callmeta(L, pc, res, 2) : pc;
}

static VM_COLD const BCIns *vm_len(VMSLOWARGS) {
	TValue *o = base + rd, *res;
	UNUSED(kbase);
	L->base = base;
	vm_savepc(L, pc);
	res = lj_meta_len(L, o);
	if (res)
		return vm_callmeta(L, pc, res, 2);
	// Only for LJ_52: a table without __len.
	setintV(L->base + bc_a(pc[-1]), (int32_t)lj_tab_len(tabV(L->base + rd)));
	return pc;
}

// Concatenate (part of) the operands. Also used by the continuation.
static const BCIns *vm_docat(lua_State *L, const BCIns *pc, TValue *top, int left) {
	vm_savepc(L, pc);
	TValue *res = lj_meta_cat(L, top, left);
	if (res)
		return vm_callmeta(L, pc, res, 2);
	copyTV(L, L->base + PC_RA(pc), L->base + PC_RB(pc));
	return pc;
}

static LJ_NOINLINE const BCIns *vm_cat(VMSLOWARGS) {
	BCReg rb = (BCReg)(rd >> 8), rc = (BCReg)(rd & 0xff);
	UNUSED(kbase);
	L->base = base;
	return vm_docat(L, pc, base + rc, (int)(rc - rb));
}

static VM_COLD const BCIns *vm_barrieruv(VMSLOWARGS) {
	GCupval *uv = &gcref(CURFUNC()->l.uvptr[bc_a(pc[-1])])->uv;
	UNUSED(kbase);
	UNUSED(rd);
	L->base = base;
	if (tviswhite(uvval(uv)))
		lj_gc_barrieruv(G(L), uvval(uv));
	return pc;
}

static VM_COLD const BCIns *vm_uclo(VMSLOWARGS) {
	UNUSED(kbase);
	L->base = base;
	lj_func_closeuv(L, base + bc_a(pc[-1]));
	return pc + ((ptrdiff_t)rd - BCBIAS_J);
}

static LJ_NOINLINE const BCIns *vm_fnew(VMSLOWARGS) {
	L->base = base;
	vm_savepc(L, pc);
	GCfunc *fn = lj_func_newL_gc(L, (GCproto *)vm_kgc(kbase, rd), &CURFUNC()->l);
	setfuncV(L, L->base + bc_a(pc[-1]), fn);
	return pc;
}

static LJ_NOINLINE const BCIns *vm_tnew(VMSLOWARGS) {
	uint32_t asize = (uint32_t)rd & 0x7ff;
	UNUSED(kbase);
	L->base = base;
	vm_savepc(L, pc);
	lj_gc_check_fixtop(L);
	if (asize == 0x7ff)
		asize = 0x801;
	GCtab *t = lj_tab_new(L, asize, (uint32_t)rd >> 11);
	settabV(L, L->base + bc_a(pc[-1]), t);
	return pc;
}

static LJ_NOINLINE const BCIns *vm_tdup(VMSLOWARGS) {
	L->base = base;
	vm_savepc(L, pc);
	lj_gc_check_fixtop(L);
	GCtab *t = lj_tab_dup(L, (GCtab *)vm_kgc(kbase, rd));
	settabV(L, L->base + bc_a(pc[-1]), t);
	return pc;
}

// Create the table for a named vararg parameter.
static VM_COLD const BCIns *vm_vargt(VMSLOWARGS) {
	UNUSED(kbase);
	L->base = base;
	vm_savepc(L, pc);
	lj_gc_check_fixtop(L);
	base = L->base;
	// May be above base-2, if there were less arguments than parameters.
	TValue *v = (TValue *)((char *)base - (base[-1].u64 - FRAME_VARG)) + (rd & 0xff);
	TValue *ve = base - 2;
	ptrdiff_t n = v < ve ? ve - v : 0;
	GCtab *t = lj_tab_new_ah(L, (uint32_t)n, 1);
	// NOBARRIER: The table is new (marked white).
	setintV(lj_tab_setstr(L, t, lj_str_newlit(L, "n")), (int32_t)n);
	for (ptrdiff_t i = 0; i < n; i++)
		copyTV(L, arrayslot(t, i + 1), &v[i]);
	settabV(L, base + bc_a(pc[-1]), t);
	return pc;
}

static VM_COLD const BCIns *vm_for(VMSLOWARGS) {
	TValue *o = base + bc_a(pc[-1]);
	UNUSED(kbase);
	L->base = base;
	vm_savepc(L, pc);
	lj_meta_for(L, o);
	lua_Number idx = numV(o);
	lua_Number stop = numV(o + 1);
	setnumV(o + 3, idx);
	if (!(o[2].it64 >= 0 ? idx <= stop : stop <= idx))
		pc += (ptrdiff_t)rd - BCBIAS_J;
	return pc;
}

// Grow stack to store all varargs.
static VM_COLD const BCIns *vm_growvarg(VMSLOWARGS) {
	BCReg ra = bc_a(pc[-1]);
	MSize i, n = L->multres - 1;
	UNUSED(kbase);
	L->base = base;
	L->top = base + ra;
	vm_savepc(L, pc);
	lj_state_growstack(L, n);
	base = L->base;
	TValue *o = base + ra;
	TValue *v = (TValue *)((char *)base - (base[-1].u64 - FRAME_VARG)) + (rd & 0xff);
	for (i = 0; i < n; i++)
		copyTV(L, &o[i], &v[i]);
	return pc;
}

// Grow stack at a function header, then retry the call.
static VM_COLD const BCIns *vm_growf(VMSLOWARGS) {
	UNUSED(kbase);
	L->base = base;
	L->top = base + rd - 1;
	vm_savepc(L, pc + 1); // Must point after first instruction.
	lj_state_growstack(L, bc_a(pc[-1]));
	return NULL;
}

static VM_COLD const BCIns *vm_growc(VMSLOWARGS) {
	UNUSED(pc);
	UNUSED(kbase);
	L->base = base;
	L->top = base + rd - 1;
	lj_state_growstack(L, LUA_MINSTACK);
	return NULL;
}

static VM_COLD const BCIns *vm_call(VMSLOWARGS) {
	UNUSED(kbase);
#if LJ_HASFFI
	if (tviscdata(base + bc_a(pc[-1])))
		lj_cdata_checkfast(G(L));
#endif
	return vm_docall(L, base, base + bc_a(pc[-1]) + 2, (MSize)rd - 1, (uint64_t)(uintptr_t)pc);
}

static VM_COLD const BCIns *vm_callt(VMSLOWARGS) {
	TValue *o = base + bc_a(pc[-1]);
	MSize i, nargs = (MSize)rd; // Includes the called object.
	UNUSED(kbase);
	L->base = base;
	vm_savepc(L, pc);
	lj_meta_call(L, o, o + 2 + rd - 1);
	uint64_t link = base[-1].u64;
	if ((link & FRAME_TYPEP) == FRAME_VARG)
		base = (TValue *)((char *)base - (link - FRAME_VARG));
	copyTV(L, base - 2, o);
	for (i = 0; i < nargs; i++)
		copyTV(L, &base[i], &o[i + 2]);
	L->base = base;
	L->top = base + nargs;
	return NULL;
}

// Fast function wants a tail call. PC holds the frame link.
static VM_COLD const BCIns *vm_fftailcall(VMSLOWARGS) {
	UNUSED(kbase);
	return vm_calltail(L, base, (MSize)rd - 1, (uint64_t)(uintptr_t)pc);
}

// Fast function wants to call the function below L->top. The other values
// are: BASE = base of the fast function, PC = frame link.
static VM_COLD const BCIns *vm_ffcall(VMSLOWARGS) {
	UNUSED(kbase);
	return vm_docall(L, base, L->top, (MSize)rd - 1, (uint64_t)(uintptr_t)pc);
}

// Return from a metamethod through a continuation. BASE = meta base,
// PC = frame link, L->top = first result (must exist).
static VM_COLD const BCIns *vm_cont(VMSLOWARGS) {
	TValue *mbase = base, *o = L->top;
	uint64_t cont = mbase[-4].u64;
	const BCIns *cpc = (const BCIns *)(uintptr_t)mbase[-3].u64;
	UNUSED(kbase);
	UNUSED(rd);
	base = (TValue *)((char *)base - ((uintptr_t)pc & ~(uintptr_t)FRAME_TYPEP));
	L->base = base;
	switch (cont) {
	case LJ_CONT_TAILCALL: // Tail call from C function.
		return vm_calltail(L, base, (MSize)(mbase - base) - 4, (uint64_t)(uintptr_t)cpc);
	case LJ_CONT_CAT: {
		int left = (int)((mbase - 4) - (base + PC_RB(cpc)));
		if (left) {
			copyTV(L, mbase - 4, o);
			return vm_docat(L, cpc, mbase - 4, left);
		}
		copyTV(L, base + PC_RA(cpc), o);
		return cpc;
	}
	case LJ_CONT_RA: copyTV(L, base + PC_RA(cpc), o); return cpc;
	case LJ_CONT_CONDT: return vm_condbranch(cpc, tvistruecond(o));
	case LJ_CONT_CONDF: return vm_condbranch(cpc, !tvistruecond(o));
	default: lj_assertL(cont == LJ_CONT_NOP, "bad continuation"); return cpc;
	}
}

// Return to C. O = first result, LINK = frame type and delta.
static VM_COLD int vm_leave(lua_State *L, TValue *base, TValue *o, MSize nres1, uint64_t link) {
	CFrame *cf = (CFrame *)cframe_raw(L->cframe);
	TValue *d = base - 2;
	MSize i, want = (MSize)cf->nres;
	setvmstate(G(L), C);
	L->base = (TValue *)((char *)base - (link & ~(uint64_t)FRAME_TYPEP));
	for (i = 1; i < nres1; i++) {
		copyTV(L, d, o);
		d++;
		o++;
	}
	if (nres1 > want) {
		if (want)
			d -= nres1 - want; // Unless LUA_MULTRET+1.
	} else {
		for (; nres1 < want; nres1++) {
			// Corner case: need to grow stack for filling up results.
			// This can happen if:
			// - A C function grows the stack (a lot).
			// - The GC shrinks the stack in between.
			// - A return back from a lua_call() with (high) nresults adjustment.
			if (LJ_UNLIKELY(d + 2 > tvref(L->maxstack))) {
				L->top = d + 2;
				lj_state_growstack(L, want);
				d = L->top - 2;
			}
			setnilV(d);
			d++;
		}
	}
	L->top = d;
	L->cframe = cf->prev;
	return LUA_OK;
}

#if LJ_HASFFI
// Return from FFI callback. O = first result (must exist).
static VM_COLD int vm_leave_callback(lua_State *L, TValue *base, TValue *o, uint64_t link) {
	CTState *cts = ctype_cts(L);
	setvmstate(G(L), C);
	cts->L = L;
	L->base = (TValue *)((char *)base - (link & ~(uint64_t)FRAME_TYPEP));
	L->top = base;
	lj_ccallback_leave(cts, o);
	return LUA_OK;
}
#endif

// GC step for fast functions. Returns new base.
static VM_COLD TValue *vm_ffgcstep(lua_State *L, TValue *base, const BCIns *pc, VMOpnd rd) {
	L->base = base;
	L->top = base + rd - 1;
	vm_savepc(L, pc); // Redundant (but a defined value).
	lj_gc_step(L);
	return L->base;
}

// Resume coroutine. Returns 0 for the fallback or nresults+1.
static LJ_AINLINE VMOpnd vm_coresume(
	lua_State *L, lua_State *co, TValue *base, VMOpnd rd, int wrap) {
	global_State *g = G(L);
	TValue *o = co->top, *src;
	MSize i, n = (MSize)rd - (wrap ? 1 : 2); // Number of arguments.
	int status;
	vm_savepc(L, FRAMEPC(base));
	if (co->cframe != NULL || co->status > LUA_YIELD)
		return 0;
	if (co->status == LUA_OK) {
		if (o == co->base)
			return 0; // Check for presence of initial func.
		if (o + 1 + n > tvref(co->maxstack))
			return 0;
		copyTV(L, o, o - 1); // Move initial function up.
		o++;
	} else if (o + n > tvref(co->maxstack)) {
		return 0;
	}
	co->top = o + n;
	src = wrap ? base : base + 1; // Keep resumed thread in stack for GC.
	L->base = base;
	L->top = src;
	for (i = 0; i < n; i++)
		copyTV(L, &o[i], &src[i]);
	status = lj_vm_resume(co, o, 0, 0);
	base = L->base;
	setgcref(g->cur_L, obj2gco(L));
	setvmstate(g, INTERP);
	if (status <= LUA_YIELD) {
		n = (MSize)(co->top - co->base);
		if (LJ_UNLIKELY(base + n > tvref(L->maxstack))) {
			// Handle stack expansion on return from yield.
			lj_state_growstack(L, n);
			base = L->base;
		}
		src = co->base;
		co->top = src; // Clear coroutine stack.
		for (i = 0; i < n; i++)
			copyTV(L, &base[i], &src[i]);
		if (wrap)
			return n + 1;
		setboolV(base - 1, 1); // Prepend true to results.
		return n + 2;
	}
	if (wrap)
		lj_ffh_coroutine_wrap_err(L, co); // Does not return.
	setboolV(base - 1, 0);                // Prepend false to results.
	co->top--;                            // Clear error from coroutine stack.
	copyTV(L, base, co->top);
	return 3;
}

// -- Hooks --------------------------------------------------------------------

#if LJ_VM_TAIL || LJ_HASHOOK

// All hook handlers return the new base.

// Instruction and line hooks.
static VM_COLD TValue *vm_inshook(lua_State *L, TValue *base, const BCIns *pc) {
	global_State *g = G(L);
	if (!hook_active(g) && (g->hookmask & (LUA_MASKLINE | LUA_MASKCOUNT)) &&
		(--g->hookcount == 0 || (g->hookmask & LUA_MASKLINE))) {
		L->base = base;
		// C frame must hold the _previous_ PC. The callee updates it with PC.
		lj_dispatch_ins(L, pc);
		base = L->base;
	}
	return base;
}

// Return hooks.
static VM_COLD TValue *vm_rethook(lua_State *L, TValue *base, const BCIns *pc) {
	if (!hook_active(G(L))) {
		L->base = base;
		lj_dispatch_ins(L, pc);
		base = L->base;
	}
	return base;
}

// Call hooks. Returns the new number of arguments in L->top - base.
static VM_COLD TValue *vm_callhook(lua_State *L, TValue *base, const BCIns *pc, VMOpnd rd) {
	vm_savepc(L, pc);
	L->base = base;
	L->top = base + rd - 1;
	lj_dispatch_call(L);
	vm_savepc(L, NULL); // Invalidate for subsequent line hook.
	return L->base;
}

// Profiler hook. HOOK_PROFILE is off afterwards.
static VM_COLD TValue *vm_profhook(lua_State *L, TValue *base, const BCIns *pc) {
#if LJ_HASPROFILE
	L->base = base;
	lj_dispatch_profile(L, pc);
	base = L->base;
#else
	UNUSED(L);
	UNUSED(pc);
#endif
	return base;
}

#endif

// Slow paths of instructions.
// clang-format off
#define VMSLOWINSDEF(_) \
  _(tget) _(tset) _(tgetr) _(tsetr) _(comp) _(equal) _(equal_cd) _(istype) \
  _(arith) _(bitop) _(len) _(barrieruv) _(uclo) _(for) _(growvarg)
// clang-format on
// Slow paths of calls. RD = nargs+1.
#define VMSLOWCALLDEF(_) _(call) _(callt)
// Slow paths of function headers, fast functions and returns.
#define VMSLOWFUNCDEF(_) _(growf) _(growc) _(fftailcall) _(ffcall) _(cont)
