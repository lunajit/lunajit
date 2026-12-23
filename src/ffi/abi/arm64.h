// FFI calls: AAPCS64 and its Apple variant for ARM64. See ffi/abi/state.h.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include "ffi/abi/state.h"

// Clang can pass a pointer in x8. Otherwise a buffer of a fixed size is needed
// for structs which are returned in memory.
#if defined(__clang__)
#define CCALL_HAS_RETP 1
#else
#define CCALL_HAS_RETP 0
#endif
#define CCALL_SIZE_RETMEM 4096

// -- Classification of structs ------------------------------------------------

// Alignment of an argument by value: 8 or 16. Apple ignores the fields.
static CTInfo abi_arg_align(CTState *cts, CType *ct) {
#if LJ_TARGET_OSX
	UNUSED(cts);
	return ct->info;
#else
	CTSize sz;
	if (!ct->sib) {
		CTInfo info = lj_ctype_info(cts, ctype_typeid(cts, ct), &sz);
		return (info & CTF_ALIGN) > CTALIGN_PTR ? CTALIGN(4) : CTALIGN_PTR;
	}
	while (ct->sib) {
		ct = ctype_get(cts, ct->sib);
		CTInfo info = 0;
		if (ctype_isfield(ct->info))
			info = ct->info;
		else if (ctype_isxattrib(ct->info, CTA_SUBTYPE))
			info = lj_ctype_info(cts, ctype_typeid(cts, ctype_rawchild(cts, ct)), &sz);
		if ((info & CTF_ALIGN) > CTALIGN_PTR)
			return CTALIGN(4);
	}
	return CTALIGN_PTR;
#endif
}

// Classify a struct based on its fields:
//   0         passed by reference
//   1         passed in GPRs
//   4 or 8    size of the elements of a homogeneous float/double aggregate (HFA),
//             the upper bits are their number. Passed in FPRs.
static uint32_t classify_struct(CTState *cts, CType *ct) {
	CTSize sz = ct->size;
	uint32_t r = 0, n = 0;
	bool isunion = (ct->info & CTF_UNION) != 0;
	while (ct->sib && n <= 4) {
		uint32_t m = 1;
		CType *sct;
		ct = ctype_get(cts, ct->sib);
		if (ctype_isfield(ct->info)) {
			sct = ctype_rawchild(cts, ct);
			if (ctype_isarray(sct->info) && !sct->size)
				goto noth;
			while (ctype_isarray(sct->info)) {
				CType *cct = ctype_rawchild(cts, sct);
				m *= sct->size / cct->size;
				sct = cct;
			}
			if (ctype_isfp(sct->info)) {
				r |= sct->size;
			} else if (ctype_iscomplex(sct->info)) {
				r |= sct->size >> 1;
				m *= 2;
			} else if (ctype_isstruct(sct->info)) {
				goto substruct;
			} else {
				goto noth;
			}
		} else if (ctype_isbitfield(ct->info) && ctype_bitbsz(ct->info)) {
			goto noth;
		} else if (ctype_isxattrib(ct->info, CTA_SUBTYPE)) {
			sct = ctype_rawchild(cts, ct);
		substruct:
			if (sct->size == 0)
				continue;
			uint32_t s = classify_struct(cts, sct);
			if (s <= 1)
				goto noth;
			r |= s & 255;
			m *= s >> 8;
		} else {
			continue;
		}
		n = !isunion ? n + m : n < m ? m : n;
	}
	if ((r == 4 || r == 8) && n <= 4)
		return r + (n << 8);
noth: // Not a homogeneous float/double aggregate.
	return sz <= 16;
}

// -- Arguments ----------------------------------------------------------------

static LJ_AINLINE bool abi_result(CTState *cts, CCallState *cc, CType *ctr) {
	UNUSED(cts);
	cc->ret = ctype_isfp(ctr->info) || ctype_iscomplex(ctr->info) ? CCALL_RET_FPR : CCALL_RET_GPR;
	return true;
}

static LJ_AINLINE bool abi_result_ref(
	CTState *cts, CCallState *cc, CCallAlloc *al, CType *ctr, void *dp) {
	UNUSED(al);
	cc->retref = false;
	if (ctype_iscomplex(ctr->info))
		return true;
	uint32_t cl = classify_struct(cts, ctr);
	if (cl == 0) {
		if (!CCALL_HAS_RETP && ctr->size > CCALL_SIZE_RETMEM)
			return false;
		cc->retref = true;
		cc->ret = CCALL_RET_MEM;
		cc->retp = dp;
		cc->retsize = ctr->size;
	} else if (cl > 1) {
		cc->ret = CCALL_RET_FPR;
	}
	return true;
}

static LJ_AINLINE ABIArgStatus abi_arg_struct(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a, TValue *o, int narg) {
	UNUSED(cc);
	UNUSED(al);
	UNUSED(o);
	UNUSED(narg);
	uint32_t cl = classify_struct(cts, a->d);
	if (cl == 0)
		ccall_arg_ref(cts, a);
	else if (cl > 1)
		a->fp = (cl & 4) ? 2 : 1;
	return ABI_ARG_OK;
}

static LJ_AINLINE ABIArgStatus abi_arg_complex(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a) {
	UNUSED(cts);
	UNUSED(cc);
	UNUSED(al);
	a->fp = a->sz == 2 * sizeof(float) ? 2 : 1; // Two FPRs, even for floats.
	return ABI_ARG_OK;
}

static LJ_AINLINE bool abi_arg_reg(
	CTState *cts, CCallState *cc, CCallAlloc *al, CCallArg *a, void **dp) {
	if (LJ_TARGET_OSX && a->va) // Apple: all variadic arguments are on the stack.
		return true;
	if (a->fp) {
		MSize n = ctype_isvector(a->d->info) ? 1 : a->fp == 1 ? a->n : a->d->size >> 2;
		if (al->nfpr + n <= CCALL_NARG_FPR) {
			*dp = &cc->fpr[al->nfpr];
			al->nfpr += n;
		} else {
			al->nfpr = CCALL_NARG_FPR; // Prevent reordering.
		}
	} else {
		if (!LJ_TARGET_OSX && !a->ref && abi_arg_align(cts, a->d) > CTALIGN_PTR)
			al->ngpr = (al->ngpr + 1u) & ~1u; // Align to regpair.
		if (al->ngpr + a->n <= CCALL_NARG_GPR) {
			*dp = &cc->gpr[al->ngpr];
			al->ngpr += a->n;
		} else {
			al->ngpr = CCALL_NARG_GPR; // Prevent reordering.
		}
	}
	return true;
}

static LJ_AINLINE void abi_arg_done(CCallState *cc, CCallAlloc *al, CCallArg *a, void *dp) {
	UNUSED(al);
	// Split a float HFA or complex float into separate registers.
	if (a->fp == 2 && (uint8_t *)dp < (uint8_t *)cc->stack) {
		CTSize i = (a->sz >> 2) - 1;
		do {
			((uint64_t *)dp)[i] = ((uint32_t *)dp)[i];
		} while (i--);
	}
}

static LJ_AINLINE bool abi_args_done(CCallState *cc, CCallAlloc *al, CTInfo info) {
	UNUSED(cc);
	UNUSED(al);
	UNUSED(info);
	return true;
}

// -- Call ---------------------------------------------------------------------

// Every call passes values in all argument registers, plus a number of stack
// slots which is rounded up to the next power of two. The callee only looks
// at the arguments it knows about. Vararg functions get their arguments from
// the same places. ffi/ccall.c handles the differences of the Apple ABI.

typedef struct CCallRetGPR {
	GPRArg r0, r1;
} CCallRetGPR;
typedef struct CCallRetFPR {
	double r0, r1, r2, r3;
} CCallRetFPR;

#define CCALL_STACKT0
#define CCALL_STACKT2  , GPRArg, GPRArg
#define CCALL_STACKT4  CCALL_STACKT2 CCALL_STACKT2
#define CCALL_STACKT8  CCALL_STACKT4 CCALL_STACKT4
#define CCALL_STACKT16 CCALL_STACKT8 CCALL_STACKT8
#define CCALL_STACKT32 CCALL_STACKT16 CCALL_STACKT16

#define CCALL_ARGT(n) \
	GPRArg, GPRArg, GPRArg, GPRArg, GPRArg, GPRArg, GPRArg, GPRArg, double, double, double, \
		double, double, double, double, double CCALL_STACKT##n

#define CCALL_ARGS(n) \
	cc->gpr[0], cc->gpr[1], cc->gpr[2], cc->gpr[3], cc->gpr[4], cc->gpr[5], cc->gpr[6], \
		cc->gpr[7], cc->fpr[0].d, cc->fpr[1].d, cc->fpr[2].d, cc->fpr[3].d, cc->fpr[4].d, \
		cc->fpr[5].d, cc->fpr[6].d, cc->fpr[7].d CCALL_STACK##n(cc->stack)

#define CCALL_CALL(rtype, n) ((rtype (*)(CCALL_ARGT(n)))cc->func)(CCALL_ARGS(n))

CCALL_CALLER(gpr, CCallRetGPR)
CCALL_CALLER(fpr, CCallRetFPR)

// The address for a struct returned in memory is passed in x8.
#if CCALL_HAS_RETP
// The Swift calling convention only differs in the use of extra registers.
#undef CCALL_CALL
#define CCALL_CALL(rtype, n) \
	((__attribute__((swiftcall)) rtype (*)(__attribute__((swift_indirect_result)) void *, \
		CCALL_ARGT(n)))cc->func)(cc->retp, CCALL_ARGS(n))

CCALL_CALLER(mem, void)
#else
typedef struct CCallRetMem {
	uint8_t b[CCALL_SIZE_RETMEM];
} CCallRetMem;

CCALL_CALLER(membuf, CCallRetMem)

static LJ_NOINLINE void abi_call_mem(CCallState *cc) {
	CCallRetMem r = abi_call_membuf(cc);
	memcpy(cc->retp, &r, cc->retsize);
}
#endif

static void abi_call(CCallState *cc) {
	switch (cc->ret) {
	case CCALL_RET_GPR: {
		CCallRetGPR r = abi_call_gpr(cc);
		cc->gpr[0] = r.r0;
		cc->gpr[1] = r.r1;
		break;
	}
	case CCALL_RET_FPR: {
		CCallRetFPR r = abi_call_fpr(cc);
		cc->fpr[0].d = r.r0;
		cc->fpr[1].d = r.r1;
		cc->fpr[2].d = r.r2;
		cc->fpr[3].d = r.r3;
		break;
	}
	default: abi_call_mem(cc); break;
	}
}

// -- Results ------------------------------------------------------------------

static void abi_get_struct(CTState *cts, CCallState *cc, CType *ctr, void *dp) {
	uint32_t cl = classify_struct(cts, ctr);
	if (cl & 4) { // Combine float HFA from separate registers.
		for (uint32_t i = 0; i < (cl >> 8); i++)
			((uint32_t *)dp)[i] = cc->fpr[i].lo;
	} else {
		memcpy(dp, cl > 1 ? (void *)cc->fpr : (void *)cc->gpr, ctr->size);
	}
}

static LJ_AINLINE void abi_get_complex(CCallState *cc, CType *ctr, void *dp) {
	if (ctr->size == 2 * sizeof(float)) {
		((float *)dp)[0] = cc->fpr[0].f;
		((float *)dp)[1] = cc->fpr[1].f;
	} else {
		((double *)dp)[0] = cc->fpr[0].d;
		((double *)dp)[1] = cc->fpr[1].d;
	}
}
