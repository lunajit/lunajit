// FFI calls: C ABI of wasm32. See ffi/abi/state.h.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// A wasm function can only be called with its exact signature. So this also
// collects the signature. The call itself is in ffi/ccall_wasm.c.

#include "ffi/abi/state.h"

// -- Classification -----------------------------------------------------------

// Results of classification, in addition to the value types.
enum {
	WASM_T_REF = -1,  // Pass by reference to a copy.
	WASM_T_NONE = -2, // Not passed at all.
	WASM_T_NYI = -3
};

static int classify(CTState *cts, CType *ct);

// A struct or union with a single scalar element is passed like the element,
// unless it has padding. The element may be nested.
static int classify_struct(CTState *cts, CType *ct) {
	CTSize size = ct->size, esize = 0;
	int t = WASM_T_NONE;
	while (ct->sib) {
		int et;
		CTSize sz;
		ct = ctype_get(cts, ct->sib);
		if (ctype_isfield(ct->info) || ctype_isxattrib(ct->info, CTA_SUBTYPE)) {
			CType *cct = ctype_rawchild(cts, ct);
			while (ctype_isrefarray(cct->info) && cct->size != 0) {
				CType *ect = ctype_rawchild(cts, cct);
				if (ect->size != cct->size)
					return WASM_T_REF;
				cct = ect;
			}
			if (ctype_isrefarray(cct->info))
				continue; // Empty array.
			sz = cct->size;
			et = classify(cts, cct);
		} else if (ctype_isbitfield(ct->info)) {
			if (!gcref(ct->name))
				continue;
			sz = ctype_bitcsz(ct->info);
			et = sz == 8 ? WASM_I64 : WASM_I32;
		} else {
			continue;
		}
		if (et == WASM_T_NONE)
			continue;
		if (et < 0 || t >= 0)
			return WASM_T_REF; // Not a single scalar.
		t = et;
		esize = sz;
	}
	return t >= 0 && esize != size ? WASM_T_REF : t;
}

// Classify an argument or result.
static int classify(CTState *cts, CType *ct) {
	CTInfo info = ct->info;
	if (ctype_isnum(info)) {
		if (ct->size > 8)
			return WASM_T_NYI;
		if ((info & CTF_FP))
			return ct->size == 4 ? WASM_F32 : WASM_F64;
		return ct->size == 8 ? WASM_I64 : WASM_I32;
	} else if (ctype_isstruct(info)) {
		return classify_struct(cts, ct);
	} else if (ctype_iscomplex(info)) {
		return WASM_T_REF;
	} else if (ctype_isvector(info)) {
		return WASM_T_NYI;
	} else if (ctype_isvoid(info)) {
		return WASM_T_NONE;
	}
	return WASM_I32;
}

// -- Arguments ----------------------------------------------------------------

static LJ_AINLINE bool abi_result(CTState *cts, CCallState *cc, CType *ctr) {
	int t = classify(cts, ctr);
	cc->sig = WASM_SIG_NEW;
	cc->ret = (uint8_t)(t >= 0 ? t + 1 : 0);
	return t != WASM_T_NYI;
}

static LJ_AINLINE bool abi_result_ref(
	CTState *cts, CCallState *cc, CCallAlloc *al, CType *ctr, void *dp) {
	cc->retref = classify(cts, ctr) == WASM_T_REF;
	if (cc->retref) {
		cc->sig = wasm_sig_arg(cc->sig, WASM_I32);
		cc->gpr[al->ngpr++].i = (int32_t)(uintptr_t)dp;
	}
	return true;
}

static ABIArgStatus abi_arg_complex(CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a) {
	int t = classify(cts, a->d);
	if (t == WASM_T_NONE)
		return ABI_ARG_DONE; // Empty structs are not passed.
	if (t == WASM_T_REF) {
		MSize sz = (a->sz + 7) & ~7u;
		if (sz <= al->maxsp - al->nsp) { // Avoid an allocation, if possible.
			al->maxsp -= sz;
			a->ref = (uint8_t *)cc->stack + al->maxsp;
			a->sz = CTSIZE_PTR;
		} else {
			ccall_arg_ref(cts, a);
		}
	}
	return ABI_ARG_OK;
}

static LJ_AINLINE ABIArgStatus abi_arg_struct(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a, TValue *o, int narg) {
	UNUSED(o);
	UNUSED(narg);
	return abi_arg_complex(cts, cc, al, a);
}

static LJ_AINLINE bool abi_arg_reg(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a, void **dp) {
	if (a->va)
		return true;
	int t = a->ref ? WASM_I32 : classify(cts, a->d);
	if (t < 0 || al->ngpr >= CCALL_NARG_GPR)
		return false;
	cc->sig = wasm_sig_arg(cc->sig, t);
	cc->gpr[al->ngpr].l = 0;
	*dp = &cc->gpr[al->ngpr++];
	return true;
}

static LJ_AINLINE CTInfo abi_arg_align(CTState *cts, CType *d) {
	UNUSED(cts);
	return d->info;
}

static LJ_AINLINE void abi_arg_done(CCallState *cc, CCallAlloc *al, CCallArg *a, void *dp) {
	UNUSED(cc);
	UNUSED(al);
	UNUSED(a);
	UNUSED(dp);
}

static LJ_AINLINE bool abi_args_done(CCallState *cc, CCallAlloc *al, CTInfo info) {
	if (info & CTF_VARARG) { // Last argument is a pointer to the varargs.
		if (al->ngpr >= CCALL_NARG_GPR)
			return false;
		cc->sig = wasm_sig_arg(cc->sig, WASM_I32);
		cc->gpr[al->ngpr++].i = (int32_t)(uintptr_t)cc->stack;
	}
	cc->sig = wasm_sig_done(cc->sig, cc->ret);
	return true;
}

// -- Results ------------------------------------------------------------------

static LJ_AINLINE void abi_get_struct(CTState *cts, CCallState *cc, CType *ctr, void *dp) {
	UNUSED(cts);
	memcpy(dp, cc->gpr, ctr->size);
}

static LJ_AINLINE void abi_get_complex(CCallState *cc, CType *ctr, void *dp) {
	UNUSED(cc); // Always returned by reference.
	UNUSED(ctr);
	UNUSED(dp);
}

// -- Signatures ---------------------------------------------------------------

// Get signature of a C function type. Returns 0 if it's not supported.
WasmSig lj_ccall_sig(CTState *cts, CType *ct) {
	WasmSig sig = WASM_SIG_NEW;
	int narg = 0, rt = classify(cts, ctype_rawchild(cts, ct));
	bool va = (ct->info & CTF_VARARG) != 0;
	if (rt == WASM_T_REF)
		sig = wasm_sig_arg(sig, WASM_I32), narg++;
	if (rt == WASM_T_NYI)
		return 0;
	while (ct->sib) {
		ct = ctype_get(cts, ct->sib);
		if (ctype_isfield(ct->info)) {
			int t = classify(cts, ctype_rawchild(cts, ct));
			if (t == WASM_T_NONE)
				continue;
			if (t == WASM_T_NYI)
				return 0;
			sig = wasm_sig_arg(sig, t == WASM_T_REF ? WASM_I32 : t);
			narg++;
		}
	}
	if (va)
		sig = wasm_sig_arg(sig, WASM_I32), narg++;
	if (narg > WASM_MAXARG)
		return 0;
	return wasm_sig_done(sig, rt >= 0 ? rt + 1 : 0);
}

// Readable signature: result type and argument types, e.g. "v(ild)".
const char *lj_ccall_sigstr(lua_State *L, WasmSig sig) {
	char buf[WASM_MAXARG + 3], *p = buf + sizeof(buf);
	WasmSig a = sig >> 3;
	*--p = ')';
	for (; a > 1; a >>= 2)
		*--p = "ilfd"[a & 3];
	*--p = '(';
	*--p = "vilfd"[sig & 7];
	return strdata(lj_str_new(L, p, (size_t)(buf + sizeof(buf) - p)));
}
