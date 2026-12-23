// Interpreter: handlers of fast functions. Included once for every copy of the
// interpreter.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

// -- Fast functions -----------------------------------------------------------

// Entered through the pseudo-instruction at fn->c.pc. RD = nargs+1.
// Results go to BASE[-2] upwards. KBASE already belongs to the caller.
#if LJ_VM_TAIL
#define FF(name) OP(ff_##name)
#else
#define FF(name) VMHEADER(BC__MAX + ASMFF_##name, op_ff_##name)
#endif

#define FALLBACK JUMPOP(FFFALLBACK)
#define CHECKNARGS(n) \
	do { \
		if (LJ_UNLIKELY(rd < (n) + 1)) \
			FALLBACK; \
	} while (0)
#define CHECKNUM(v) \
	do { \
		if (LJ_UNLIKELY(NOTNUM1(v))) { \
			if (!ISNUMV((v).u64)) \
				FALLBACK; \
		} \
	} while (0)
#define CHECKNUM2(v, w) \
	do { \
		if (LJ_UNLIKELY(NOTNUM2(v, w))) { \
			if (!ISNUMV((v).u64) || !ISNUMV((w).u64)) \
				FALLBACK; \
		} \
	} while (0)
// Must be used before anything has been changed: a finalizer may have set
// a hook, which runs the fast function again.
#define FFGCCHECK() \
	do { \
		if (LJ_UNLIKELY(lj_gc_needstep(DISP2G()))) { \
			CALLSAVE(); \
			CALLSAVEPC(); \
			base = vm_ffgcstep(L, base, pc, rd); \
			CALLLOAD(); \
			CALLLOADPC(); \
			CALLAGAIN(rd = (VMOpnd)(L->top - base) + 1); \
			MODECHECK(VMRUN_REDO); \
		} \
	} while (0)

// Return N results. STORE may overwrite the frame link.
#define FFRETPC(n) \
	do { \
		rd = (n) + 1; \
		JUMPOP(FFRES); \
	} while (0)
#define FFRET(n, store) \
	do { \
		pc = FRAMEPC(base); \
		store; \
		FFRETPC(n); \
	} while (0)
#define FFRETV(v)   FFRET(1, base[-2].u64 = (v))
#define FFRETN(x)   FFRET(1, base[-2].n = (x))
#define FFRETBIT(x) FFRETN((double)(int32_t)(x))

// Return of all fast functions. PC = frame link, RD = nresults+1.
OPX(FFRES) {
	L->multres = (uint32_t)rd;
	if (LJ_UNLIKELY(((uintptr_t)pc & FRAME_TYPE) != FRAME_LUA)) {
		ra = (VMOpnd)-2;
		JUMPOP(RETURN);
	}
	VMOpnd want = PC_RB(pc);
	for (VMOpnd n = rd; n < want; n++)
		base[(ptrdiff_t)n - 3].u64 = NILV;
	base -= (size_t)PC_RA(pc) + 2;
	NEXT;
}

// Call the fallback handler of a fast function.
OPX(FFFALLBACK) {
	TValue *top = base + rd - 1;
	pc = FRAMEPC(base); // Fallback may overwrite it with a result.
	vm_savepc(L, pc);   // Redundant (but a defined value).
	L->base = base;
	L->top = top;
	if (LJ_UNLIKELY(top + LUA_MINSTACK > tvref(L->maxstack)))
		SLOW(growc);
	CALLSAVE();
	int n = CURFUNC()->c.f(L);
	CALLLOAD();
	// Either throws an error, or recovers and returns -1, 0 or nresults+1.
	base = L->base;
	rd = (VMOpnd)(ptrdiff_t)n;
	if (LJ_LIKELY(n > 0)) {
		MODECHECK(VMRUN_FFRES);
		JUMPOP(FFRES);
	}
	rd = (VMOpnd)(L->top - base) + 1;
	if (n < 0)
		SLOW(fftailcall);
	pc = FUNCPC(CURFUNC()); // Returned 0: retry fast path.
	MODECHECK(VMRUN_ENTER);
	ENTERAGAIN;
}

// -- Base library: checks -----------------------------------------------------

FF(assert) {
	CHECKNARGS(1);
	if (LJ_UNLIKELY(!ISTRUTHY(base[0].u64)))
		FALLBACK;
	pc = FRAMEPC(base);
	for (ra = 1; ra < rd; ra++)
		base[(ptrdiff_t)ra - 3] = base[ra - 1];
	JUMPOP(FFRES);
}

FF(type) {
	CHECKNARGS(1);
	uint32_t t = TAGOF(base[0].u64);
	FFRETV(CURFUNC()->c.upvalue[~(t < LJ_TISNUM ? LJ_TISNUM : t)].u64);
}

// -- Base library: iterators --------------------------------------------------

FF(next) {
	CHECKNARGS(1);
	if (LJ_UNLIKELY(rd == 2))
		base[1].u64 = NILV; // Set missing 2nd arg.
	GETTAB(t, base[0].u64, FALLBACK);
	pc = FRAMEPC(base);
	CALLSAVE();
	CALLSAVEPC();
	int res = lj_tab_next(t, base + 1, base - 2);
	CALLLOAD();
	CALLLOADPC();
	if (LJ_LIKELY(res > 0))
		FFRETPC(2); // Key and value are already in place.
	if (LJ_UNLIKELY(res < 0)) {
		rd = 3;
		FALLBACK;
	} // Invalid key.
	FFRETV(NILV);
}

FF(pairs) {
	CHECKNARGS(1);
	TValue tv = base[0];
	GETTAB(t, tv.u64, FALLBACK);
#if LJ_52
	if (gcref(t->metatable) != NULL)
		FALLBACK;
#else
	UNUSED(t);
#endif
	pc = FRAMEPC(base);
	base[-2] = CURFUNC()->c.upvalue[0];
	base[-1] = tv;
	base[0].u64 = NILV;
	FFRETPC(3);
}

FF(ipairs_aux) {
	CHECKNARGS(2);
	GETTAB(t, base[0].u64, FALLBACK);
	CHECKNUM(base[1]);
	int32_t i = (int32_t)((uint32_t)vm_num2int(base[1].n) + 1);
	if (LJ_UNLIKELY((uint32_t)i >= t->asize))
		JUMPOP(FFIPAIRSHASH);
	uint64_t v = tvref(t->array)[(uint32_t)i].u64;
	if (LJ_UNLIKELY(v == NILV))
		FFRET(0, (void)0);
	FFRET(2, (base[-2].n = (double)i, base[-1].u64 = v));
}

// Separate, so the hot path of ipairs_aux doesn't have a C call.
OPX(FFIPAIRSHASH) {
	int32_t i = (int32_t)((uint32_t)vm_num2int(base[1].n) + 1);
	CALLSAVE();
	cTValue *o = vm_tab_getint(TABV(base[0].u64), i);
	CALLLOAD();
	CALLAGAIN(i = (int32_t)((uint32_t)vm_num2int(base[1].n) + 1));
	if (!o || tvisnil(o))
		FFRET(0, (void)0);
	uint64_t v = o->u64;
	FFRET(2, (base[-2].n = (double)i, base[-1].u64 = v));
}

FF(ipairs) {
	CHECKNARGS(1);
	TValue tv = base[0];
	GETTAB(t, tv.u64, FALLBACK);
#if LJ_52
	if (gcref(t->metatable) != NULL)
		FALLBACK;
#else
	UNUSED(t);
#endif
	pc = FRAMEPC(base);
	base[-2] = CURFUNC()->c.upvalue[0];
	base[-1] = tv;
	base[0].n = 0;
	FFRETPC(3);
}

// -- Base library: getters and setters ----------------------------------------

FF(getmetatable) {
	CHECKNARGS(1);
	uint64_t v = base[0].u64, res = NILV;
	uint32_t t = TAGOF(v);
	const GCtab *mt;
	if (t == LJ_TTAB || t == LJ_TUDATA)
		mt = tabref(TABV(v)->metatable);
	else
		mt = tabref(DISP2G()->gcroot[GCROOT_BASEMT + ~(t < LJ_TISNUM ? LJ_TISNUM : t)]);
	if (mt) {
		const GCstr *s = mmname_str(DISP2G(), MM_metatable);
		FINDSTR(res, mt, s);
		if (LJ_LIKELY(res == NILV))
			res = MKV(mt, LJ_TTAB);
	}
	FFRETV(res);
}

FF(setmetatable) {
	CHECKNARGS(2);
	uint64_t v = base[0].u64;
	GETTAB(t, v, FALLBACK);
	// Fast path: no mt for table yet and not clearing the mt.
	if (LJ_UNLIKELY(gcref(t->metatable) != NULL))
		FALLBACK;
	GETTAB(mt, base[1].u64, FALLBACK);
	setgcref(t->metatable, obj2gco(mt));
	if (LJ_UNLIKELY(isblack(obj2gco(t))))
		lj_gc_barrierback(DISP2G(), t);
	FFRETV(v);
}

FF(rawget) {
	CHECKNARGS(2);
	GETTAB(t, base[0].u64, FALLBACK);
	CALLSAVE();
	uint64_t v = lj_tab_get(L, t, base + 1)->u64;
	CALLLOAD();
	FFRETV(v);
}

// -- Base library: conversions ------------------------------------------------

FF(tonumber) {
	// Only handles the number case inline (without a base argument).
	if (LJ_UNLIKELY(rd != 2))
		FALLBACK;
	CHECKNUM(base[0]);
	FFRETV(base[0].u64);
}

FF(tostring) {
	// Only handles the string or number case inline.
	CHECKNARGS(1);
	uint64_t v = base[0].u64;
	// A __tostring method in the string base metatable is ignored.
	if (LJ_LIKELY(TAGOF(v) == LJ_TSTR))
		FFRETV(v);
	// Handle numbers inline, unless a number base metatable is present.
	if (!ISNUMV(base[0].u64) || gcref(DISP2G()->gcroot[GCROOT_BASEMT_NUM]) != NULL)
		FALLBACK;
	FFGCCHECK();
	pc = FRAMEPC(base);
	L->base = base;
	L->top = base + rd - 1;
	vm_savepc(L, pc);
	CALLSAVE();
	CALLSAVEPC();
	GCstr *s = lj_strfmt_num(L, base);
	CALLLOAD();
	CALLLOADPC();
	base = L->base;
	FFRETV(MKV(s, LJ_TSTR));
}

// -- Base library: catch errors -----------------------------------------------

#define DOFFCALL(nb) \
	do { \
		if (LJ_UNLIKELY(TAGOF((nb)[-2].u64) != LJ_TFUNC)) { \
			L->top = (nb); \
			SLOW(ffcall); \
		} \
		base = (nb); \
		base[-1].u64 = (uint64_t)(uintptr_t)pc; \
		pc = FUNCPC(CURFUNC()); \
		ENTERAGAIN; \
	} while (0)

FF(pcall) {
	CHECKNARGS(1);
	if (LJ_UNLIKELY(base + rd > tvref(L->maxstack)))
		FALLBACK;
	TValue *nb = base + 2;
	// Remember active hook before pcall.
	uint64_t link = 2 * 8 + FRAME_PCALL + ((DISP2G()->hookmask >> HOOK_ACTIVE_SHIFT) & 1);
	rd--;
	for (ra = rd; ra > 1; ra--)
		nb[(ptrdiff_t)ra - 2] = nb[(ptrdiff_t)ra - 3];
	pc = (const BCIns *)(uintptr_t)link;
	DOFFCALL(nb);
}

FF(xpcall) {
	CHECKNARGS(2);
	if (LJ_UNLIKELY(base + rd > tvref(L->maxstack)))
		FALLBACK;
	if (LJ_UNLIKELY(TAGOF(base[1].u64) != LJ_TFUNC))
		FALLBACK;
	TValue *nb = base + 3, fn = base[0];
	uint64_t link = 3 * 8 + FRAME_PCALL + ((DISP2G()->hookmask >> HOOK_ACTIVE_SHIFT) & 1);
	base[0] = base[1]; // Swap function and traceback.
	base[1] = fn;
	rd -= 2;
	for (ra = rd; ra > 1; ra--)
		nb[(ptrdiff_t)ra - 2] = nb[(ptrdiff_t)ra - 3];
	pc = (const BCIns *)(uintptr_t)link;
	DOFFCALL(nb);
}

// -- Coroutine library --------------------------------------------------------

FF(coroutine_yield) {
	if (LJ_UNLIKELY(!cframe_canyield(L->cframe)))
		FALLBACK;
	L->base = base;
	L->top = base + rd - 1;
	L->cframe = NULL;
	L->status = LUA_YIELD;
	setvmstate(DISP2G(), C);
	LEAVE(LUA_YIELD);
}

FF(coroutine_resume) {
	CHECKNARGS(1);
	GETOBJ(lua_State, co, base[0].u64, LJ_TTHREAD, FALLBACK);
	pc = FRAMEPC(base);
	CALLSAVE();
	CALLSAVEPC();
	VMOpnd n = vm_coresume(L, co, base, rd, 0);
	CALLLOAD();
	CALLLOADPC();
	if (LJ_UNLIKELY(n == 0))
		FALLBACK;
	base = L->base;
	ra = (VMOpnd)-1;
	rd = n;
	MODECHECK(VMRUN_RET);
	if (LJ_LIKELY(((uintptr_t)pc & FRAME_TYPE) == FRAME_LUA)) {
		TValue *o = base - 1;
		RETURNLUA(pc, o);
	}
	JUMPOP(RETURN);
}

FF(coroutine_wrap_aux) {
	lua_State *co = threadV(&CURFUNC()->c.upvalue[0]);
	pc = FRAMEPC(base);
	CALLSAVE();
	CALLSAVEPC();
	VMOpnd n = vm_coresume(L, co, base, rd, 1);
	CALLLOAD();
	CALLLOADPC();
	if (LJ_UNLIKELY(n == 0))
		FALLBACK;
	base = L->base;
	ra = 0;
	rd = n;
	MODECHECK(VMRUN_RET);
	if (LJ_LIKELY(((uintptr_t)pc & FRAME_TYPE) == FRAME_LUA)) {
		TValue *o = base;
		RETURNLUA(pc, o);
	}
	JUMPOP(RETURN);
}

// -- Math library -------------------------------------------------------------

FF(math_abs) {
	CHECKNARGS(1);
	CHECKNUM(base[0]);
	FFRETV(base[0].u64 & U64x(7fffffff, ffffffff));
}

#define FFMATH1(name, expr) \
	FF(math_##name) { \
		CHECKNARGS(1); \
		CHECKNUM(base[0]); \
		double x = base[0].n; \
		CALLSAVE(); \
		x = (expr); \
		CALLLOAD(); \
		FFRETN(x); \
	}

#define FFMATH2(name, expr) \
	FF(math_##name) { \
		CHECKNARGS(2); \
		CHECKNUM2(base[0], base[1]); \
		double x = base[0].n, y = base[1].n; \
		CALLSAVE(); \
		x = (expr); \
		CALLLOAD(); \
		FFRETN(x); \
	}

FFMATH1(floor, lj_vm_floor(x))
FFMATH1(ceil, lj_vm_ceil(x))
FFMATH1(sqrt, lj_vm_sqrt(x))
FFMATH1(log10, log10(x))
FFMATH1(exp, exp(x))
FFMATH1(sin, sin(x))
FFMATH1(cos, cos(x))
FFMATH1(tan, tan(x))
FFMATH1(asin, asin(x))
FFMATH1(acos, acos(x))
FFMATH1(atan, atan(x))
FFMATH1(sinh, sinh(x))
FFMATH1(cosh, cosh(x))
FFMATH1(tanh, tanh(x))
FFMATH2(atan2, atan2(x, y))
FFMATH2(pow, pow(x, y))
FFMATH2(fmod, fmod(x, y))
FFMATH2(ldexp, vm_ldexp(x, y))

FF(math_log) {
	if (LJ_UNLIKELY(rd != 2))
		FALLBACK; // Exactly one argument.
	CHECKNUM(base[0]);
	CALLSAVE();
	double x = log(base[0].n);
	CALLLOAD();
	FFRETN(x);
}

FF(math_frexp) {
	CHECKNARGS(1);
	CHECKNUM(base[0]);
	int *ep = (int *)&DISP2G()->tmptv;
	*ep = 0; // Not every C library stores an exponent for NaN and Inf.
	CALLSAVE();
	double m = frexp(base[0].n, ep);
	CALLLOAD();
	FFRET(2, (base[-2].n = m, base[-1].n = (double)*ep));
}

FF(math_modf) {
	CHECKNARGS(1);
	CHECKNUM(base[0]);
	CALLSAVE();
	double fr = modf(base[0].n, &base[-2].n);
	CALLLOAD();
	FFRET(2, base[-1].n = fr);
}

#define FFMINMAX(name, cmpop) \
	FF(math_##name) { \
		CHECKNARGS(1); \
		CHECKNUM(base[0]); \
		double x = base[0].n, y; \
		for (ra = 1; ra + 1 < rd; ra++) { \
			CHECKNUM(base[ra]); \
			y = base[ra].n; \
			x = x cmpop y ? x : y; /* Same as minsd/maxsd. */ \
		} \
		FFRETN(x); \
	}

FFMINMAX(min, <)
FFMINMAX(max, >)

// -- Bit library --------------------------------------------------------------

#define FFBIT1(name, expr) \
	FF(bit_##name) { \
		CHECKNARGS(1); \
		CHECKNUM(base[0]); \
		uint32_t a = vm_num2bit(base[0].n); \
		FFRETBIT(expr); \
	}

#define FFBITSH(name, expr) \
	FF(bit_##name) { \
		CHECKNARGS(2); \
		CHECKNUM2(base[0], base[1]); \
		uint32_t a = vm_num2bit(base[0].n), b = vm_num2bit(base[1].n) & 31; \
		FFRETBIT(expr); \
	}

#define FFBITN(name, bitop) \
	FF(bit_##name) { \
		CHECKNARGS(1); \
		CHECKNUM(base[0]); \
		uint32_t a = vm_num2bit(base[0].n); \
		for (ra = rd - 2; ra; ra--) { \
			CHECKNUM(base[ra]); \
			a bitop vm_num2bit(base[ra].n); \
		} \
		FFRETBIT(a); \
	}

FFBIT1(tobit, a)
FFBIT1(bnot, ~a)
FFBIT1(bswap, lj_bswap(a))
FFBITSH(lshift, a << b)
FFBITSH(rshift, a >> b)
FFBITSH(arshift, (int32_t)a >> b)
FFBITSH(rol, lj_rol(a, b))
FFBITSH(ror, lj_ror(a, b))
FFBITN(band, &=)
FFBITN(bor, |=)
FFBITN(bxor, ^=)

// -- String library -----------------------------------------------------------

// The functions which create strings save the PC of the fast function, like
// LuaJIT. So the line hook is called again for the line after the call.

FF(string_byte) // Only handle a single character here.
{
	if (LJ_UNLIKELY(rd != 2))
		JUMPOP(FFBYTEAT);
	GETSTRG(s, base[0].u64, FALLBACK);
	if (LJ_UNLIKELY(s->len == 0))
		FFRET(0, (void)0);
	FFRETN((double)(int32_t)*(const uint8_t *)strdata(s));
}

OPX(FFBYTEAT) {
	if (LJ_UNLIKELY(rd != 3))
		FALLBACK;
	GETSTRG(s, base[0].u64, FALLBACK);
	CHECKNUM(base[1]);
	int32_t n = vm_num2int(base[1].n);
	if (LJ_UNLIKELY((double)n != base[1].n))
		FALLBACK;
	MSize i = (MSize)(n < 0 ? n + (int32_t)s->len : n - 1);
	if (LJ_UNLIKELY(n == 0 || i >= s->len))
		FALLBACK;
	FFRETN((double)(int32_t)((const uint8_t *)strdata(s))[i]);
}

FF(string_char) // Only handle the 1-arg case here.
{
	FFGCCHECK();
	if (LJ_UNLIKELY(rd != 2))
		FALLBACK;
	CHECKNUM(base[0]);
	uint32_t c = (uint32_t)vm_num2int(base[0].n);
	if (LJ_UNLIKELY(c > 255))
		FALLBACK;
	L->base = base;
	L->top = base + rd - 1;
	vm_savepc(L, pc);
	DISP2G()->tmptv.u32.lo = c;
	CALLSAVE();
	GCstr *s = lj_str_new(L, (const char *)&DISP2G()->tmptv, 1);
	CALLLOAD();
	base = L->base;
	FFRETV(MKV(s, LJ_TSTR));
}

FF(string_sub) {
	FFGCCHECK();
	CHECKNARGS(2);
	int32_t start, end = -1, len;
	if (rd > 3) {
		CHECKNUM(base[2]);
		end = vm_num2int(base[2].n);
	}
	GETSTRG(s, base[0].u64, FALLBACK);
	CHECKNUM(base[1]);
	start = vm_num2int(base[1].n);
	len = (int32_t)s->len;
	if ((uint32_t)len < (uint32_t)end)
		end = end < 0 ? end + len + 1 : len;
	if (start <= 0) {
		if (start)
			start += len + 1;
		if (start <= 0)
			start = 1;
	}
	L->base = base;
	L->top = base + rd - 1;
	vm_savepc(L, pc);
	CALLSAVE();
	s = lj_str_new(L, strdata(s) + start - 1, end < start ? 0 : (size_t)(end - start + 1));
	CALLLOAD();
	base = L->base;
	FFRETV(MKV(s, LJ_TSTR));
}

#define FFSTRBUF(name) \
	FF(string_##name) { \
		FFGCCHECK(); \
		CHECKNARGS(1); \
		GETSTRG(s, base[0].u64, FALLBACK); \
		SBuf *sb = &DISP2G()->tmpbuf; \
		L->base = base; \
		L->top = base + rd - 1; \
		vm_savepc(L, pc); \
		setsbufL(sb, L); \
		lj_buf_reset(sb); \
		CALLSAVE(); \
		s = lj_buf_tostr(lj_buf_putstr_##name(sb, s)); \
		CALLLOAD(); \
		base = L->base; \
		FFRETV(MKV(s, LJ_TSTR)); \
	}

FFSTRBUF(reverse)
FFSTRBUF(lower)
FFSTRBUF(upper)
