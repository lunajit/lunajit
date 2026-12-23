// FFI calls: System V calling convention for x86-64. See ffi/abi/state.h.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include "ffi/abi/state.h"

// -- Classification of structs ------------------------------------------------

// Register classes of the two halves of a struct. NYI: classify vectors.
#define RCL_INT 1
#define RCL_SSE 2
#define RCL_MEM 4

static bool classify_struct(CTState *cts, CType *ct, int *rcl, CTSize ofs);

static void classify_ct(CTState *cts, CType *ct, int *rcl, CTSize ofs) {
	if (ctype_isarray(ct->info)) {
		CType *cct = ctype_rawchild(cts, ct);
		for (CTSize eofs = 0; eofs < ct->size; eofs += cct->size)
			classify_ct(cts, cct, rcl, ofs + eofs);
	} else if (ctype_isstruct(ct->info)) {
		classify_struct(cts, ct, rcl, ofs);
	} else {
		lj_assertCTS(ctype_hassize(ct->info), "classify ctype %08x without size", ct->info);
		if (ofs & (ct->size - 1)) // Unaligned.
			rcl[ofs >= 8] |= RCL_MEM;
		else
			rcl[ofs >= 8] |= ctype_isfp(ct->info) ? RCL_SSE : RCL_INT;
	}
}

// Returns false if the struct is passed in memory.
static bool classify_struct(CTState *cts, CType *ct, int *rcl, CTSize ofs) {
	if (ct->size > 16)
		return false;
	while (ct->sib) {
		ct = ctype_get(cts, ct->sib);
		CTSize fofs = ofs + ct->size;
		if (ctype_isfield(ct->info))
			classify_ct(cts, ctype_rawchild(cts, ct), rcl, fofs);
		else if (ctype_isbitfield(ct->info) && ctype_bitbsz(ct->info))
			rcl[fofs >= 8] |= RCL_INT; // NYI: unaligned bitfields?
		else if (ctype_isxattrib(ct->info, CTA_SUBTYPE))
			classify_struct(cts, ctype_rawchild(cts, ct), rcl, fofs);
	}
	return !((rcl[0] | rcl[1]) & RCL_MEM);
}

// -- Arguments ----------------------------------------------------------------

static LJ_AINLINE bool abi_result(CTState *cts, CCallState *cc, CType *ctr) {
	UNUSED(cts);
	cc->ret = ctype_iscomplex(ctr->info)  ? CCALL_RET_FPR
	          : ctype_isstruct(ctr->info) ? CCALL_RET_GPR
	                                      : CCALL_RET_MIXED;
	return true;
}

static LJ_AINLINE bool abi_result_ref(
	CTState *cts, CCallState *cc, CCallAlloc *al, CType *ctr, void *dp) {
	int rcl[2] = {0, 0};
	cc->retref = false;
	if (ctype_iscomplex(ctr->info))
		return true;
	if (!classify_struct(cts, ctr, rcl, 0)) {
		cc->retref = true;
		cc->gpr[al->ngpr++] = (GPRArg)dp;
	} else if (rcl[0] == RCL_SSE) { // Integer class takes precedence.
		cc->ret = (rcl[1] & RCL_INT) ? CCALL_RET_MIXED : CCALL_RET_FPR;
	} else if (rcl[1] == RCL_SSE) {
		cc->ret = CCALL_RET_MIXED;
	}
	return true;
}

// Try to split up a small struct into registers.
static bool struct2regs(CCallState *cc, CCallAlloc *al, const GPRArg *dp, const int *rcl) {
	MSize ngpr = al->ngpr, nfpr = al->nfpr;
	for (int i = 0; i < 2; i++) {
		if (rcl[i] & RCL_INT) { // Integer class takes precedence.
			if (ngpr >= CCALL_NARG_GPR)
				return false;
			cc->gpr[ngpr++] = dp[i];
		} else if (rcl[i] & RCL_SSE) {
			if (nfpr >= CCALL_NARG_FPR)
				return false;
			cc->fpr[nfpr++].l[0] = dp[i];
		}
	}
	al->ngpr = ngpr;
	al->nfpr = nfpr;
	return true;
}

// Pass a struct in registers, or by value on the stack if they are used up.
// ABI_ARG_OK means that it has the class for memory.
static LJ_NOINLINE ABIArgStatus pass_struct(
	CTState *cts, CCallState *cc, CCallAlloc *al, CType *d, TValue *o, int narg) {
	int rcl[2] = {0, 0};
	GPRArg dp[2] = {0, 0};
	if (!classify_struct(cts, d, rcl, 0))
		return ABI_ARG_OK;
	MSize align = (1u << ctype_align(d->info)) - 1;
	lj_cconv_ct_tv(cts, d, (uint8_t *)dp, o, CCF_ARG(narg));
	if (struct2regs(cc, al, dp, rcl))
		return ABI_ARG_DONE;
	MSize sz = rcl[1] ? 2 * CTSIZE_PTR : CTSIZE_PTR;
	if (al->nsp + sz > CCALL_SIZE_STACK)
		return ABI_ARG_NYI; // Too many arguments.
	if (align > CTSIZE_PTR - 1)
		al->nsp = (al->nsp + align) & ~align;
	memcpy((uint8_t *)cc->stack + al->nsp, dp, sz);
	al->nsp += sz;
	return ABI_ARG_DONE;
}

static LJ_AINLINE ABIArgStatus abi_arg_struct(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a, TValue *o, int narg) {
	CCallAlloc tmp = *al; // Keeps the original in registers.
	ABIArgStatus status = pass_struct(cts, cc, &tmp, a->d, o, narg);
	*al = tmp;
	a->stack = status == ABI_ARG_OK;
	return status;
}

static LJ_AINLINE ABIArgStatus abi_arg_complex(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a) {
	UNUSED(cts);
	UNUSED(cc);
	UNUSED(al);
	a->fp = 2; // In FPRs or on the stack.
	return ABI_ARG_OK;
}

static LJ_AINLINE bool abi_arg_reg(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a, void **dp) {
	UNUSED(cts);
	if (a->fp) {
		MSize n = ctype_isvector(a->d->info) ? 1 : a->n;
		if (al->nfpr + n <= CCALL_NARG_FPR) {
			*dp = &cc->fpr[al->nfpr];
			al->nfpr += n;
		}
	} else if (!a->stack && a->n <= 2 && al->ngpr + a->n <= CCALL_NARG_GPR) {
		// Note that reordering is explicitly allowed in the x64 ABI.
		*dp = &cc->gpr[al->ngpr];
		al->ngpr += a->n;
	}
	return true;
}

static LJ_AINLINE CTInfo abi_arg_align(CTState *cts, CType *d) {
	UNUSED(cts);
	return d->info;
}

static LJ_AINLINE void abi_arg_done(CCallState *cc, CCallAlloc *al, CCallArg *a, void *dp) {
	// Split a complex double.
	if (a->fp == 2 && a->n == 2 && dp == (void *)&cc->fpr[al->nfpr - 2]) {
		cc->fpr[al->nfpr - 1].d[0] = cc->fpr[al->nfpr - 2].d[1];
		cc->fpr[al->nfpr - 2].d[1] = 0;
	}
}

static LJ_AINLINE bool abi_args_done(CCallState *cc, CCallAlloc *al, CTInfo info) {
	UNUSED(cc);
	UNUSED(al);
	UNUSED(info);
	return true;
}

// -- Call ---------------------------------------------------------------------

// Every call passes values in all argument registers, plus a fixed number of
// stack slots. The callee only looks at the arguments it knows about. All
// calls use the convention for vararg functions, which only adds an upper
// limit for the number of FPRs in AL.

typedef double CCallFPR __attribute__((vector_size(16)));

typedef struct CCallRetGPR {
	GPRArg r0, r1;
} CCallRetGPR;
typedef struct CCallRetFPR {
	double r0, r1;
} CCallRetFPR;
typedef struct CCallRetMixed {
	GPRArg r0;
	double r1;
} CCallRetMixed;

// Stack slots. These are too big for registers, so they are copied as-is.
typedef struct CCallStackS {
	GPRArg w[8];
} CCallStackS;
typedef struct CCallStackL {
	GPRArg w[CCALL_NUM_STACK + 1];
} CCallStackL;

#define CCALL_FPR(i) (*(const CCallFPR *)&cc->fpr[i])
#define CCALL_REGS \
	cc->gpr[0], cc->gpr[1], cc->gpr[2], cc->gpr[3], cc->gpr[4], cc->gpr[5], CCALL_FPR(0), \
		CCALL_FPR(1), CCALL_FPR(2), CCALL_FPR(3), CCALL_FPR(4), CCALL_FPR(5), CCALL_FPR(6), \
		CCALL_FPR(7)
#define CCALL_STACK(type) (*(const type *)cc->stack)
#define CCALL_FUNC(rtype) ((rtype (*)(GPRArg, ...))cc->func)

CCALL_NOSANITIZE LJ_NOINLINE static void abi_call(CCallState *cc) {
	switch (cc->ret) {
	case CCALL_RET_MIXED: { // All scalars.
		CCallRetMixed r;
		if (cc->nsp == 0)
			r = CCALL_FUNC(CCallRetMixed)(CCALL_REGS);
		else if (cc->nsp <= sizeof(CCallStackS))
			r = CCALL_FUNC(CCallRetMixed)(CCALL_REGS, CCALL_STACK(CCallStackS));
		else
			r = CCALL_FUNC(CCallRetMixed)(CCALL_REGS, CCALL_STACK(CCallStackL));
		cc->gpr[0] = r.r0;
		cc->fpr[0].d[0] = r.r1;
		break;
	}
	case CCALL_RET_GPR: {
		CCallRetGPR r = CCALL_FUNC(CCallRetGPR)(CCALL_REGS, CCALL_STACK(CCallStackL));
		cc->gpr[0] = r.r0;
		cc->gpr[1] = r.r1;
		break;
	}
	case CCALL_RET_FPR: {
		CCallRetFPR r = CCALL_FUNC(CCallRetFPR)(CCALL_REGS, CCALL_STACK(CCallStackL));
		cc->fpr[0].d[0] = r.r0;
		cc->fpr[1].d[0] = r.r1;
		break;
	}
	default:
		*(CCallFPR *)&cc->fpr[0] = CCALL_FUNC(CCallFPR)(CCALL_REGS, CCALL_STACK(CCallStackL));
		break;
	}
}

// -- Results ------------------------------------------------------------------

static void abi_get_struct(CTState *cts, CCallState *cc, CType *ctr, void *dp) {
	int rcl[2] = {0, 0};
	GPRArg sp[2] = {0, 0};
	MSize ngpr = 0, nfpr = 0;
	classify_struct(cts, ctr, rcl, 0);
	for (int i = 0; i < 2; i++) {
		if (rcl[i] & RCL_INT) // Integer class takes precedence.
			sp[i] = cc->gpr[ngpr++];
		else if (rcl[i] & RCL_SSE)
			sp[i] = cc->fpr[nfpr++].l[0];
	}
	memcpy(dp, sp, ctr->size);
}

static LJ_AINLINE void abi_get_complex(CCallState *cc, CType *ctr, void *dp) {
	((int64_t *)dp)[0] = cc->fpr[0].l[0]; // A complex float needs one register.
	if (ctr->size > 2 * sizeof(float))
		((int64_t *)dp)[1] = cc->fpr[1].l[0];
}
