// Interpreter: handlers of all bytecode instructions. Included once for every copy
// of the interpreter.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

// -- Comparison ops -----------------------------------------------------------

COMPARE(ISLT, NUMLT(a, b))
COMPARE(ISGE, !NUMLT(a, b))
COMPARE(ISLE, NUMLE(a, b))
COMPARE(ISGT, !NUMLE(a, b))

EQUALV(ISEQV, 0)
EQUALV(ISNEV, 1)
EQUALS(ISEQS, 0)
EQUALS(ISNES, 1)
EQUALN(ISEQN, 0)
EQUALN(ISNEN, 1)
EQUALP(ISEQP, 0)
EQUALP(ISNEP, 1)

// -- Unary test and copy ops --------------------------------------------------

OP(ISTC) {
	TValue v = base[rd];
	if (ISTRUTHY(v.u64)) {
		base[ra] = v;
		TAKEN();
		NEXT;
	}
	pc++;
	NEXT;
}

OP(ISFC) {
	TValue v = base[rd];
	if (!ISTRUTHY(v.u64)) {
		base[ra] = v;
		TAKEN();
		NEXT;
	}
	pc++;
	NEXT;
}

OP(IST) { BRANCH(ISTRUTHY(base[rd].u64)); }
OP(ISF) { BRANCH(!ISTRUTHY(base[rd].u64)); }

OP(ISTYPE) {
	if (LJ_UNLIKELY(rd >= (BCX__MIN << 8))) {
		if (LJ_UNLIKELY((rd >> 8) == BCX_VARGT))
			CALLOUT(vargt);
		base[ra].n = lj_vm_floor(base[rd & 0xff].n);
		NEXT;
	}
	if (LJ_UNLIKELY(TAGOF(base[ra].u64) + (uint32_t)rd != 0))
		SLOW(istype);
	NEXT;
}

OP(ISNUM) {
	if (LJ_UNLIKELY(!ISNUMV(base[ra].u64)))
		SLOW(istype);
	NEXT;
}

// -- Unary ops ----------------------------------------------------------------

OP(MOV) {
	base[ra] = base[rd];
	NEXT;
}

OP(NOT) {
	base[ra].u64 = PRIV(1 + (uint64_t)!ISTRUTHY(base[rd].u64));
	NEXT;
}

OP(UNM) {
	if (LJ_UNLIKELY(!ISNUMV(base[rd].u64)))
		SLOW(arith);
	base[ra].n = NUMNEG(base[rd]);
	NEXT;
}

OP(LEN) {
	GETSTRG(s, base[rd].u64, JUMPOP(LENTAB));
	base[ra].n = (double)(int32_t)s->len;
	NEXT;
}

OPX(LENTAB) {
	GETTAB(t, base[rd].u64, SLOW(len));
#if LJ_52
	if (!NOMM(tabref(t->metatable), MM_len))
		SLOW(len);
#endif
	CALLSAVE();
	CALLSAVEPC();
	MSize len = lj_tab_len(t);
	CALLLOAD();
	CALLLOADPC();
	CALLDECODE();
	base[ra].n = (double)(int32_t)len;
	NEXT;
}

// -- Binary ops ---------------------------------------------------------------

// clang-format off
ARITH(ADD, x + y)
ARITH(SUB, x - y)
ARITH(MUL, x * y)
ARITH(DIV, x / y)
ARITH(MOD, vm_modfloor(x, y))
// clang-format on

OP(POW) {
	LOADNUM2(x, y, &base[RB], &base[RC], SLOW(arith));
	CALLSAVE();
	CALLSAVEPC();
	x = pow(x, y);
	CALLLOAD();
	CALLLOADPC();
	CALLDECODE();
	base[ra].n = x;
	NEXT;
}

OP(CAT) {
	CALLSAVE();
	pc = vm_cat(L, base, pc, kbase, rd);
	CALLLOAD();
	base = L->base;
	if (LJ_LIKELY(pc != NULL)) {
		MODECHECK(VMRUN_NEXT);
		NEXT;
	}
	rd = (VMOpnd)(L->top - base) + 1; // Call __concat metamethod.
	kbase = vm_kbase_below(base, kbase);
	pc = FUNCPC(CURFUNC());
	MODECHECK(VMRUN_ENTER);
	ENTER;
}

// -- Bitwise ops --------------------------------------------------------------

OP(BNOT) {
	const TValue *x = &base[rd];
	if (LJ_UNLIKELY(!ISNUMV(x->u64)))
		SLOW(bitop);
	base[ra].n = (double)(int32_t)~vm_num2bit(x->n);
	NEXT;
}

BITOP(BAND, a &b)
BITOP(BOR, a | b)
BITOP(BXOR, a ^ b)
BITOP(BSHL, a << (b & 31))
BITOP(BSHR, a >> (b & 31))
BITOP(BSAR, (int32_t)a >> (b & 31))

// -- Constant ops -------------------------------------------------------------

OP(KSTR) {
	base[ra].u64 = MKV(KSTR(rd), LJ_TSTR);
	NEXT;
}

OP(KCDATA) {
#if LJ_HASFFI
	base[ra].u64 = MKV(vm_kgc(kbase, rd), LJ_TCDATA);
#endif
	NEXT;
}

OP(KSHORT) {
	base[ra].n = (double)(int16_t)rd;
	NEXT;
}
OP(KNUM) {
	base[ra] = kbase[rd];
	NEXT;
}
OP(KPRI) {
	base[ra].u64 = PRIV(rd);
	NEXT;
}

OP(KNIL) {
	TValue *o = base + ra, *oe = base + rd;
	do {
		o->u64 = NILV;
		o++;
	} while (o <= oe);
	NEXT;
}

// -- Upvalue and function ops -------------------------------------------------

OP(UGET) {
	base[ra] = *uvval(UVPTR(rd));
	NEXT;
}

OP(USETV) {
	GCupval *uv = UVPTR(ra);
	*uvval(uv) = base[rd];
	if (LJ_UNLIKELY(isblack(obj2gco(uv)))) {
		if (uv->closed)
			SLOW(barrieruv);
	}
	NEXT;
}

OP(USETS) {
	GCupval *uv = UVPTR(ra);
	uvval(uv)->u64 = MKV(KSTR(rd), LJ_TSTR);
	if (LJ_UNLIKELY(isblack(obj2gco(uv)))) {
		if (uv->closed)
			SLOW(barrieruv);
	}
	NEXT;
}

OP(USETN) {
	*uvval(UVPTR(ra)) = kbase[rd];
	NEXT;
}
OP(USETP) {
	uvval(UVPTR(ra))->u64 = PRIV(rd);
	NEXT;
}

OP(UCLO) {
	if (gcref(L->openupval) != NULL)
		SLOW(uclo);
	JUMP(rd);
	NEXT;
}

OP(FNEW) { CALLOUT(fnew); }

// -- Table ops ----------------------------------------------------------------

OP(TNEW) { CALLOUT(tnew); }
OP(TDUP) { CALLOUT(tdup); }

OP(GGET) {
	GCtab *t = tabref(CURFUNC()->l.env);
	GCstr *s = KSTR(rd);
	TGETSTR(t, s, SLOW(tget));
}

OP(GSET) {
	GCtab *t = tabref(CURFUNC()->l.env);
	GCstr *s = KSTR(rd);
	TSETSTR(t, s);
}

OP(TGETV) {
	TValue k = base[RC];
	GETTAB(t, base[RB].u64, CDATAOP(TGETCDV, tget));
	int32_t i = vm_num2idx(k.n);
	if (LJ_LIKELY((double)i == k.n))
		TGETINT(t, i, JUMPOP(TGETHASH)); // False for non-numbers.
	if (TAGOF(k.u64) != LJ_TSTR)
		SLOW(tget);
	GCstr *s = STRV(k.u64);
	TGETSTR(t, s, SLOW(tget));
}

// Integer key, which is not in the array part.
OPX(TGETHASH) {
	CALLSAVE();
	CALLSAVEPC();
	cTValue *o = lj_tab_getinth(TABV(base[RB].u64), vm_num2int(base[RC].n));
	CALLLOAD();
	CALLLOADPC();
	CALLDECODE();
	GCtab *t = TABV(base[RB].u64);
	uint64_t v = o ? o->u64 : NILV;
	if (LJ_UNLIKELY(v == NILV) && !NOMM(tabref(t->metatable), MM_index))
		SLOW(tget);
	base[ra].u64 = v;
	NEXT;
}

OP(TGETS) {
	GETTAB(t, base[RB].u64, JUMPOP(TGETBASEMT));
	GCstr *s = KSTR(RC);
	TGETSTR(t, s, JUMPOP(TGETINDEX));
}

// Load a number from cdata. Everything else needs a C call.
#if LJ_HASFFI
#define CDATANUM(key, ofs_) \
	do { \
		GETOBJ(GCcdata, cd, base[RB].u64, LJ_TCDATA, SLOW(tget)); \
		CTState *cts = ctype_ctsG(DISP2G()); \
		const GCstr *name = (key); \
		const CTAccess *a = cdata_access(cts, cd, name); \
		if (LJ_UNLIKELY(a->tag != cdata_accesstag(cd, name) || !cdata_isfast(DISP2G()))) \
			SLOW(tget); \
		if (!cdata_loadnum(&base[ra], a->kind, cdata_accessbase(a, cd) + (ofs_))) \
			SLOW(tget); \
		NEXT; \
	} while (0)

OPX(TGETCDV) {
	TValue k = base[RC];
	int32_t i = vm_num2idx(k.n);
	if (LJ_UNLIKELY((double)i != k.n))
		SLOW(tget);
	CDATANUM(NULL, (ptrdiff_t)i * a->ofs);
}

OPX(TGETCDB) { CDATANUM(NULL, (ptrdiff_t)RC * a->ofs); }

OPX(TGETCDS) { CDATANUM(KSTR(RC), a->ofs); }

// Get a function or constant of a C library, which has been used before.
OPX(TGETCLIB) {
	const GCudata *ud = &((GCobj *)PTRV(base[RB].u64))->ud;
	const GCtab *mt = tabref(ud->metatable);
	if (LJ_LIKELY(ud->udtype == UDTYPE_FFI_CLIB && mt && (mt->nomm & NOMM_CLIB) &&
				  !(DISP2G()->dispatchmode & DISPMODE_SEESCALLS))) {
		const GCstr *s = KSTR(RC);
		const GCtab *t = ((const CLibrary *)uddata(ud))->cache;
		uint64_t v;
		FINDSTR(v, t, s);
		if (LJ_LIKELY(ISCDATAV(v) || ISNUMV(v))) {
			if (ISCDATAV(v)) {
				const GCcdata *cd = &((GCobj *)PTRV(v))->cd;
				if (ctype_isextern(ctype_get(ctype_ctsG(DISP2G()), cd->ctypeid)->info))
					SLOW(tget);
			}
			base[ra].u64 = v;
			NEXT;
		}
	}
	SLOW(tget);
}
#endif

// Method of a string.
OPX(TGETBASEMT) {
#if LJ_HASFFI
	if (ISCDATAV(base[RB].u64))
		JUMPOP(TGETCDS);
	if (TAGOF(base[RB].u64) == LJ_TUDATA)
		JUMPOP(TGETCLIB);
#endif
	const GCstr *s = KSTR(RC), *mmname = mmname_str(DISP2G(), MM_index);
	const GCtab *t = tabref(DISP2G()->gcroot[GCROOT_BASEMT + ~LJ_TSTR]);
	uint64_t v;
	if (LJ_UNLIKELY(TAGOF(base[RB].u64) != LJ_TSTR || !t))
		SLOW(tget);
	FINDSTR(v, t, mmname);
	if (LJ_UNLIKELY(TAGOF(v) != LJ_TTAB))
		SLOW(tget);
	t = TABV(v);
	FINDSTR(v, t, s);
	if (LJ_UNLIKELY(v == NILV))
		SLOW(tget);
	base[ra].u64 = v;
	NEXT;
}

// Follow a chain of __index tables.
OPX(TGETINDEX) {
	const GCtab *t = TABV(base[RB].u64);
	const GCstr *s = KSTR(RC), *mmname = mmname_str(DISP2G(), MM_index);
	uint64_t v;
	for (int loop = 0; loop < LJ_MAX_IDXCHAIN; loop++) {
		const GCtab *mt = tabref(t->metatable);
		if (NOMM(mt, MM_index)) {
			base[ra].u64 = NILV;
			NEXT;
		}
		FINDSTR(v, mt, mmname);
		if (LJ_UNLIKELY(TAGOF(v) != LJ_TTAB))
			break;
		t = TABV(v);
		FINDSTR(v, t, s);
		if (LJ_LIKELY(v != NILV)) {
			base[ra].u64 = v;
			NEXT;
		}
	}
	SLOW(tget);
}

OP(TGETB) {
	GETTAB(t, base[RB].u64, CDATAOP(TGETCDB, tget));
	TGETINT(t, RC, SLOW(tget));
}

OP(TGETR) {
	GCtab *t = TABV(base[RB].u64);
	uint32_t i = (uint32_t)vm_num2int(base[RC].n);
	if (LJ_UNLIKELY(i >= t->asize))
		SLOW(tgetr);
	base[ra] = tvref(t->array)[i];
	NEXT;
}

// Store a number to cdata.
#if LJ_HASFFI
#define CDATASETNUM(key, ofs_) \
	do { \
		GETOBJ(GCcdata, cd, base[RB].u64, LJ_TCDATA, SLOW(tset)); \
		CTState *cts = ctype_ctsG(DISP2G()); \
		const GCstr *name = (key); \
		const CTAccess *a = cdata_access(cts, cd, name); \
		if (LJ_UNLIKELY(a->tag != cdata_accesstag(cd, name) || !cdata_isfast(DISP2G()) || \
						!ISNUMV(base[ra].u64))) \
			SLOW(tset); \
		if (!cdata_storenum(a->kind, cdata_accessbase(a, cd) + (ofs_), base[ra].n)) \
			SLOW(tset); \
		NEXT; \
	} while (0)

OPX(TSETCDV) {
	TValue k = base[RC];
	int32_t i = vm_num2idx(k.n);
	if (LJ_UNLIKELY((double)i != k.n))
		SLOW(tset);
	CDATASETNUM(NULL, (ptrdiff_t)i * a->ofs);
}

OPX(TSETCDB) { CDATASETNUM(NULL, (ptrdiff_t)RC * a->ofs); }

OPX(TSETCDS) { CDATASETNUM(KSTR(RC), a->ofs); }
#endif

OP(TSETV) {
	TValue k = base[RC];
	GETTAB(t, base[RB].u64, CDATAOP(TSETCDV, tset));
	int32_t i = vm_num2idx(k.n);
	if (LJ_LIKELY((double)i == k.n))
		TSETINT(t, i); // False for non-numbers.
	if (TAGOF(k.u64) != LJ_TSTR)
		SLOW(tset);
	GCstr *s = STRV(k.u64);
	TSETSTR(t, s);
}

OP(TSETS) {
	GETTAB(t, base[RB].u64, CDATAOP(TSETCDS, tset));
	GCstr *s = KSTR(RC);
	TSETSTR(t, s);
}

OP(TSETB) {
	GETTAB(t, base[RB].u64, CDATAOP(TSETCDB, tset));
	TSETINT(t, RC);
}

OP(TSETM) { CALLOUT(tsetm); }

OP(TSETR) {
	GCtab *t = TABV(base[RB].u64);
	uint32_t i = (uint32_t)vm_num2int(base[RC].n);
	if (LJ_UNLIKELY(i >= t->asize || isblack(obj2gco(t))))
		SLOW(tsetr);
	tvref(t->array)[i] = base[ra];
	NEXT;
}

// -- Calls and vararg handling ------------------------------------------------

// RD = nargs+1. The header of the called function does the rest.
#define DOCALL() \
	do { \
		GETFUNC(fn, base[ra].u64, CDATAOP(CALLCD, call)); \
		base += ra + 2; \
		base[-1].u64 = (uint64_t)(uintptr_t)pc; \
		pc = FUNCPC(fn); \
		ENTER; \
	} while (0)

#if LJ_HASFFI
// Call a C function: insert the builtin __call and make it the first argument.
OPX(CALLCD) {
	TValue *o = base + ra;
	if (LJ_LIKELY(ISCDATAV(o->u64) && cdata_isfast(DISP2G()))) {
		for (VMOpnd i = rd; i > 1; i--)
			o[i + 1] = o[i];
		o[2] = o[0];
		o[0] = ctype_ctsG(DISP2G())->callfn;
		rd++;
		base = o + 2;
		base[-1].u64 = (uint64_t)(uintptr_t)pc;
		pc = FUNCPC(FUNCV(o[0].u64));
		ENTER;
	}
	SLOW(call);
}
#endif

OP(CALLM) {
	rd = RC + L->multres;
	DOCALL();
}
OP(CALL) {
	rd = RC;
	DOCALL();
}

#define DOCALLT() \
	do { \
		TValue *o = base + ra; \
		uint64_t fv = o->u64, link; \
		VMOpnd i_; \
		GETFUNC(fn, fv, SLOW(callt)); \
		link = base[-1].u64; \
		if (LJ_UNLIKELY((link & FRAME_TYPEP) == FRAME_VARG)) \
			base = (TValue *)((char *)base - (link - FRAME_VARG)); \
		base[-2].u64 = fv; \
		o += 2; \
		for (i_ = 0; i_ + 1 < rd; i_++) \
			base[i_] = o[i_]; \
		if (LJ_UNLIKELY(fn->c.ffid > FF_C)) \
			kbase = vm_kbase_below(base, kbase); \
		pc = FUNCPC(fn); \
		ENTER; \
	} while (0)

OP(CALLMT) {
	rd += L->multres;
	DOCALLT();
}
OP(CALLT) { DOCALLT(); }

OP(ITERC) {
	TValue *o = base + ra;
	o[2] = o[-2];
	o[3] = o[-1];
	o[0] = o[-3];
	rd = 3;
	GETFUNC(fn, o[0].u64, SLOW(call));
	base = o + 2;
	base[-1].u64 = (uint64_t)(uintptr_t)pc;
	pc = FUNCPC(fn);
	ENTER;
}

OP(ITERN) {
	TValue *o = base + ra;
	GCtab *t = TABV(o[-2].u64);
	uint32_t i = o[-1].u32.lo, asize = t->asize;
	LOOPCHECK();
	pc++;
	for (; i < asize; i++) {
		uint64_t v = tvref(t->array)[i].u64;
		if (LJ_LIKELY(v != NILV)) {
			o[1].u64 = v;
			o[0].n = (double)(int32_t)i;
			o[-1].u32.lo = i + 1;
			JUMP(PC_RD(pc));
			NEXT;
		}
	}
	for (i -= asize; i <= t->hmask; i++) {
		const Node *n = &noderef(t->node)[i];
		uint64_t v = n->val.u64;
		if (LJ_LIKELY(v != NILV)) {
			o[0] = n->key;
			o[1].u64 = v;
			o[-1].u32.lo = i + asize + 1;
			JUMP(PC_RD(pc));
			NEXT;
		}
	}
	NEXT;
}

OP(ISNEXT) {
	TValue *o = base + ra;
	const BCIns *target = pc + ((ptrdiff_t)rd - BCBIAS_J);
	if (LJ_LIKELY(TAGOF(o[-3].u64) == LJ_TFUNC && TAGOF(o[-2].u64) == LJ_TTAB &&
				  o[-1].u64 == NILV && FUNCV(o[-3].u64)->c.ffid == FF_next)) {
		o[-1].u64 = (uint64_t)LJ_KEYINDEX << 32; // Initialize control var.
	} else {                                     // Despecialize bytecode if any of the checks fail.
		setbc_op((BCIns *)(uintptr_t)pc - 1, BC_JMP);
		setbc_op((BCIns *)(uintptr_t)target, BC_ITERC);
	}
	pc = target;
	NEXT;
}

OP(VARG) {
	TValue *o = base + ra, *oe;
	// May be above base-2, if there were less arguments than parameters.
	TValue *v = (TValue *)((char *)base - (base[-1].u64 - FRAME_VARG)) + RC;
	TValue *ve = base - 2;
	if (RB) { // Copy a fixed number of varargs.
		oe = o + RB - 1;
		while (o < oe && v < ve)
			*o++ = *v++;
		for (; o < oe; o++)
			o->u64 = NILV;
		NEXT;
	}
	ptrdiff_t n = v < ve ? ve - v : 0;
	L->multres = (uint32_t)n + 1;
	if (LJ_UNLIKELY(o + n > tvref(L->maxstack)))
		SLOW(growvarg);
	while (v < ve)
		*o++ = *v++;
	NEXT;
}

// -- Returns ------------------------------------------------------------------

// RD = nresults+1.
OP(RETM) {
	rd += L->multres;
	JUMPOP(RET);
}

OP(RET) {
	const BCIns *link = FRAMEPC(base);
	VMOpnd n;
	while (LJ_UNLIKELY(((uintptr_t)link & FRAME_TYPE) != FRAME_LUA)) {
		if (((uintptr_t)link & FRAME_TYPEP) != FRAME_VARG) {
			pc = link;
			JUMPOP(RETURN);
		}
		n = ((uintptr_t)link - FRAME_VARG) >> 3;
		base -= n;
		ra += n;
		link = FRAMEPC(base);
	}
	TValue *o = base + ra;
	RETURNLUA(link, o);
}

OP(RET0) {
	const BCIns *link = FRAMEPC(base);
	if (LJ_UNLIKELY(((uintptr_t)link & FRAME_TYPE) != FRAME_LUA))
		JUMPOP(RET);
	if (LJ_UNLIKELY(PC_RB(link) > 1))
		JUMPOP(RET);
	L->multres = 1;
	base -= (size_t)PC_RA(link) + 2;
	SETKBASE();
	pc = link;
	NEXT;
}

OP(RET1) {
	const BCIns *link = FRAMEPC(base);
	if (LJ_UNLIKELY(((uintptr_t)link & FRAME_TYPE) != FRAME_LUA))
		JUMPOP(RET);
	if (LJ_UNLIKELY(PC_RB(link) > 2))
		JUMPOP(RET);
	L->multres = 2;
	base[-2] = base[ra];
	base -= (size_t)PC_RA(link) + 2;
	SETKBASE();
	pc = link;
	NEXT;
}

// General return for any frame type. PC = frame link, RD = nresults+1,
// BASE+RA = first result (RA may be negative).
OPC(RETURN) {
	TValue *o = base + (ptrdiff_t)ra;
	for (;;) {
		uint64_t link = (uint64_t)(uintptr_t)pc;
		if ((link & FRAME_TYPE) == FRAME_LUA) {
			RETURNLUA(pc, o);
		} else if ((link & FRAME_TYPE) == FRAME_C) {
			LEAVE(vm_leave(L, base, o, (MSize)rd, link));
		}
		TValue *pbase = (TValue *)((char *)base - (link & ~(uint64_t)FRAME_TYPEP));
		if ((link & FRAME_P)) { // Return from pcall or xpcall.
			base = pbase;
			pc = FRAMEPC(base); // Prepending may overwrite the pcall frame.
			o--;
			setboolV(o, 1);
			rd++;
		} else if ((link & FRAME_TYPEP) == FRAME_VARG) {
			base = pbase;
			pc = FRAMEPC(base);
		} else {                  // Continuation.
			o[rd - 1].u64 = NILV; // Ensure one valid result.
#if LJ_HASFFI
			if (base[-4].u64 == LJ_CONT_FFI_CALLBACK)
				LEAVE(vm_leave_callback(L, base, o, link));
#endif
			if (base[-4].u64 == LJ_CONT_HOOK) { // Continue from hook yield.
				L->multres = base[-5].u32.lo;   // Restore MULTRES for *M ins.
				pc = (const BCIns *)(uintptr_t)base[-3].u64 + 1;
				base = pbase;
				SETKBASE();
				REDISPATCH;
			}
			L->top = o;
			if (base[-4].u64 != LJ_CONT_TAILCALL)
				kbase = FUNCK(FUNCV(pbase[-2].u64));
			SLOW(cont);
		}
	}
}

// -- Loops and branches -------------------------------------------------------

OP(FORI) {
	TValue *o = base + ra;
	if (LJ_UNLIKELY(!ISNUMV(o[0].u64) || !ISNUMV(o[1].u64) || !ISNUMV(o[2].u64))) SLOW(for);
	FORLOOP(0);
}

OP(FORL) {
	TValue *o = base + ra;
	LOOPCHECK();
	o[0].n += o[2].n;
	FORLOOP(1);
}

OP(ITERL) {
	TValue *o = base + ra;
	LOOPCHECK();
	if (o->u64 != NILV) {
		o[-1] = *o;
		JUMP(rd);
		NEXT;
	}
	NEXT;
}

// Every other loop has one of these.
OP(LOOP) {
	LOOPCHECK();
	NEXT;
}
OP(JMP) {
	JUMP(rd);
	NEXT;
}

// -- Function headers ---------------------------------------------------------

// BASE = new base, RA = framesize, RD = nargs+1.
OPH(FUNCF) {
	const GCproto *pt = PCPROTO(pc - 1);
	if (LJ_UNLIKELY(base + ra > tvref(L->maxstack)))
		SLOW(growf);
	LOOPCHECK();
	kbase = PROTOK(pt);
	for (; LJ_UNLIKELY(rd <= pt->numparams); rd++)
		base[rd - 1].u64 = NILV;
	NEXT;
}

OPH(FUNCV) {
	const GCproto *pt = PCPROTO(pc - 1);
	TValue *nb = base + rd + 1, *o = base;
	if (LJ_UNLIKELY(nb + ra > tvref(L->maxstack)))
		SLOW(growf);
	LOOPCHECK();
	nb[-2] = base[-2];
	nb[-1].u64 = (rd + 1) * 8 + FRAME_VARG;
	kbase = PROTOK(pt);
	base = nb;
	for (VMOpnd n = pt->numparams; n; n--, o++, nb++) {
		if (o < base - 2) {
			*nb = *o;
			o->u64 = NILV; // Clear old fixarg slot (help the GC).
		} else {
			nb->u64 = NILV;
		}
	}
	NEXT;
}

#define DOFUNCC(callexpr) \
	do { \
		global_State *g = DISP2G(); \
		TValue *top = base + rd - 1; \
		ptrdiff_t n; \
		if (LJ_UNLIKELY(top + LUA_MINSTACK > tvref(L->maxstack))) \
			SLOW(growc); \
		L->base = base; \
		L->top = top; \
		setvmstate(g, C); \
		CALLSAVE(); \
		n = (callexpr); \
		if (LJ_UNLIKELY(n < 0)) \
			LEAVE(LUA_YIELD); \
		CALLLOAD(); \
		base = L->base; \
		setgcref(g->cur_L, obj2gco(L)); \
		setvmstate(g, INTERP); \
		ra = (VMOpnd)((L->top - base) - n); \
		rd = (VMOpnd)n + 1; \
		pc = FRAMEPC(base); \
		MODECHECK(VMRUN_RET); \
		JUMPOP(RET); \
	} while (0)

OPH(FUNCC) { DOFUNCC(CURFUNC()->c.f(L)); }
// Call through the wrapper function set by LUAJIT_MODE_WRAPCFUNC.
OPH(FUNCCW) { DOFUNCC(((int (*)(lua_State *, lua_CFunction))g->wrapf)(L, CURFUNC()->c.f)); }
