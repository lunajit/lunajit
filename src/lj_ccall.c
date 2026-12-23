/*
** FFI C call handling.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#include "lj_obj.h"

#if LJ_HASFFI

#include "lj_gc.h"
#include "lj_err.h"
#include "lj_str.h"
#include "lj_tab.h"
#include "lj_state.h"
#include "lj_ctype.h"
#include "lj_cconv.h"
#include "lj_cdata.h"
#include "lj_ccall.h"

/* Target-specific handling of register arguments. */
#if LJ_TARGET_X64 && LJ_ABI_WIN
/* -- Windows/x64 calling conventions ------------------------------------- */

#define CCALL_HANDLE_STRUCTRET \
  /* Return structs of size 1, 2, 4 or 8 in a GPR. */ \
  cc->retref = !(sz == 1 || sz == 2 || sz == 4 || sz == 8); \
  if (cc->retref) cc->gpr[ngpr++] = (GPRArg)dp;

#define CCALL_HANDLE_COMPLEXRET \
  CCALL_HANDLE_STRUCTRET \
  cc->ret = CCALL_RET_GPR;

#define CCALL_HANDLE_COMPLEXRET2 \
  if (!cc->retref) \
    *(int64_t *)dp = *(int64_t *)sp;  /* Copy complex float from GPRs. */

#define CCALL_HANDLE_STRUCTARG \
  /* Pass structs of size 1, 2, 4 or 8 in a GPR by value. */ \
  if (!(sz == 1 || sz == 2 || sz == 4 || sz == 8)) { \
    rp = cdataptr(lj_cdata_new(cts, did, sz)); \
    sz = CTSIZE_PTR;  /* Pass all other structs by reference. */ \
  }

#define CCALL_HANDLE_COMPLEXARG \
  /* Pass complex float in a GPR and complex double by reference. */ \
  if (sz != 2*sizeof(float)) { \
    rp = cdataptr(lj_cdata_new(cts, did, sz)); \
    sz = CTSIZE_PTR; \
  }

/* Windows/x64 argument registers are strictly positional (use ngpr). */
#define CCALL_HANDLE_REGARG \
  if (isfp) { \
    if (ngpr < maxgpr) { dp = &cc->fpr[ngpr++]; nfpr = ngpr; goto done; } \
  } else { \
    if (ngpr < maxgpr) { dp = &cc->gpr[ngpr++]; goto done; } \
  }

#elif LJ_TARGET_X64
/* -- POSIX/x64 calling conventions --------------------------------------- */

#define CCALL_HANDLE_STRUCTRET \
  int rcl[2]; rcl[0] = rcl[1] = 0; \
  if (ccall_classify_struct(cts, ctr, rcl, 0)) { \
    cc->retref = 1;  /* Return struct by reference. */ \
    cc->gpr[ngpr++] = (GPRArg)dp; \
  } else { \
    cc->retref = 0;  /* Return small structs in registers. */ \
    /* Integer class takes precedence. */ \
    if (rcl[0] == CCALL_RCL_SSE) \
      cc->ret = (rcl[1] & CCALL_RCL_INT) ? CCALL_RET_MIXED : CCALL_RET_FPR; \
    else if (rcl[1] == CCALL_RCL_SSE) \
      cc->ret = CCALL_RET_MIXED; \
  }

#define CCALL_HANDLE_STRUCTRET2 \
  int rcl[2]; rcl[0] = rcl[1] = 0; \
  ccall_classify_struct(cts, ctr, rcl, 0); \
  ccall_struct_ret(cc, rcl, dp, ctr->size);

#define CCALL_HANDLE_COMPLEXRET \
  /* Complex values are returned in one or two FPRs. */ \
  cc->retref = 0;

#define CCALL_HANDLE_COMPLEXRET2 \
  if (ctr->size == 2*sizeof(float)) {  /* Copy complex float from FPR. */ \
    *(int64_t *)dp = cc->fpr[0].l[0]; \
  } else {  /* Copy non-contiguous complex double from FPRs. */ \
    ((int64_t *)dp)[0] = cc->fpr[0].l[0]; \
    ((int64_t *)dp)[1] = cc->fpr[1].l[0]; \
  }

#define CCALL_HANDLE_STRUCTARG \
  int rcl[2]; rcl[0] = rcl[1] = 0; \
  if (!ccall_classify_struct(cts, d, rcl, 0)) { \
    cc->nsp = nsp; cc->ngpr = ngpr; cc->nfpr = nfpr; \
    if (ccall_struct_arg(cc, cts, d, rcl, o, narg)) goto err_nyi; \
    nsp = cc->nsp; ngpr = cc->ngpr; nfpr = cc->nfpr; \
    continue; \
  } else {  /* Pass all other structs by value on stack. */ \
    onstack = 1; \
  }

#define CCALL_HANDLE_COMPLEXARG \
  isfp = 2;  /* Pass complex in FPRs or on stack. Needs postprocessing. */

#define CCALL_HANDLE_REGARG \
  if (isfp) {  /* Try to pass argument in FPRs. */ \
    int n2 = ctype_isvector(d->info) ? 1 : n; \
    if (nfpr + n2 <= CCALL_NARG_FPR) { \
      dp = &cc->fpr[nfpr]; \
      nfpr += n2; \
      goto done; \
    } \
  } else {  /* Try to pass argument in GPRs. */ \
    /* Note that reordering is explicitly allowed in the x64 ABI. */ \
    if (!onstack && n <= 2 && ngpr + n <= maxgpr) { \
      dp = &cc->gpr[ngpr]; \
      ngpr += n; \
      goto done; \
    } \
  }

#elif LJ_TARGET_ARM64
/* -- ARM64 calling conventions ------------------------------------------- */

#define CCALL_HANDLE_STRUCTRET \
  unsigned int cl = ccall_classify_struct(cts, ctr); \
  cc->retref = !cl; \
  if (cc->retref) { \
    if (!CCALL_HAS_RETP && sz > CCALL_SIZE_RETMEM) goto err_nyi; \
    cc->ret = CCALL_RET_MEM; \
    cc->retp = dp; cc->retsize = sz; \
  } else if (cl > 1) { \
    cc->ret = CCALL_RET_FPR; \
  }

#define CCALL_HANDLE_STRUCTRET2 \
  unsigned int cl = ccall_classify_struct(cts, ctr); \
  if ((cl & 4)) { /* Combine float HFA from separate registers. */ \
    CTSize i = (cl >> 8) - 1; \
    do { ((uint32_t *)dp)[i] = cc->fpr[i].lo; } while (i--); \
  } else { \
    if (cl > 1) sp = (uint8_t *)&cc->fpr[0]; \
    memcpy(dp, sp, ctr->size); \
  }

#define CCALL_HANDLE_COMPLEXRET \
  /* Complex values are returned in one or two FPRs. */ \
  cc->retref = 0;

#define CCALL_HANDLE_COMPLEXRET2 \
  if (ctr->size == 2*sizeof(float)) {  /* Copy complex float from FPRs. */ \
    ((float *)dp)[0] = cc->fpr[0].f; \
    ((float *)dp)[1] = cc->fpr[1].f; \
  } else {  /* Copy complex double from FPRs. */ \
    ((double *)dp)[0] = cc->fpr[0].d; \
    ((double *)dp)[1] = cc->fpr[1].d; \
  }

#define CCALL_HANDLE_STRUCTARG \
  unsigned int cl = ccall_classify_struct(cts, d); \
  if (cl == 0) {  /* Pass struct by reference. */ \
    rp = cdataptr(lj_cdata_new(cts, did, sz)); \
    sz = CTSIZE_PTR; \
  } else if (cl > 1) {  /* Pass struct in FPRs or on stack. */ \
    isfp = (cl & 4) ? 2 : 1; \
  }  /* else: Pass struct in GPRs or on stack. */

#define CCALL_HANDLE_COMPLEXARG \
  /* Pass complex by value in separate (!) FPRs or on stack. */ \
  isfp = sz == 2*sizeof(float) ? 2 : 1;

#define CCALL_HANDLE_REGARG \
  if (LJ_TARGET_OSX && isva) { \
    /* IOS: All variadic arguments are on the stack. */ \
  } else if (isfp) {  /* Try to pass argument in FPRs. */ \
    int n2 = ctype_isvector(d->info) ? 1 : \
	     isfp == 1 ? n : (d->size >> (4-isfp)); \
    if (nfpr + n2 <= CCALL_NARG_FPR) { \
      dp = &cc->fpr[nfpr]; \
      nfpr += n2; \
      goto done; \
    } else { \
      nfpr = CCALL_NARG_FPR;  /* Prevent reordering. */ \
    } \
  } else {  /* Try to pass argument in GPRs. */ \
    if (!LJ_TARGET_OSX && !rp && ccall_struct_align(cts, d) > CTALIGN_PTR) \
      ngpr = (ngpr + 1u) & ~1u;  /* Align to regpair. */ \
    if (ngpr + n <= maxgpr) { \
      dp = &cc->gpr[ngpr]; \
      ngpr += n; \
      goto done; \
    } else { \
      ngpr = maxgpr;  /* Prevent reordering. */ \
    } \
  }

#elif LJ_TARGET_WASM
/* -- wasm32 calling conventions ------------------------------------------ */

#define CCALL_HANDLE_STRUCTRET \
  cc->retref = (ccall_wasm_type(cts, ctr) == WASM_T_REF); \
  if (cc->retref) { \
    cc->sig = wasm_sig_arg(cc->sig, WASM_I32); \
    cc->gpr[ngpr++].i = (int32_t)(uintptr_t)dp; \
  }

#define CCALL_HANDLE_COMPLEXRET CCALL_HANDLE_STRUCTRET
#define CCALL_HANDLE_COMPLEXRET2

/* Pass by reference to a copy. Avoid an allocation, if possible. */
#define CCALL_HANDLE_STRUCTARG \
  if (wt == WASM_T_NONE) continue;  /* Empty structs are not passed. */ \
  if (wt == WASM_T_REF) { \
    MSize asz = (sz + 7) & ~7u; \
    wt = WASM_I32; \
    if (asz <= maxsp - nsp) { \
      maxsp -= asz; \
      rp = (uint8_t *)cc->stack + maxsp; \
    } else { \
      rp = cdataptr(lj_cdata_new(cts, did, sz)); \
    } \
    sz = CTSIZE_PTR; \
  }

#define CCALL_HANDLE_COMPLEXARG CCALL_HANDLE_STRUCTARG

#define CCALL_HANDLE_REGARG \
  if (!isva) { \
    if (wt < 0 || ngpr >= maxgpr) goto err_nyi; \
    cc->sig = wasm_sig_arg(cc->sig, wt); \
    dp = &cc->gpr[ngpr++]; \
    ((GPRArg *)dp)->l = 0; \
    goto done; \
  }

#else
#error "Missing calling convention definitions for this architecture"
#endif

#ifndef CCALL_HANDLE_STRUCTRET2
#define CCALL_HANDLE_STRUCTRET2 \
  memcpy(dp, sp, ctr->size);  /* Copy struct return value from GPRs. */
#endif

/* -- x86 OSX ABI struct classification ----------------------------------- */


/* -- x64 struct classification ------------------------------------------- */

#if LJ_TARGET_X64 && !LJ_ABI_WIN

/* Register classes for x64 struct classification. */
#define CCALL_RCL_INT	1
#define CCALL_RCL_SSE	2
#define CCALL_RCL_MEM	4
/* NYI: classify vectors. */

static int ccall_classify_struct(CTState *cts, CType *ct, int *rcl, CTSize ofs);

/* Classify a C type. */
static void ccall_classify_ct(CTState *cts, CType *ct, int *rcl, CTSize ofs)
{
  if (ctype_isarray(ct->info)) {
    CType *cct = ctype_rawchild(cts, ct);
    CTSize eofs, esz = cct->size, asz = ct->size;
    for (eofs = 0; eofs < asz; eofs += esz)
      ccall_classify_ct(cts, cct, rcl, ofs+eofs);
  } else if (ctype_isstruct(ct->info)) {
    ccall_classify_struct(cts, ct, rcl, ofs);
  } else {
    int cl = ctype_isfp(ct->info) ? CCALL_RCL_SSE : CCALL_RCL_INT;
    lj_assertCTS(ctype_hassize(ct->info),
		 "classify ctype %08x without size", ct->info);
    if ((ofs & (ct->size-1))) cl = CCALL_RCL_MEM;  /* Unaligned. */
    rcl[(ofs >= 8)] |= cl;
  }
}

/* Recursively classify a struct based on its fields. */
static int ccall_classify_struct(CTState *cts, CType *ct, int *rcl, CTSize ofs)
{
  if (ct->size > 16) return CCALL_RCL_MEM;  /* Too big, gets memory class. */
  while (ct->sib) {
    CTSize fofs;
    ct = ctype_get(cts, ct->sib);
    fofs = ofs+ct->size;
    if (ctype_isfield(ct->info))
      ccall_classify_ct(cts, ctype_rawchild(cts, ct), rcl, fofs);
    else if (ctype_isbitfield(ct->info) && ctype_bitbsz(ct->info))
      rcl[(fofs >= 8)] |= CCALL_RCL_INT;  /* NYI: unaligned bitfields? */
    else if (ctype_isxattrib(ct->info, CTA_SUBTYPE))
      ccall_classify_struct(cts, ctype_rawchild(cts, ct), rcl, fofs);
  }
  return ((rcl[0]|rcl[1]) & CCALL_RCL_MEM);  /* Memory class? */
}

/* Try to split up a small struct into registers. */
static int ccall_struct_reg(CCallState *cc, CTState *cts, GPRArg *dp, int *rcl)
{
  MSize ngpr = cc->ngpr, nfpr = cc->nfpr;
  uint32_t i;
  UNUSED(cts);
  for (i = 0; i < 2; i++) {
    lj_assertCTS(!(rcl[i] & CCALL_RCL_MEM), "pass mem struct in reg");
    if ((rcl[i] & CCALL_RCL_INT)) {  /* Integer class takes precedence. */
      if (ngpr >= CCALL_NARG_GPR) return 1;  /* Register overflow. */
      cc->gpr[ngpr++] = dp[i];
    } else if ((rcl[i] & CCALL_RCL_SSE)) {
      if (nfpr >= CCALL_NARG_FPR) return 1;  /* Register overflow. */
      cc->fpr[nfpr++].l[0] = dp[i];
    }
  }
  cc->ngpr = ngpr; cc->nfpr = nfpr;
  return 0;  /* Ok. */
}

/* Pass a small struct argument. */
static int ccall_struct_arg(CCallState *cc, CTState *cts, CType *d, int *rcl,
			    TValue *o, int narg)
{
  GPRArg dp[2];
  dp[0] = dp[1] = 0;
  /* Convert to temp. struct. */
  lj_cconv_ct_tv(cts, d, (uint8_t *)dp, o, CCF_ARG(narg));
  if (ccall_struct_reg(cc, cts, dp, rcl)) {
    /* Register overflow? Pass on stack. */
    MSize nsp = cc->nsp, sz = rcl[1] ? 2*CTSIZE_PTR : CTSIZE_PTR;
    MSize align = (1u << ctype_align(d->info)) - 1;
    if (nsp + sz > CCALL_SIZE_STACK)
      return 1;  /* Too many arguments. */
    if (CCALL_ALIGN_STACKARG && align > CTSIZE_PTR-1)
      nsp = (nsp + align) & ~align;  /* Align argument on stack. */
    cc->nsp = nsp + sz;
    memcpy((uint8_t *)cc->stack + nsp, dp, sz);
  }
  return 0;  /* Ok. */
}

/* Combine returned small struct. */
static void ccall_struct_ret(CCallState *cc, int *rcl, uint8_t *dp, CTSize sz)
{
  GPRArg sp[2];
  MSize ngpr = 0, nfpr = 0;
  uint32_t i;
  for (i = 0; i < 2; i++) {
    if ((rcl[i] & CCALL_RCL_INT)) {  /* Integer class takes precedence. */
      sp[i] = cc->gpr[ngpr++];
    } else if ((rcl[i] & CCALL_RCL_SSE)) {
      sp[i] = cc->fpr[nfpr++].l[0];
    }
  }
  memcpy(dp, sp, sz);
}
#endif

/* -- ARM hard-float ABI struct classification ---------------------------- */


/* -- ARM64 ABI struct classification ------------------------------------- */

#if LJ_TARGET_ARM64

#if !LJ_TARGET_OSX
/* Alignment of pass-by-value structs: 8 or 16. */
static CTInfo ccall_struct_align_arm64(CTState *cts, CType *ct)
{
  CTSize sz;
  if (ct->sib) {
    while (ct->sib) {
      ct = ctype_get(cts, ct->sib);
      if (ctype_isfield(ct->info)) {
	if ((ct->info & CTF_ALIGN) > CTALIGN_PTR) return CTALIGN(4);
      } else if (ctype_isxattrib(ct->info, CTA_SUBTYPE)) {
	CType *sct = ctype_rawchild(cts, ct);
	CTInfo info = lj_ctype_info(cts, ctype_typeid(cts, sct), &sz);
	if ((info & CTF_ALIGN) > CTALIGN_PTR) return CTALIGN(4);
      }
    }
  } else  {
    CTInfo info = lj_ctype_info(cts, ctype_typeid(cts, ct), &sz);
    if ((info & CTF_ALIGN) > CTALIGN_PTR) return CTALIGN(4);
  }
  return CTALIGN_PTR;
}
#define ccall_struct_align(cts, ct)	ccall_struct_align_arm64((cts), (ct))
#endif

/* Classify a struct based on its fields. */
static unsigned int ccall_classify_struct(CTState *cts, CType *ct)
{
  CTSize sz = ct->size;
  unsigned int r = 0, n = 0, isu = (ct->info & CTF_UNION);
  while (ct->sib && n <= 4) {
    unsigned int m = 1;
    CType *sct;
    ct = ctype_get(cts, ct->sib);
    if (ctype_isfield(ct->info)) {
      sct = ctype_rawchild(cts, ct);
      if (ctype_isarray(sct->info) && !sct->size) goto noth;
      while (ctype_isarray(sct->info)) {
	CType *cct = ctype_rawchild(cts, sct);
	m *= sct->size / cct->size;
	sct = cct;
      }
      if (ctype_isfp(sct->info)) {
	r |= sct->size;
	if (!isu) n += m; else if (n < m) n = m;
      } else if (ctype_iscomplex(sct->info)) {
	r |= (sct->size >> 1);
	if (!isu) n += 2*m; else if (n < 2*m) n = 2*m;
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
      if (sct->size > 0) {
	unsigned int s = ccall_classify_struct(cts, sct), sn;
	if (s <= 1) goto noth;
	r |= (s & 255);
	sn = (s >> 8) * m;
	if (!isu) n += sn; else if (n < sn) n = sn;
      }
    }
  }
  if ((r == 4 || r == 8) && n <= 4)
    return r + (n << 8);
noth:  /* Not a homogeneous float/double aggregate. */
  return (sz <= 16);  /* Return structs of size <= 16 in GPRs. */
}

#endif

/* -- wasm32 ABI classification ------------------------------------------- */

#if LJ_TARGET_WASM

/* Results of classification, in addition to the value types. */
enum {
  WASM_T_REF = -1,	/* Pass by reference to a copy. */
  WASM_T_NONE = -2,	/* Not passed at all. */
  WASM_T_NYI = -3
};

static int ccall_wasm_type(CTState *cts, CType *ct);

/* A struct or union with a single scalar element is passed like the element,
** unless it has padding. The element may be nested.
*/
static int ccall_wasm_struct(CTState *cts, CType *ct)
{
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
	if (ect->size != cct->size) return WASM_T_REF;
	cct = ect;
      }
      if (ctype_isrefarray(cct->info)) continue;  /* Empty array. */
      sz = cct->size;
      et = ccall_wasm_type(cts, cct);
    } else if (ctype_isbitfield(ct->info)) {
      if (!gcref(ct->name)) continue;
      sz = ctype_bitcsz(ct->info);
      et = sz == 8 ? WASM_I64 : WASM_I32;
    } else {
      continue;
    }
    if (et == WASM_T_NONE) continue;
    if (et < 0 || t >= 0) return WASM_T_REF;  /* Not a single scalar. */
    t = et;
    esize = sz;
  }
  return t >= 0 && esize != size ? WASM_T_REF : t;
}

/* Classify an argument or result. */
static int ccall_wasm_type(CTState *cts, CType *ct)
{
  CTInfo info = ct->info;
  if (ctype_isnum(info)) {
    if (ct->size > 8) return WASM_T_NYI;
    if ((info & CTF_FP)) return ct->size == 4 ? WASM_F32 : WASM_F64;
    return ct->size == 8 ? WASM_I64 : WASM_I32;
  } else if (ctype_isstruct(info)) {
    return ccall_wasm_struct(cts, ct);
  } else if (ctype_iscomplex(info)) {
    return WASM_T_REF;
  } else if (ctype_isvector(info)) {
    return WASM_T_NYI;
  } else if (ctype_isvoid(info)) {
    return WASM_T_NONE;
  }
  return WASM_I32;
}

/* Get signature of a C function type. Returns 0 if it's not supported. */
WasmSig lj_ccall_sig(CTState *cts, CType *ct)
{
  WasmSig sig = WASM_SIG_NEW;
  int narg = 0, rt = ccall_wasm_type(cts, ctype_rawchild(cts, ct));
  int va = (ct->info & CTF_VARARG) != 0;
  if (rt == WASM_T_REF) sig = wasm_sig_arg(sig, WASM_I32), narg++;
  if (rt == WASM_T_NYI) return 0;
  while (ct->sib) {
    ct = ctype_get(cts, ct->sib);
    if (ctype_isfield(ct->info)) {
      int t = ccall_wasm_type(cts, ctype_rawchild(cts, ct));
      if (t == WASM_T_NONE) continue;
      if (t == WASM_T_NYI) return 0;
      sig = wasm_sig_arg(sig, t == WASM_T_REF ? WASM_I32 : t);
      narg++;
    }
  }
  if (va) sig = wasm_sig_arg(sig, WASM_I32), narg++;
  if (narg > WASM_MAXARG) return 0;
  return wasm_sig_done(sig, rt >= 0 ? rt+1 : 0);
}

/* Readable signature: result type and argument types, e.g. "v(ild)". */
const char *lj_ccall_sigstr(lua_State *L, WasmSig sig)
{
  char buf[WASM_MAXARG+3], *p = buf + sizeof(buf);
  WasmSig a = sig >> 3;
  *--p = ')';
  for (; a > 1; a >>= 2) *--p = "ilfd"[a & 3];
  *--p = '(';
  *--p = "vilfd"[sig & 7];
  return strdata(lj_str_new(L, p, (size_t)(buf + sizeof(buf) - p)));
}

#endif

/* -- MIPS64 ABI struct classification ---------------------------- */


#ifndef ccall_struct_align
/* Alignment of pass-by-value structs. */
#define ccall_struct_align(cts, ct)	((ct)->info & CTF_ALIGN)
#endif

/* -- Common C call handling ---------------------------------------------- */

/* Infer the destination CTypeID for a vararg argument.
** Note: may reallocate cts->tab and invalidate CType pointers.
*/
CTypeID lj_ccall_ctid_vararg(CTState *cts, cTValue *o)
{
  if (tvisnumber(o)) {
    return CTID_DOUBLE;
  } else if (tviscdata(o)) {
    CTypeID id = cdataV(o)->ctypeid;
    CType *s = ctype_get(cts, id);
    if (ctype_isrefarray(s->info)) {
      return lj_ctype_intern(cts,
	       CTINFO(CT_PTR, CTALIGN_PTR|ctype_cid(s->info)), CTSIZE_PTR);
    } else if (ctype_isstruct(s->info) || ctype_isfunc(s->info)) {
      /* NYI: how to pass a struct by value in a vararg argument? */
      return lj_ctype_intern(cts, CTINFO(CT_PTR, CTALIGN_PTR|id), CTSIZE_PTR);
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

/* Copies of arguments may live in the C frame, too. */
#define ccall_inframe(cc, p) \
  ((uintptr_t)(p) - (uintptr_t)(cc)->stack < sizeof((cc)->stack))

/* Setup arguments for C call.
** Note: may reallocate cts->tab and invalidate CType pointers.
*/
static int ccall_set_args(lua_State *L, CTState *cts, CType *ct,
			  CCallState *cc)
{
  int gcsteps = 0;
  TValue *o, *top = L->top;
  CTypeID fid;
  CTInfo info = ct->info;  /* lj_ccall_ctid_vararg may invalidate ct pointer. */
  CType *ctr;
  MSize maxgpr, ngpr = 0, nsp = 0, narg;
#if CCALL_NARG_FPR
  MSize nfpr = 0;
#endif
  MSize maxsp = CCALL_SIZE_STACK;

#if LJ_TARGET_WASM
  cc->sig = WASM_SIG_NEW;
#else
  /* Clear unused regs to get some determinism in case of misdeclaration. */
  memset(cc->gpr, 0, sizeof(cc->gpr));
#endif
#if CCALL_NUM_FPR
  memset(cc->fpr, 0, sizeof(cc->fpr));
#endif

  maxgpr = CCALL_NARG_GPR;
  cc->nref = 0;

  /* Perform required setup for some result types. */
  ctr = ctype_rawchild(cts, ct);
#if LJ_TARGET_X64 && !LJ_ABI_WIN
  cc->ret = ctype_iscomplex(ctr->info) ? CCALL_RET_FPR :
	    ctype_isstruct(ctr->info) ? CCALL_RET_GPR : CCALL_RET_MIXED;
#else
  cc->ret = (ctype_isfp(ctr->info) || ctype_iscomplex(ctr->info)) ?
	    CCALL_RET_FPR : CCALL_RET_GPR;
#endif
  if (ctype_isvector(ctr->info)) {
    if (!(CCALL_VECTOR_REG && (ctr->size == 8 || ctr->size == 16)))
      goto err_nyi;
    cc->ret = CCALL_RET_VECTOR;
  } else if (ctype_iscomplex(ctr->info) || ctype_isstruct(ctr->info)) {
    /* Preallocate cdata object and anchor it after arguments. */
    CTSize sz = ctr->size;
    GCcdata *cd = lj_cdata_new(cts, ctype_cid(info), sz);
    void *dp = cdataptr(cd);
    setcdataV(L, L->top++, cd);
    if (ctype_isstruct(ctr->info)) {
      CCALL_HANDLE_STRUCTRET
    } else {
      CCALL_HANDLE_COMPLEXRET
    }
  }

#if LJ_TARGET_WASM
  {
    int rt = ccall_wasm_type(cts, ctr);
    if (rt == WASM_T_NYI) goto err_nyi;
    cc->ret = (uint8_t)(rt >= 0 ? rt+1 : 0);
  }
#endif

  /* Skip initial attributes. */
  fid = ct->sib;
  while (fid) {
    CType *ctf = ctype_get(cts, fid);
    if (!ctype_isattrib(ctf->info)) break;
    fid = ctf->sib;
  }

#if LJ_TARGET_ARM64 && LJ_ABI_WIN
  if ((info & CTF_VARARG)) {
    nsp -= maxgpr * CTSIZE_PTR;  /* May end up with negative nsp. */
    ngpr = maxgpr;
    nfpr = CCALL_NARG_FPR;
  }
#endif

  /* Walk through all passed arguments. */
  for (o = L->base+1, narg = 1; o < top; o++, narg++) {
    CTypeID did;
    CType *d;
    CTSize sz;
    MSize n, isfp = 0, isva = 0;
    void *dp, *rp = NULL;
#if LJ_TARGET_X64 && !LJ_ABI_WIN
    int onstack = 0;
#endif
#if LJ_TARGET_WASM
    int wt;
#endif

    if (fid) {  /* Get argument type from field. */
      CType *ctf = ctype_get(cts, fid);
      fid = ctf->sib;
      lj_assertL(ctype_isfield(ctf->info), "field expected");
      did = ctype_cid(ctf->info);
    } else {
      if (!(info & CTF_VARARG))
	lj_err_caller(L, LJ_ERR_FFI_NUMARG);  /* Too many arguments. */
      did = lj_ccall_ctid_vararg(cts, o);  /* Infer vararg type. */
      isva = 1;
    }
    d = ctype_raw(cts, did);
    sz = d->size;
#if LJ_TARGET_WASM
    wt = ccall_wasm_type(cts, d);
#endif

    /* Find out how (by value/ref) and where (GPR/FPR) to pass an argument. */
    if (ctype_isnum(d->info)) {
      if (sz > 8) goto err_nyi;
      if ((d->info & CTF_FP))
	isfp = 1;
    } else if (ctype_isvector(d->info)) {
      if (CCALL_VECTOR_REG && (sz == 8 || sz == 16))
	isfp = 1;
      else
	goto err_nyi;
    } else if (ctype_isstruct(d->info)) {
      CCALL_HANDLE_STRUCTARG
    } else if (ctype_iscomplex(d->info)) {
      CCALL_HANDLE_COMPLEXARG
    } else if (!(CCALL_PACK_STACKARG && ctype_isenum(d->info))) {
      sz = CTSIZE_PTR;
    }
    n = (sz + CTSIZE_PTR-1) / CTSIZE_PTR;  /* Number of GPRs or stack slots needed. */

    CCALL_HANDLE_REGARG  /* Handle register arguments. */

    /* Otherwise pass argument on stack. */
    if (CCALL_ALIGN_STACKARG) {  /* Align argument on stack. */
      MSize align = (1u << ctype_align(ccall_struct_align(cts, d))) - 1;
#if LJ_TARGET_ARM64 && LJ_TARGET_OSX
      isva |= ctype_isstruct(d->info);
#endif
      if (rp || (CCALL_PACK_STACKARG && isva && align < CTSIZE_PTR-1))
	align = CTSIZE_PTR-1;
      nsp = (nsp + align) & ~align;
    }
#if LJ_TARGET_ARM64 && LJ_ABI_WIN
    /* A negative nsp points into cc->gpr. Blame MS for their messy ABI. */
    dp = ((uint8_t *)cc->stack) + (int32_t)nsp;
#else
    dp = ((uint8_t *)cc->stack) + nsp;
#endif
    nsp += CCALL_PACK_STACKARG ? sz : n * CTSIZE_PTR;
    if ((int32_t)nsp > (int32_t)maxsp) {  /* Too many arguments. */
    err_nyi:
      lj_err_caller(L, LJ_ERR_FFI_NYICALL);
    }
    isva = 0;

  done:
    if (rp) {  /* Pass by reference. */
      gcsteps++;
      *(void **)dp = rp;
      dp = rp;
    }
    lj_cconv_ct_tv(cts, d, (uint8_t *)dp, o, CCF_ARG(narg));
    if (rp && !ccall_inframe(cc, rp)) {
      /* Anchor the copy: a callback may run the GC. But keep the argument,
      ** since it may anchor objects the copy points to.
      */
      ptrdiff_t oofs = savestack(L, o), topofs = savestack(L, top);
      setcdataV(L, L->top, (GCcdata *)rp - 1);
      L->top++;
      cc->nref++;
      lj_state_checkstack(L, LUA_MINSTACK);  /* May reallocate the stack. */
      o = restorestack(L, oofs);
      top = restorestack(L, topofs);
    }
    /* Extend passed integers to 32 bits at least. */
    if (ctype_isinteger_or_bool(d->info) && d->size < 4 &&
	(!CCALL_PACK_STACKARG || !((uintptr_t)dp & 3))) {  /* Assumes LJ_LE. */
      if (d->info & CTF_UNSIGNED)
	*(uint32_t *)dp = d->size == 1 ? (uint32_t)*(uint8_t *)dp :
					 (uint32_t)*(uint16_t *)dp;
      else
	*(int32_t *)dp = d->size == 1 ? (int32_t)*(int8_t *)dp :
					(int32_t)*(int16_t *)dp;
    }
#if LJ_TARGET_X64 && LJ_ABI_WIN
    if (isva) {  /* Windows/x64 mirrors varargs in both register sets. */
      if (nfpr == ngpr)
	cc->gpr[ngpr-1] = cc->fpr[ngpr-1].l[0];
      else
	cc->fpr[ngpr-1].l[0] = cc->gpr[ngpr-1];
    }
#else
    UNUSED(isva);
#endif
#if LJ_TARGET_X64 && !LJ_ABI_WIN
    if (isfp == 2 && n == 2 && (uint8_t *)dp == (uint8_t *)&cc->fpr[nfpr-2]) {
      cc->fpr[nfpr-1].d[0] = cc->fpr[nfpr-2].d[1];  /* Split complex double. */
      cc->fpr[nfpr-2].d[1] = 0;
    }
#elif LJ_TARGET_ARM64
    if (isfp == 2 && (uint8_t *)dp < (uint8_t *)cc->stack) {
      /* Split float HFA or complex float into separate registers. */
      CTSize i = (sz >> 2) - 1;
      do { ((uint64_t *)dp)[i] = ((uint32_t *)dp)[i]; } while (i--);
    }
#else
    UNUSED(isfp);
#endif
  }
  if (fid) lj_err_caller(L, LJ_ERR_FFI_NUMARG);  /* Too few arguments. */
#if LJ_TARGET_ARM64 && LJ_ABI_WIN
  if ((int32_t)nsp < 0) nsp = 0;
#endif

#if LJ_TARGET_X64
  cc->nfpr = nfpr;  /* Required for vararg functions. */
#elif LJ_TARGET_WASM
  if ((info & CTF_VARARG)) {  /* Last argument is a pointer to the varargs. */
    if (ngpr >= maxgpr) goto err_nyi;
    cc->sig = wasm_sig_arg(cc->sig, WASM_I32);
    cc->gpr[ngpr++].i = (int32_t)(uintptr_t)cc->stack;
  }
  cc->sig = wasm_sig_done(cc->sig, cc->ret);
#endif
  cc->nsp = (nsp + CTSIZE_PTR-1) & ~(CTSIZE_PTR-1);
  return gcsteps;
}

/* -- Calls to C functions ------------------------------------------------ */

#if defined(__clang__)
#define CCALL_NOSANITIZE	__attribute__((no_sanitize("function")))
#else
#define CCALL_NOSANITIZE
#endif

#if !(LJ_TARGET_X64 && !LJ_ABI_WIN) && !LJ_TARGET_WASM
#define CCALL_STACK0(s)
#define CCALL_STACK2(s)		, (s)[0], (s)[1]
#define CCALL_STACK4(s)		CCALL_STACK2(s) CCALL_STACK2((s)+2)
#define CCALL_STACK8(s)		CCALL_STACK4(s) CCALL_STACK4((s)+4)
#define CCALL_STACK16(s)	CCALL_STACK8(s) CCALL_STACK8((s)+8)
#define CCALL_STACK32(s)	CCALL_STACK16(s) CCALL_STACK16((s)+16)

/* Select a call with enough stack slots. */
#define CCALL_CALLER(name, rtype) \
CCALL_NOSANITIZE static rtype ccall_call_##name(CCallState *cc) \
{ \
  MSize n = cc->nsp / CTSIZE_PTR; \
  if (n == 0) return CCALL_CALL(rtype, 0); \
  if (n <= 2) return CCALL_CALL(rtype, 2); \
  if (n <= 4) return CCALL_CALL(rtype, 4); \
  if (n <= 8) return CCALL_CALL(rtype, 8); \
  if (n <= 16) return CCALL_CALL(rtype, 16); \
  return CCALL_CALL(rtype, 32); \
}

#endif

#if LJ_TARGET_X64 && !LJ_ABI_WIN

/*
** Every call passes values in all argument registers, plus a fixed number of
** stack slots. The callee only looks at the arguments it knows about. All
** calls use the convention for vararg functions, which only adds an upper
** limit for the number of FPRs in AL.
*/

typedef double CCallFPR __attribute__((vector_size(16)));

typedef struct CCallRetGPR { GPRArg r0, r1; } CCallRetGPR;
typedef struct CCallRetFPR { double r0, r1; } CCallRetFPR;
typedef struct CCallRetMixed { GPRArg r0; double r1; } CCallRetMixed;

/* Stack slots. These are too big for registers, so they are copied as-is. */
typedef struct CCallStackS { GPRArg w[8]; } CCallStackS;
typedef struct CCallStackL { GPRArg w[CCALL_NUM_STACK+1]; } CCallStackL;

#define CCALL_FPR(i)		(*(const CCallFPR *)&cc->fpr[i])
#define CCALL_REGS \
  cc->gpr[0], cc->gpr[1], cc->gpr[2], cc->gpr[3], cc->gpr[4], cc->gpr[5], \
  CCALL_FPR(0), CCALL_FPR(1), CCALL_FPR(2), CCALL_FPR(3), \
  CCALL_FPR(4), CCALL_FPR(5), CCALL_FPR(6), CCALL_FPR(7)
#define CCALL_STACK(type)	(*(const type *)cc->stack)
#define CCALL_FUNC(rtype)	((rtype (*)(GPRArg, ...))cc->func)

/* Call C function and store the registers with the return value. */
CCALL_NOSANITIZE LJ_NOINLINE static void ccall_call(CCallState *cc)
{
  switch (cc->ret) {
  case CCALL_RET_MIXED: {  /* All scalars. */
    CCallRetMixed r;
    if (cc->nsp == 0)
      r = CCALL_FUNC(CCallRetMixed)(CCALL_REGS);
    else if (cc->nsp <= sizeof(CCallStackS))
      r = CCALL_FUNC(CCallRetMixed)(CCALL_REGS, CCALL_STACK(CCallStackS));
    else
      r = CCALL_FUNC(CCallRetMixed)(CCALL_REGS, CCALL_STACK(CCallStackL));
    cc->gpr[0] = r.r0; cc->fpr[0].d[0] = r.r1;
    break;
    }
  case CCALL_RET_GPR: {
    CCallRetGPR r =
      CCALL_FUNC(CCallRetGPR)(CCALL_REGS, CCALL_STACK(CCallStackL));
    cc->gpr[0] = r.r0; cc->gpr[1] = r.r1;
    break;
    }
  case CCALL_RET_FPR: {
    CCallRetFPR r =
      CCALL_FUNC(CCallRetFPR)(CCALL_REGS, CCALL_STACK(CCallStackL));
    cc->fpr[0].d[0] = r.r0; cc->fpr[1].d[0] = r.r1;
    break;
    }
  default:
    *(CCallFPR *)&cc->fpr[0] =
      CCALL_FUNC(CCallFPR)(CCALL_REGS, CCALL_STACK(CCallStackL));
    break;
  }
}

#elif LJ_TARGET_X64

/*
** The first four arguments are either passed in a GPR or an FPR. But an FP
** argument for a vararg function is passed in both. So all calls pass four FP
** values to a vararg function. Unused registers of CCallState are zero.
*/

#define CCALL_SLOT(i)		(ccall_slot(cc, (i)))

#define CCALL_CALL(rtype, n) \
  ((rtype (*)(double, ...))cc->func)( \
    CCALL_SLOT(0), CCALL_SLOT(1), CCALL_SLOT(2), CCALL_SLOT(3) \
    CCALL_STACK##n(cc->stack))

static LJ_AINLINE double ccall_slot(CCallState *cc, int i)
{
  FPRArg r;
  r.l[0] = cc->gpr[i] | cc->fpr[i].l[0];
  return r.d[0];
}

CCALL_CALLER(gpr, GPRArg)
CCALL_CALLER(fpr, double)

/* Call C function and store the register with the return value. */
static void ccall_call(CCallState *cc)
{
  if (cc->ret == CCALL_RET_FPR)
    cc->fpr[0].d[0] = ccall_call_fpr(cc);
  else
    cc->gpr[0] = ccall_call_gpr(cc);
}

#elif LJ_TARGET_ARM64

/*
** Every call passes values in all argument registers, plus a number of stack
** slots which is rounded up to the next power of two. The callee only looks
** at the arguments it knows about. Vararg functions get their arguments from
** the same places. ccall_set_args() handles the differences of the Apple ABI.
*/

typedef struct CCallRetGPR { GPRArg r0, r1; } CCallRetGPR;
typedef struct CCallRetFPR { double r0, r1, r2, r3; } CCallRetFPR;

#define CCALL_STACKT0
#define CCALL_STACKT2		, GPRArg, GPRArg
#define CCALL_STACKT4		CCALL_STACKT2 CCALL_STACKT2
#define CCALL_STACKT8		CCALL_STACKT4 CCALL_STACKT4
#define CCALL_STACKT16		CCALL_STACKT8 CCALL_STACKT8
#define CCALL_STACKT32		CCALL_STACKT16 CCALL_STACKT16

#define CCALL_ARGT(n) \
  GPRArg, GPRArg, GPRArg, GPRArg, GPRArg, GPRArg, GPRArg, GPRArg, \
  double, double, double, double, double, double, double, double \
  CCALL_STACKT##n

#define CCALL_ARGS(n) \
  cc->gpr[0], cc->gpr[1], cc->gpr[2], cc->gpr[3], \
  cc->gpr[4], cc->gpr[5], cc->gpr[6], cc->gpr[7], \
  cc->fpr[0].d, cc->fpr[1].d, cc->fpr[2].d, cc->fpr[3].d, \
  cc->fpr[4].d, cc->fpr[5].d, cc->fpr[6].d, cc->fpr[7].d \
  CCALL_STACK##n(cc->stack)

#define CCALL_CALL(rtype, n) \
  ((rtype (*)(CCALL_ARGT(n)))cc->func)(CCALL_ARGS(n))

CCALL_CALLER(gpr, CCallRetGPR)
CCALL_CALLER(fpr, CCallRetFPR)

/* The address for a struct returned in memory is passed in x8. */
#undef CCALL_CALL
#if CCALL_HAS_RETP
/* The Swift calling convention only differs in the use of extra registers. */
#define CCALL_CALL(rtype, n) \
  ((__attribute__((swiftcall)) rtype (*)( \
    __attribute__((swift_indirect_result)) void *, \
    CCALL_ARGT(n)))cc->func)(cc->retp, CCALL_ARGS(n))

CCALL_CALLER(mem, void)
#else
typedef struct CCallRetMem { uint8_t b[CCALL_SIZE_RETMEM]; } CCallRetMem;

#define CCALL_CALL(rtype, n) \
  ((rtype (*)(CCALL_ARGT(n)))cc->func)(CCALL_ARGS(n))

CCALL_CALLER(membuf, CCallRetMem)

static LJ_NOINLINE void ccall_call_mem(CCallState *cc)
{
  CCallRetMem r = ccall_call_membuf(cc);
  memcpy(cc->retp, &r, cc->retsize);
}
#endif

/* Call C function and store the registers with the return value. */
static void ccall_call(CCallState *cc)
{
  switch (cc->ret) {
  case CCALL_RET_GPR: {
    CCallRetGPR r = ccall_call_gpr(cc);
    cc->gpr[0] = r.r0; cc->gpr[1] = r.r1;
    break;
    }
  case CCALL_RET_FPR: {
    CCallRetFPR r = ccall_call_fpr(cc);
    cc->fpr[0].d = r.r0; cc->fpr[1].d = r.r1;
    cc->fpr[2].d = r.r2; cc->fpr[3].d = r.r3;
    break;
    }
  default:
    ccall_call_mem(cc);
    break;
  }
}

#elif !LJ_TARGET_WASM
#error "Missing C calls for this architecture"
#endif

/* -- C call handling ----------------------------------------------------- */

/* Get results from C call. */
static int ccall_get_results(lua_State *L, CTState *cts, CType *ct,
			     CCallState *cc, int *ret)
{
  CType *ctr = ctype_rawchild(cts, ct);
  uint8_t *sp = (uint8_t *)&cc->gpr[0];
  if (ctype_isvoid(ctr->info)) {
    *ret = 0;  /* Zero results. */
    return 0;  /* No additional GC step. */
  }
  *ret = 1;  /* One result. */
  if (ctype_isstruct(ctr->info)) {
    /* Return cdata object which is already on top of stack. */
    if (!cc->retref) {
      void *dp = cdataptr(cdataV(L->top-1));  /* Use preallocated object. */
      CCALL_HANDLE_STRUCTRET2
    }
    return 1;  /* One GC step. */
  }
  if (ctype_iscomplex(ctr->info)) {
    /* Return cdata object which is already on top of stack. */
    void *dp = cdataptr(cdataV(L->top-1));  /* Use preallocated object. */
    UNUSED(dp);
    CCALL_HANDLE_COMPLEXRET2
    return 1;  /* One GC step. */
  }
  if (LJ_BE && ctr->size < CTSIZE_PTR &&
      (ctype_isinteger_or_bool(ctr->info) || ctype_isenum(ctr->info)))
    sp += (CTSIZE_PTR - ctr->size);
#if CCALL_NUM_FPR
  if (ctype_isfp(ctr->info) || ctype_isvector(ctr->info))
    sp = (uint8_t *)&cc->fpr[0];
#endif
#ifdef CCALL_HANDLE_RET
  CCALL_HANDLE_RET
#endif
  /* No reference types end up here, so there's no need for the CTypeID. */
  lj_assertL(!(ctype_isrefarray(ctr->info) || ctype_isstruct(ctr->info)),
	     "unexpected reference ctype");
  return lj_cconv_tv_ct(cts, ctr, 0, L->top-1, sp);
}

/* Call C function. */
int lj_ccall_func(lua_State *L, GCcdata *cd)
{
  CTState *cts = ctype_cts(L);
  CType *ct = ctype_raw(cts, cd->ctypeid);
  CTSize sz = CTSIZE_PTR;
  if (ctype_isptr(ct->info)) {
    sz = ct->size;
    ct = ctype_rawchild(cts, ct);
  }
  if (ctype_isfunc(ct->info)) {
    CTypeID id = ctype_typeid(cts, ct);
    CCallState cc;
    int gcsteps, ret;
    cc.func = (void (*)(void))cdata_getptr(cdataptr(cd), sz);
    gcsteps = ccall_set_args(L, cts, ct, &cc);
    cts->cb.slot = ~0u;
#if LJ_TARGET_WASM
    if (!lj_wasm_call(cts->cb.cache, cc.func, cc.sig, cc.gpr))
      lj_err_caller(L, LJ_ERR_FFI_NYICALL);
#else
    ccall_call(&cc);
#endif
    L->top -= cc.nref;  /* The result is below the anchored arguments. */
    if (cts->cb.slot != ~0u) {  /* Blacklist function that called a callback. */
      TValue tv;
      tv.u64 = ((uintptr_t)(void *)cc.func >> 2) | U64x(800000000, 00000000);
      setboolV(lj_tab_set(L, cts->miscmap, &tv), 1);
    }
    ct = ctype_get(cts, id);  /* Table may have been reallocated. */
    gcsteps += ccall_get_results(L, cts, ct, &cc, &ret);
    while (gcsteps-- > 0)
      lj_gc_check(L);
    return ret;
  }
  return -1;  /* Not a function. */
}

#endif
