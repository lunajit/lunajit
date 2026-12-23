// FFI calls: calling convention of Windows for x86-64. See ffi/abi/state.h.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include "ffi/abi/state.h"

// -- Arguments ----------------------------------------------------------------

// Structs and complex numbers of these sizes are passed in a GPR by value. All
// others are passed by reference.
static LJ_AINLINE bool fits_gpr(CTSize sz) { return sz == 1 || sz == 2 || sz == 4 || sz == 8; }

static LJ_AINLINE bool abi_result(CTState *cts, CCallState *cc, CType *ctr) {
	UNUSED(cts);
	cc->ret = ctype_isfp(ctr->info) ? CCALL_RET_FPR : CCALL_RET_GPR;
	return true;
}

static LJ_AINLINE bool abi_result_ref(
	CTState *cts, CCallState *cc, CCallAlloc *al, CType *ctr, void *dp) {
	UNUSED(cts);
	cc->retref = !fits_gpr(ctr->size);
	if (cc->retref)
		cc->gpr[al->ngpr++] = (GPRArg)dp;
	return true;
}

static LJ_AINLINE ABIArgStatus abi_arg_complex(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a) {
	UNUSED(cc);
	UNUSED(al);
	if (!fits_gpr(a->sz))
		ccall_arg_ref(cts, a);
	return ABI_ARG_OK;
}

static LJ_AINLINE ABIArgStatus abi_arg_struct(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a, TValue *o, int narg) {
	UNUSED(o);
	UNUSED(narg);
	return abi_arg_complex(cts, cc, al, a);
}

// The registers are strictly positional, so only NGPR is used.
static LJ_AINLINE bool abi_arg_reg(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a, void **dp) {
	UNUSED(cts);
	if (al->ngpr < CCALL_NARG_GPR) {
		*dp = a->fp ? (void *)&cc->fpr[al->ngpr] : (void *)&cc->gpr[al->ngpr];
		al->ngpr++;
	}
	return true;
}

static LJ_AINLINE CTInfo abi_arg_align(CTState *cts, CType *d) {
	UNUSED(cts);
	return d->info;
}

static LJ_AINLINE void abi_arg_done(CCallState *cc, CCallAlloc *al, CCallArg *a, void *dp) {
	UNUSED(dp);
	if (!a->va)
		return;
	// Mirror variable arguments in both register sets.
	MSize i = al->ngpr - 1;
	if (a->fp)
		cc->gpr[i] = cc->fpr[i].l[0];
	else
		cc->fpr[i].l[0] = cc->gpr[i];
}

static LJ_AINLINE bool abi_args_done(CCallState *cc, CCallAlloc *al, CTInfo info) {
	UNUSED(cc);
	UNUSED(al);
	UNUSED(info);
	return true;
}

// -- Call ---------------------------------------------------------------------

// The first four arguments are either passed in a GPR or an FPR. But an FP
// argument for a vararg function is passed in both. So all calls pass four FP
// values to a vararg function. Unused registers of CCallState are zero.

static LJ_AINLINE double ccall_slot(CCallState *cc, int i) {
	FPRArg r;
	r.l[0] = cc->gpr[i] | cc->fpr[i].l[0];
	return r.d[0];
}

#define CCALL_CALL(rtype, n) \
	((rtype (*)(double, ...))cc->func)(ccall_slot(cc, 0), ccall_slot(cc, 1), ccall_slot(cc, 2), \
		ccall_slot(cc, 3) CCALL_STACK##n(cc->stack))

CCALL_CALLER(gpr, GPRArg)
CCALL_CALLER(fpr, double)

static void abi_call(CCallState *cc) {
	if (cc->ret == CCALL_RET_FPR)
		cc->fpr[0].d[0] = abi_call_fpr(cc);
	else
		cc->gpr[0] = abi_call_gpr(cc);
}

// -- Results ------------------------------------------------------------------

static LJ_AINLINE void abi_get_struct(CTState *cts, CCallState *cc, CType *ctr, void *dp) {
	UNUSED(cts);
	memcpy(dp, cc->gpr, ctr->size);
}

static LJ_AINLINE void abi_get_complex(CCallState *cc, CType *ctr, void *dp) {
	if (!cc->retref)
		memcpy(dp, cc->gpr, ctr->size);
}
