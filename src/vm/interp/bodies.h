// Interpreter: parts of handlers which are the same for several opcodes.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

// The WebAssembly compiler of V8 stores a variable to the stack every time it
// is changed, if it is used after some C call. This is very bad for variables
// which change with every instruction. So none of them may be live across a
// call: they are saved explicitly and loaded again after the call.
#if LJ_TARGET_WASM
#define VM_LOAD(v)      (*(__typeof__(v) volatile *)&(v))
#define CALLSAVE()      ((void)(L->base = base, r->kbase = kbase))
#define CALLLOAD()      ((void)(base = L->base, kbase = VM_LOAD(r->kbase)))
#define CALLSAVEPC()    ((void)(r->pc = pc))
#define CALLLOADPC()    ((void)(pc = VM_LOAD(r->pc)))
#define CALLDECODE()    DECODE()
#define CALLAGAIN(expr) ((void)(expr))
// The compiler knows that some slow paths always return the PC.
#define CALLPC() (r->pc = pc, VM_LOAD(r->pc))
#else
#define CALLSAVE()      ((void)0)
#define CALLLOAD()      ((void)0)
#define CALLSAVEPC()    ((void)0)
#define CALLLOADPC()    ((void)0)
#define CALLDECODE()    ((void)0)
#define CALLAGAIN(expr) ((void)0)
#define CALLPC()        (pc)
#endif

// An instruction which always needs a C call, but no metamethod.
#define CALLOUT(name) \
	do { \
		CALLSAVE(); \
		pc = vm_##name(L, base, CALLPC(), kbase, rd); \
		CALLLOAD(); \
		base = L->base; \
		MODECHECK(VMRUN_NEXT); \
		NEXT; \
	} while (0)

#define JUMP(d) (pc += (ptrdiff_t)(d) - BCBIAS_J)
#define TAKEN() (pc += (ptrdiff_t)JMP_RD(pc) - (BCBIAS_J - 1))

#if LJ_TARGET_WASM
#define RB ((VMOpnd)PC_RB(pc))
#define RC ((VMOpnd)PC_RC(pc))
#else
#define RB (rd >> 8)
#define RC (rd & 0xff)
#endif

// -- Shared instruction bodies ------------------------------------------------

#define COMPARE(name, cond) \
	OP(name) { \
		LOADNUM2(a, b, &base[ra], &base[rd], SLOW(comp)); \
		BRANCH(cond); \
	}

#define ISCDATAV(v) (LJ_HASFFI && TAGOF(v) == LJ_TCDATA)

// Fast path for operands which may be cdata.
#if LJ_HASFFI
#define CDATAOP(name, slow) JUMPOP(name)
#else
#define CDATAOP(name, slow) SLOW(slow)
#endif

#define EQUALV(name, ne) \
	OP(name) { \
		const TValue *ap = &base[ra], *bp = &base[rd]; \
		if (LJ_LIKELY(!NOTNUM2(*ap, *bp))) \
			BRANCH(NUMNE(ap->n, bp->n) == ne); \
		uint64_t a = ap->u64, b = bp->u64; \
		if (LJ_UNLIKELY(ISCDATAV(a) || ISCDATAV(b))) \
			SLOW(equal_cd); \
		if (ISNUMV(ap->u64) || ISNUMV(bp->u64)) \
			BRANCH(ne); \
		if (a == b) \
			BRANCH(!ne); \
		if (TAGOF(a) != TAGOF(b) || TAGOF(a) > LJ_TISTABUD) \
			BRANCH(ne); \
		/* Different tables or userdatas. Need to check __eq metamethod. */ \
		/* Field metatable must be at same offset for GCtab and GCudata! */ \
		GCtab *mt = tabref(TABV(a)->metatable); \
		if (NOMM(mt, MM_eq)) \
			BRANCH(ne); \
		SLOW(equal); \
	}

#define EQUALS(name, ne) \
	OP(name) { \
		uint64_t v = base[ra].u64; \
		if (v == MKV(KSTR(rd), LJ_TSTR)) \
			BRANCH(!ne); \
		if (LJ_UNLIKELY(ISCDATAV(v))) \
			SLOW(equal_cd); \
		BRANCH(ne); \
	}

#define EQUALN(name, ne) \
	OP(name) { \
		const TValue *a = &base[ra]; \
		double k = kbase[rd].n; \
		if (LJ_LIKELY(!NOTNUMK(*a, k))) \
			BRANCH(NUMNE(a->n, k) == ne); \
		if (LJ_UNLIKELY(ISCDATAV(a->u64))) \
			SLOW(equal_cd); \
		BRANCH(ne); \
	}

#define EQUALP(name, ne) \
	OP(name) { \
		uint64_t v = base[ra].u64; \
		if (TAGOF(v) == ~(uint32_t)rd) \
			BRANCH(!ne); \
		if (LJ_UNLIKELY(ISCDATAV(v))) \
			SLOW(equal_cd); \
		BRANCH(ne); \
	}

// CHK is the operand which is not a constant.
#if LJ_TARGET_WASM
#define ARITHLOAD(xv, yv, chk) \
	const TValue *x_ = &(xv), *y_ = &(yv); \
	if (LJ_UNLIKELY(NOTNUM1(*chk##_))) \
		SLOW(arith); \
	double x = x_->n, y = y_->n
#else
#define ARITHLOAD(xv, yv, chk) \
	double x = (xv).n, y = (yv).n; \
	if (LJ_UNLIKELY(__builtin_isnan(chk))) \
	SLOW(arith)
#endif

#define ARITH1(name, xv, yv, chk, expr) \
	OP(name) { \
		ARITHLOAD(xv, yv, chk); \
		base[ra].n = (expr); \
		NEXT; \
	}

#define ARITH(name, expr) \
	ARITH1(name##VN, base[RB], kbase[RC], x, expr) \
	ARITH1(name##NV, kbase[RC], base[RB], y, expr) \
	OP(name##VV) { \
		LOADNUM2(x, y, &base[RB], &base[RC], SLOW(arith)); \
		base[ra].n = (expr); \
		NEXT; \
	}

#define BITOP(name, expr) \
	OP(name) { \
		const TValue *x = &base[RB], *y = &base[RC]; \
		if (LJ_UNLIKELY(NOTNUM2(*x, *y))) { \
			if (!ISNUMV(x->u64) || !ISNUMV(y->u64)) \
				SLOW(bitop); \
		} \
		uint32_t a = vm_num2bit(x->n), b = vm_num2bit(y->n); \
		base[ra].n = (double)(int32_t)(expr); \
		NEXT; \
	}

// Negative metamethod cache.
#define NOMM(mt, mm) (!(mt) || ((mt)->nomm & (1u << (mm))))

// The key is at the first position of the hash chain in most cases. The loops
// for the rest of the chain are somewhere else, because V8 aligns every loop
// and checks for interrupts in it.
#if LJ_TARGET_WASM

#define FIRSTNODE(t, s) (&noderef((t)->node)[(s)->sid & (t)->hmask])

// Find string key. V is set to the value or nil.
#define FINDSTR(v, t, s) \
	do { \
		const Node *n_ = FIRSTNODE(t, s); \
		while (LJ_UNLIKELY(!ISKEY(n_, k_, s))) { \
			if (!(n_ = nextnode(n_))) \
				break; \
		} \
		v = n_ ? n_->val.u64 : NILV; \
	} while (0)

#define TGETSTR(t, s, miss) \
	do { \
		const Node *n_ = FIRSTNODE(t, s); \
		ht = (t); \
		if (LJ_LIKELY(ISKEY(n_, k_, s))) { \
			uint64_t v_ = n_->val.u64; \
			if (LJ_UNLIKELY(v_ == NILV)) \
				goto tgetstr_nil; \
			base[ra].u64 = v_; \
			NEXT; \
		} \
		hn = n_; \
		hs = (s); \
		goto tgetstr_next; \
	} while (0)

#define TSETSTR(t, s) \
	do { \
		const Node *n_ = FIRSTNODE(t, s); \
		ht = (t); \
		hs = (s); \
		hn = n_; \
		ht->nomm = 0; /* Clear metamethod cache. */ \
		if (LJ_UNLIKELY(!ISKEY(n_, k_, s))) \
			goto tsetstr_next; \
		if (LJ_UNLIKELY(n_->val.u64 == NILV)) \
			goto tsetstr_nil; \
		if (LJ_UNLIKELY(isblack(obj2gco(ht)))) \
			lj_gc_barrierback(DISP2G(), ht); \
		((Node *)n_)->val = base[ra]; \
		NEXT; \
	} while (0)

#else

// Find string key. V is set to the value or nil.
#define FINDSTR(v, t, s) \
	do { \
		const Node *n_ = &noderef((t)->node)[(s)->sid & (t)->hmask]; \
		KEYDEF(k_, s); \
		v = NILV; \
		do { \
			if (LJ_LIKELY(ISKEY(n_, k_, s))) { \
				v = n_->val.u64; \
				break; \
			} \
		} while ((n_ = nextnode(n_))); \
	} while (0)

#define TGETSTR(t, s, miss) \
	do { \
		const Node *n_ = &noderef((t)->node)[(s)->sid & (t)->hmask]; \
		KEYDEF(k_, s); \
		do { \
			if (LJ_LIKELY(ISKEY(n_, k_, s))) { \
				uint64_t v_ = n_->val.u64; \
				if (LJ_UNLIKELY(v_ == NILV)) \
					break; \
				base[ra].u64 = v_; \
				NEXT; \
			} \
		} while ((n_ = nextnode(n_))); \
		if (LJ_UNLIKELY(!NOMM(tabref((t)->metatable), MM_index))) \
			miss; \
		base[ra].u64 = NILV; \
		NEXT; \
	} while (0)

#define TSETSTR(t, s) \
	do { \
		Node *n_ = &noderef((t)->node)[(s)->sid & (t)->hmask]; \
		KEYDEF(k_, s); \
		(t)->nomm = 0; /* Clear metamethod cache. */ \
		do { \
			if (LJ_LIKELY(ISKEY(n_, k_, s))) { \
				if (LJ_UNLIKELY(n_->val.u64 == NILV) && \
					!NOMM(tabref((t)->metatable), MM_newindex)) \
					break; \
				if (LJ_UNLIKELY(isblack(obj2gco(t)))) \
					lj_gc_barrierback(DISP2G(), (t)); \
				n_->val = base[ra]; \
				NEXT; \
			} \
		} while ((n_ = nextnode(n_))); \
		SLOW(tset); \
	} while (0)

#endif

#define TGETINT(t, i, miss) \
	do { \
		if (LJ_UNLIKELY((uint32_t)(i) >= (t)->asize)) \
			miss; \
		uint64_t v_ = tvref((t)->array)[(uint32_t)(i)].u64; \
		if (LJ_UNLIKELY(v_ == NILV) && !NOMM(tabref((t)->metatable), MM_index)) \
			SLOW(tget); \
		base[ra].u64 = v_; \
		NEXT; \
	} while (0)

#define TSETINT(t, i) \
	do { \
		if (LJ_UNLIKELY((uint32_t)(i) >= (t)->asize)) \
			SLOW(tset); \
		TValue *o_ = &tvref((t)->array)[(uint32_t)(i)]; \
		if (LJ_UNLIKELY(o_->u64 == NILV) && !NOMM(tabref((t)->metatable), MM_newindex)) \
			SLOW(tset); \
		if (LJ_UNLIKELY(isblack(obj2gco(t)))) \
			lj_gc_barrierback(DISP2G(), (t)); \
		*o_ = base[ra]; \
		NEXT; \
	} while (0)

#define FORLOOP(jumpif) \
	do { \
		double idx_ = o[0].n, stop_ = o[1].n; \
		o[3].n = idx_; \
		if (LJ_LIKELY(o[2].it64 >= 0) ? idx_ <= stop_ : stop_ <= idx_) { \
			if (jumpif) \
				JUMP(rd); \
		} else { \
			if (!(jumpif)) \
				JUMP(rd); \
		} \
		NEXT; \
	} while (0)

#define UVPTR(i) (&gcref(CURFUNC()->l.uvptr[(i)])->uv)

// Return N-1 results at O to the Lua function above LINK.
#define RETURNLUA(link, o) \
	do { \
		TValue *d_ = base - 2; \
		VMOpnd n_, want_ = PC_RB(link); \
		L->multres = (uint32_t)rd; \
		for (n_ = 1; n_ < rd; n_++) \
			*d_++ = *(o)++; \
		for (; n_ < want_; n_++) { \
			d_->u64 = NILV; \
			d_++; \
		} \
		base -= (size_t)PC_RA(link) + 2; \
		SETKBASE(); \
		pc = (link); \
		NEXT; \
	} while (0)
