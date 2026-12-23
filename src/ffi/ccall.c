// FFI calls to C functions.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include "core/obj.h"

#if LJ_HASFFI

#include "core/gc.h"
#include "core/tab.h"
#include "ffi/ccall.h"
#include "ffi/cconv.h"
#include "ffi/cdata.h"
#include "ffi/ctype.h"
#include "vm/err.h"

#if LJ_TARGET_X64 && LJ_ABI_WIN
#include "ffi/abi/x64_win.h"
#elif LJ_TARGET_X64
#include "ffi/abi/x64_sysv.h"
#elif LJ_TARGET_ARM64
#include "ffi/abi/arm64.h"
#elif LJ_TARGET_WASM
#include "ffi/abi/wasm32.h"
#else
#error "Missing calling convention for this architecture"
#endif

// -- Arguments ----------------------------------------------------------------

// Infer the type of a variable argument.
CTypeID lj_ccall_ctid_vararg(CTState *cts, cTValue *o) {
	if (tvisnum(o)) {
		return CTID_DOUBLE;
	} else if (tviscdata(o)) {
		CTypeID id = cdataV(o)->ctypeid;
		CType *s = ctype_get(cts, id);
		if (ctype_isrefarray(s->info)) {
			return lj_ctype_intern(
				cts, CTINFO(CT_PTR, CTALIGN_PTR | ctype_cid(s->info)), CTSIZE_PTR);
		} else if (ctype_isstruct(s->info) || ctype_isfunc(s->info)) {
			// NYI: how to pass a struct by value in a vararg argument?
			return lj_ctype_intern(cts, CTINFO(CT_PTR, CTALIGN_PTR | id), CTSIZE_PTR);
		} else if (ctype_isfp(s->info) && s->size == sizeof(float)) {
			return CTID_DOUBLE;
		} else {
			return id;
		}
	} else if (tvisstr(o)) {
		return CTID_P_CCHAR;
	} else if (tvisbool(o)) {
		return CTID_BOOL;
	} else {
		return CTID_P_VOID;
	}
}

// Copies of arguments may live in the C frame, too.
static LJ_AINLINE bool ccall_inframe(const CCallState *cc, const void *p) {
	return (uintptr_t)p - (uintptr_t)cc->stack < sizeof(cc->stack);
}

static LJ_AINLINE bool ccall_isvecreg(const CType *ct) {
	return CCALL_VECTOR_REG && (ct->size == 8 || ct->size == 16);
}

// Prepare for the result. Memory for a struct or complex is allocated here and
// anchored after the arguments.
static LJ_AINLINE bool ccall_set_result(
	lua_State *L, CTState *cts, CType *ct, CCallState *cc, CCallAlloc *al) {
	CType *ctr = ctype_rawchild(cts, ct);
	if (!abi_result(cts, cc, ctr))
		return false;
	if (ctype_isvector(ctr->info)) {
		cc->ret = CCALL_RET_VECTOR;
		return ccall_isvecreg(ctr);
	}
	if (ctype_iscomplex(ctr->info) || ctype_isstruct(ctr->info)) {
		GCcdata *cd = lj_cdata_new(cts, ctype_cid(ct->info), ctr->size);
		setcdataV(L, L->top++, cd);
		return abi_result_ref(cts, cc, al, ctr, cdataptr(cd));
	}
	return true;
}

// Get a place on the stack for an argument.
static LJ_AINLINE void *ccall_arg_stack(CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a) {
	MSize align = (1u << ctype_align(abi_arg_align(cts, a->d))) - 1;
	bool wide = CCALL_PACK_STACKARG && (a->va || ctype_isstruct(a->d->info));
	if (a->ref || (wide && align < CTSIZE_PTR - 1))
		align = CTSIZE_PTR - 1;
	al->nsp = (al->nsp + align) & ~align;
	void *dp = (uint8_t *)cc->stack + al->nsp;
	al->nsp += CCALL_PACK_STACKARG ? a->sz : a->n * CTSIZE_PTR;
	a->va = false;
	return al->nsp <= al->maxsp ? dp : NULL;
}

// Convert all arguments. Returns the number of required GC steps.
// Note: may reallocate cts->tab and invalidate CType pointers.
static int ccall_set_args(lua_State *L, CTState *cts, CType *ct, CCallState *cc) {
	int gcsteps = 0;
	TValue *top = L->top;
	CTInfo info = ct->info; // lj_ccall_ctid_vararg may invalidate ct pointer.
	CCallAlloc al = {.maxsp = CCALL_SIZE_STACK};

	// Clear unused regs to get some determinism in case of misdeclaration.
#if !LJ_TARGET_WASM
	memset(cc->gpr, 0, sizeof(cc->gpr));
#endif
#if CCALL_NUM_FPR
	memset(cc->fpr, 0, sizeof(cc->fpr));
#endif
	cc->nref = 0;

	if (!ccall_set_result(L, cts, ct, cc, &al))
		goto err_nyi;

	// Skip initial attributes.
	CTypeID fid = ct->sib;
	while (fid) {
		CType *ctf = ctype_get(cts, fid);
		if (!ctype_isattrib(ctf->info))
			break;
		fid = ctf->sib;
	}

	int narg = 1;
	for (TValue *o = L->base + 1; o < top; o++, narg++) {
		CCallArg a = {0};
		if (fid) { // Get argument type from field.
			CType *ctf = ctype_get(cts, fid);
			fid = ctf->sib;
			lj_assertL(ctype_isfield(ctf->info), "field expected");
			a.id = ctype_cid(ctf->info);
		} else {
			if (!(info & CTF_VARARG))
				lj_err_caller(L, LJ_ERR_FFI_NUMARG); // Too many arguments.
			a.id = lj_ccall_ctid_vararg(cts, o);
			a.va = true;
		}
		CType *d = a.d = ctype_raw(cts, a.id);
		a.sz = d->size;

		// Find out how (by value/ref) and where (GPR/FPR) to pass an argument.
		ABIArgStatus status = ABI_ARG_OK;
		if (ctype_isnum(d->info)) {
			if (a.sz > 8)
				goto err_nyi;
			a.fp = (d->info & CTF_FP) != 0;
		} else if (ctype_isvector(d->info)) {
			if (!ccall_isvecreg(d))
				goto err_nyi;
			a.fp = 1;
		} else if (ctype_isstruct(d->info)) {
			status = abi_arg_struct(cts, cc, &al, &a, o, narg);
		} else if (ctype_iscomplex(d->info)) {
			status = abi_arg_complex(cts, cc, &al, &a);
		} else if (!(CCALL_PACK_STACKARG && ctype_isenum(d->info))) {
			a.sz = CTSIZE_PTR;
		}
		if (status == ABI_ARG_DONE)
			continue;
		if (status == ABI_ARG_NYI)
			goto err_nyi;
		a.n = (a.sz + CTSIZE_PTR - 1) / CTSIZE_PTR;

		void *dp = NULL;
		if (!abi_arg_reg(cts, cc, &al, &a, &dp))
			goto err_nyi;
		if (!dp && !(dp = ccall_arg_stack(cts, cc, &al, &a)))
			goto err_nyi; // Too many arguments.

		if (a.ref) {
			gcsteps++;
			*(void **)dp = a.ref;
			dp = a.ref;
		}
		lj_cconv_ct_tv(cts, d, (uint8_t *)dp, o, CCF_ARG(narg));
		if (a.ref && !ccall_inframe(cc, a.ref)) {
			// Anchor the copy: a callback may run the GC. But keep the argument,
			// since it may anchor objects the copy points to.
			ptrdiff_t oofs = savestack(L, o), topofs = savestack(L, top);
			setcdataV(L, L->top, (GCcdata *)a.ref - 1);
			L->top++;
			cc->nref++;
			lj_state_checkstack(L, LUA_MINSTACK); // May reallocate the stack.
			o = restorestack(L, oofs);
			top = restorestack(L, topofs);
		}
		if (!CCALL_PACK_STACKARG || !((uintptr_t)dp & 3))
			lj_ctype_extend32(d, dp);
		abi_arg_done(cc, &al, &a, dp);
	}
	if (fid)
		lj_err_caller(L, LJ_ERR_FFI_NUMARG); // Too few arguments.
	if (!abi_args_done(cc, &al, info))
		goto err_nyi;
	cc->nsp = (al.nsp + CTSIZE_PTR - 1) & ~(CTSIZE_PTR - 1);
	return gcsteps;

err_nyi:
	lj_err_caller(L, LJ_ERR_FFI_NYICALL);
}

// -- Calls --------------------------------------------------------------------

// Push the result of a call. Returns the number of required GC steps.
static int ccall_get_results(lua_State *L, CTState *cts, CType *ct, CCallState *cc, int *ret) {
	CType *ctr = ctype_rawchild(cts, ct);
	if (ctype_isvoid(ctr->info)) {
		*ret = 0;
		return 0;
	}
	*ret = 1;
	// The object for a struct or complex is already on top of the stack.
	if (ctype_isstruct(ctr->info)) {
		if (!cc->retref)
			abi_get_struct(cts, cc, ctr, cdataptr(cdataV(L->top - 1)));
		return 1;
	}
	if (ctype_iscomplex(ctr->info)) {
		abi_get_complex(cc, ctr, cdataptr(cdataV(L->top - 1)));
		return 1;
	}
	uint8_t *sp = (uint8_t *)cc->gpr;
#if CCALL_NUM_FPR
	if (ctype_isfp(ctr->info) || ctype_isvector(ctr->info))
		sp = (uint8_t *)cc->fpr;
#endif
	// No reference types end up here, so there's no need for the CTypeID.
	lj_assertL(!ctype_isrefarray(ctr->info), "unexpected reference ctype");
	return lj_cconv_tv_ct(cts, ctr, 0, L->top - 1, sp);
}

// Returns the number of results or -1, if the object is not a function.
int lj_ccall_func(lua_State *L, GCcdata *cd) {
	CTState *cts = ctype_cts(L);
	CType *ct = ctype_raw(cts, cd->ctypeid);
	CTSize sz = CTSIZE_PTR;
	if (ctype_isptr(ct->info)) {
		sz = ct->size;
		ct = ctype_rawchild(cts, ct);
	}
	if (!ctype_isfunc(ct->info))
		return -1;
	CTypeID id = ctype_typeid(cts, ct);
	CCallState cc;
	cc.func = (void (*)(void))cdata_getptr(cdataptr(cd), sz);
	int gcsteps = ccall_set_args(L, cts, ct, &cc);
	cts->cb.slot = ~0u;
#if LJ_TARGET_WASM
	if (!lj_wasm_call(cts->cb.cache, cc.func, cc.sig, cc.gpr))
		lj_err_caller(L, LJ_ERR_FFI_NYICALL);
#else
	abi_call(&cc);
#endif
	L->top -= cc.nref;         // The result is below the anchored arguments.
	if (cts->cb.slot != ~0u) { // Blacklist function that called a callback.
		TValue tv;
		tv.u64 = ((uintptr_t)(void *)cc.func >> 2) | U64x(800000000, 00000000);
		setboolV(lj_tab_set(L, cts->miscmap, &tv), 1);
	}
	ct = ctype_get(cts, id); // Table may have been reallocated.
	int ret;
	gcsteps += ccall_get_results(L, cts, ct, &cc, &ret);
	while (gcsteps-- > 0)
		lj_gc_check(L);
	return ret;
}

#endif
