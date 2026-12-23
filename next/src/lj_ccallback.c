/*
** FFI C callback handling.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#include "lj_obj.h"

#if LJ_HASFFI

#include "lj_gc.h"
#include "lj_err.h"
#include "lj_tab.h"
#include "lj_state.h"
#include "lj_frame.h"
#include "lj_ctype.h"
#include "lj_cconv.h"
#include "lj_ccall.h"
#include "lj_ccallback.h"
#include "lj_vm.h"

/* -- Callback slots ------------------------------------------------------ */

/*
** Callback function pointers point to a fixed pool of entry points. The pool
** is shared by all Lua states of a process. A slot is owned by the C type
** state which created the callback. The owner table is the only mutable
** global data of the VM, so it's only accessed with atomic operations.
*/
#if CALLBACK_MAX_SLOT
static CTState *callback_owner[CALLBACK_MAX_SLOT];

/* Try to acquire a slot. */
static int callback_slot_acquire(CTState *cts, MSize slot)
{
  CTState *expected = NULL;
  return __atomic_compare_exchange_n(&callback_owner[slot], &expected, cts, 0,
				     __ATOMIC_ACQ_REL, __ATOMIC_RELAXED);
}

/* Convert callback slot number to callback function pointer. */
static void *callback_slot2ptr(CTState *cts, MSize slot)
{
#if CALLBACK_NUM_ENTRY > 1
  CType *ct = ctype_get(cts, cts->cb.cbid[slot]);
  if (ctype_isfp(ctype_rawchild(cts, ct)->info)) slot += CALLBACK_MAX_SLOT;
#else
  UNUSED(cts);
#endif
  return (void *)lj_ccallback_entry[slot];
}

/* Convert callback function pointer to slot number. */
MSize lj_ccallback_ptr2slot(CTState *cts, void *p)
{
  MSize slot;
  for (slot = 0; slot < cts->cb.sizeid; slot++)
    if (cts->cb.cbid[slot] != 0 && callback_slot2ptr(cts, slot) == p)
      return slot;
  return ~0u;  /* Not a known callback function pointer. */
}

/* Release a slot. */
void lj_ccallback_free(CTState *cts, MSize slot)
{
  cts->cb.cbid[slot] = 0;
  __atomic_store_n(&callback_owner[slot], NULL, __ATOMIC_RELEASE);
}

/* Called by the entry points. Runs the callback for a slot. */
void lj_ccallback_run(MSize slot, CCallbackRet *ret, const intptr_t *gpr,
		      const double *fpr, intptr_t *stack)
{
  CTState *cts = __atomic_load_n(&callback_owner[slot], __ATOMIC_ACQUIRE);
  MSize i;
  if (cts == NULL) abort();  /* Callback has been freed. */
  for (i = 0; i < CCALL_NARG_GPR; i++) cts->cb.gpr[i] = gpr[i];
  for (i = 0; i < CCALL_NARG_FPR; i++) cts->cb.fpr[i].d = fpr[i];
  cts->cb.stack = stack;
  cts->cb.slot = slot;
  lj_vm_ffi_callback(cts);
  ret->gpr = cts->cb.gpr[0];
  ret->fpr = cts->cb.fpr[0].d;
}
#elif LJ_TARGET_WASM
/*
** Slots below lj_wasm_sigtab.ncb have an entry in the image. They are shared
** by all states and lj_wasm_owner has the state which created the callback.
** Entries of all other slots are created at runtime for a single state.
*/

/* Called by the entry points, after storing the arguments to cts->cb.gpr. */
void lj_ccallback_run(void *ctsp, uint32_t slot)
{
  CTState *cts = (CTState *)ctsp;
  if (cts == NULL) abort();  /* Callback has been freed. */
  cts->cb.stack = cts->cb.gpr;
  cts->cb.slot = slot;
  lj_vm_ffi_callback(cts);
}

/* Convert callback slot number to callback function pointer. */
static WasmFunc callback_slot2fn(CTState *cts, MSize slot)
{
  MSize ncb = lj_wasm_sigtab.ncb;
  return slot < ncb ? lj_wasm_sigtab.cb[slot] : cts->cb.dyn[slot-ncb].fn;
}

/* Convert callback function pointer to slot number. */
MSize lj_ccallback_ptr2slot(CTState *cts, void *p)
{
  MSize slot;
  for (slot = 0; slot < cts->cb.sizeid; slot++)
    if (cts->cb.cbid[slot] != 0 && (void *)callback_slot2fn(cts, slot) == p)
      return slot;
  return ~0u;  /* Not a known callback function pointer. */
}

/* Release a slot. */
void lj_ccallback_free(CTState *cts, MSize slot)
{
  cts->cb.cbid[slot] = 0;
  if (slot < lj_wasm_sigtab.ncb)
    __atomic_store_n(&lj_wasm_sigtab.owner[slot].cts, NULL, __ATOMIC_RELEASE);
}

/* Get an unused slot for a signature. */
static MSize callback_slot_wasm(CTState *cts, WasmSig sig, CTypeID id)
{
  const WasmSigTab *t = &lj_wasm_sigtab;
  const WasmSigEntry *e = lj_wasm_findsig(sig);
  MSize slot, end, oldsz = cts->cb.sizeid, found = ~0u;
  CCallbackDyn *d;
  if (!cts->cb.cbid) {
    MSize sz = t->ncb + 8;
    cts->cb.cbid = lj_mem_newvec(cts->L, sz, CTypeID1);
    cts->cb.sizeid = oldsz = sz;
    memset(cts->cb.cbid, 0, sz*sizeof(CTypeID1));
    cts->cb.dyn = lj_mem_newvec(cts->L, 8, CCallbackDyn);
    memset(cts->cb.dyn, 0, 8*sizeof(CCallbackDyn));
  }
  if (e) {
    for (slot = e->cb0, end = slot + e->ncb; slot < end; slot++) {
      void *expected = NULL;
      if (__atomic_compare_exchange_n(&t->owner[slot].cts, &expected,
	    (void *)cts, 0, __ATOMIC_ACQ_REL, __ATOMIC_RELAXED)) {
	t->owner[slot].arg = (WasmArg *)cts->cb.gpr;
	cts->cb.cbid[slot] = (CTypeID1)id;
	return slot;
      }
    }
  }
  for (slot = t->ncb; slot < oldsz; slot++) {
    if (cts->cb.cbid[slot] == 0) {
      if (found == ~0u) found = slot;
      if (cts->cb.dyn[slot-t->ncb].sig == sig) {  /* Reuse the same entry. */
	cts->cb.cbid[slot] = (CTypeID1)id;
	return slot;
      }
    }
  }
  if (found == ~0u) {
    MSize n = oldsz - t->ncb;
    found = oldsz;
    if (oldsz + n > 65535) lj_err_caller(cts->L, LJ_ERR_FFI_CBACKOV);
    lj_mem_reallocvec(cts->L, cts->cb.dyn, n, 2*n, CCallbackDyn);
    memset(cts->cb.dyn + n, 0, n*sizeof(CCallbackDyn));
    cts->cb.cbid = (CTypeID1 *)lj_mem_realloc(cts->L, cts->cb.cbid,
      oldsz*(MSize)sizeof(CTypeID1), (oldsz+n)*(MSize)sizeof(CTypeID1));
    memset(cts->cb.cbid + oldsz, 0, n*sizeof(CTypeID1));
    cts->cb.sizeid = oldsz + n;
  }
  d = &cts->cb.dyn[found - t->ncb];
  {
    WasmFunc fn = lj_wasm_callback(cts, found, sig, (WasmArg *)cts->cb.gpr,
				   d->fn);
    if (!fn) lj_err_caller(cts->L, LJ_ERR_FFI_CBACKOV);
    d->fn = fn;
    d->sig = sig;
  }
  cts->cb.cbid[found] = (CTypeID1)id;
  return found;
}
#else
/* Missing support for this architecture. */
#define callback_slot_acquire(cts, slot)	(UNUSED(cts), UNUSED(slot), 0)
#define callback_slot2ptr(cts, slot)	(UNUSED(cts), UNUSED(slot), NULL)

MSize lj_ccallback_ptr2slot(CTState *cts, void *p)
{
  UNUSED(cts); UNUSED(p);
  return ~0u;
}

void lj_ccallback_free(CTState *cts, MSize slot)
{
  UNUSED(cts); UNUSED(slot);
}
#endif

/* Release all slots of a C type state. */
void lj_ccallback_freestate(CTState *cts)
{
  MSize slot;
  for (slot = 0; slot < cts->cb.sizeid; slot++)
    if (cts->cb.cbid[slot] != 0)
      lj_ccallback_free(cts, slot);
#if LJ_TARGET_WASM
  {
    MSize i;
    if (cts->cb.dyn) {
      MSize n = cts->cb.sizeid - lj_wasm_sigtab.ncb;
      for (i = 0; i < n; i++)
	if (cts->cb.dyn[i].fn) lj_wasm_callback_free(cts->cb.dyn[i].fn);
      lj_mem_freevec(cts->g, cts->cb.dyn, n, CCallbackDyn);
    }
    for (i = 0; i < WASM_NCACHE; i++)
      if (cts->cb.cache[i].call)
	lj_wasm_callback_free((WasmFunc)cts->cb.cache[i].call);
  }
#endif
}

/* -- C callback entry ---------------------------------------------------- */

/* Target-specific handling of register arguments. Similar to lj_ccall.c. */
#if LJ_TARGET_X64 && LJ_ABI_WIN

/* Windows/x64 argument registers are strictly positional (use ngpr). */
#define CALLBACK_HANDLE_REGARG \
  if (isfp) { \
    if (ngpr < maxgpr) { sp = &cts->cb.fpr[ngpr++]; UNUSED(nfpr); goto done; } \
  } else { \
    if (ngpr < maxgpr) { sp = &cts->cb.gpr[ngpr++]; goto done; } \
  }

#elif LJ_TARGET_X64

#define CALLBACK_HANDLE_REGARG \
  if (isfp) { \
    if (nfpr + n <= CCALL_NARG_FPR) { \
      sp = &cts->cb.fpr[nfpr]; \
      nfpr += n; \
      goto done; \
    } \
  } else { \
    if (ngpr + n <= maxgpr) { \
      sp = &cts->cb.gpr[ngpr]; \
      ngpr += n; \
      goto done; \
    } \
  }

#elif LJ_TARGET_ARM64

#define CALLBACK_HANDLE_REGARG \
  if (isfp) { \
    if (nfpr + n <= CCALL_NARG_FPR) { \
      sp = &cts->cb.fpr[nfpr]; \
      nfpr += n; \
      goto done; \
    } else { \
      nfpr = CCALL_NARG_FPR;  /* Prevent reordering. */ \
    } \
  } else { \
    if (!LJ_TARGET_OSX && n > 1) \
      ngpr = (ngpr + 1u) & ~1u;  /* Align to regpair. */ \
    if (ngpr + n <= maxgpr) { \
      sp = &cts->cb.gpr[ngpr]; \
      ngpr += n; \
      goto done; \
    } else { \
      ngpr = CCALL_NARG_GPR;  /* Prevent reordering. */ \
    } \
  }

#elif LJ_TARGET_WASM

#define CALLBACK_HANDLE_REGARG \
  UNUSED(isfp); UNUSED(maxgpr); \
  sp = (WasmArg *)stack + ngpr++; \
  goto done;

#else
#error "Missing calling convention definitions for this architecture"
#endif

/* Convert and push callback arguments to Lua stack. */
static void callback_conv_args(CTState *cts, lua_State *L)
{
  TValue *o = L->top;
  intptr_t *stack = cts->cb.stack;
  MSize slot = cts->cb.slot;
  CTypeID id = 0, rid, fid;
  int gcsteps = 0;
  CType *ct;
  GCfunc *fn;
  int fntp;
  MSize ngpr = 0, nsp = 0, maxgpr = CCALL_NARG_GPR;
#if CCALL_NARG_FPR
  MSize nfpr = 0;
#endif

  if (slot < cts->cb.sizeid && (id = cts->cb.cbid[slot]) != 0) {
    ct = ctype_get(cts, id);
    rid = ctype_cid(ct->info);  /* Return type. x86: +(spadj<<16). */
    fn = funcV(lj_tab_getint(cts->miscmap, (int32_t)slot));
    fntp = LJ_TFUNC;
  } else {  /* Must set up frame first, before throwing the error. */
    ct = NULL;
    rid = 0;
    fn = (GCfunc *)L;
    fntp = LJ_TTHREAD;
  }
  /* Continuation returns from callback. */
  if (LJ_FR2) {
    (o++)->u64 = LJ_CONT_FFI_CALLBACK;
    (o++)->u64 = rid;
  } else {
    o->u32.lo = LJ_CONT_FFI_CALLBACK;
    o->u32.hi = rid;
    o++;
  }
  setframe_gc(o, obj2gco(fn), fntp);
  if (LJ_FR2) o++;
  setframe_ftsz(o, ((char *)(o+1) - (char *)L->base) + FRAME_CONT);
  L->top = L->base = ++o;
  if (!ct)
    lj_err_caller(cts->L, LJ_ERR_FFI_BADCBACK);
  if (isluafunc(fn))
    setcframe_pc(L->cframe, proto_bc(funcproto(fn))+1);
  lj_state_checkstack(L, LUA_MINSTACK);  /* May throw. */
  o = L->base;  /* Might have been reallocated. */


  fid = ct->sib;
  while (fid) {
    CType *ctf = ctype_get(cts, fid);
    if (!ctype_isattrib(ctf->info)) {
      CType *cta;
      void *sp;
      CTSize sz;
      int isfp;
      MSize n;
      lj_assertCTS(ctype_isfield(ctf->info), "field expected");
      cta = ctype_rawchild(cts, ctf);
      isfp = ctype_isfp(cta->info);
      sz = (cta->size + CTSIZE_PTR-1) & ~(CTSIZE_PTR-1);
      n = sz / CTSIZE_PTR;  /* Number of GPRs or stack slots needed. */

      CALLBACK_HANDLE_REGARG  /* Handle register arguments. */

      /* Otherwise pass argument on stack. */
      if (CCALL_ALIGN_STACKARG && LJ_32 && sz == 8)
	nsp = (nsp + 1) & ~1u;  /* Align 64 bit argument on stack. */
#if CCALL_PACK_STACKARG
      nsp = (nsp + cta->size-1) & ~(cta->size-1);
      sp = (uint8_t *)stack + nsp;
      nsp += cta->size;
#else
      sp = &stack[nsp];
      nsp += n;
#endif

    done:
      if (LJ_BE && cta->size < CTSIZE_PTR
	 )
	sp = (void *)((uint8_t *)sp + CTSIZE_PTR-cta->size);
      gcsteps += lj_cconv_tv_ct(cts, cta, 0, o++, sp);
    }
    fid = ctf->sib;
  }
  L->top = o;
  while (gcsteps-- > 0)
    lj_gc_check(L);
}

/* Convert Lua object to callback result. */
static void callback_conv_result(CTState *cts, lua_State *L, TValue *o)
{
  CType *ctr = ctype_raw(cts, (uint16_t)(L->base-3)->u64);
  if (!ctype_isvoid(ctr->info)) {
    uint8_t *dp = (uint8_t *)&cts->cb.gpr[0];
#if CCALL_NUM_FPR
    if (ctype_isfp(ctr->info))
      dp = (uint8_t *)&cts->cb.fpr[0];
#endif
    lj_cconv_ct_tv(cts, ctr, dp, o, 0);
#ifdef CALLBACK_HANDLE_RET
    CALLBACK_HANDLE_RET
#endif
    /* Extend returned integers to (at least) 32 bits. */
    if (ctype_isinteger_or_bool(ctr->info) && ctr->size < 4) {
      if (ctr->info & CTF_UNSIGNED)
	*(uint32_t *)dp = ctr->size == 1 ? (uint32_t)*(uint8_t *)dp :
					   (uint32_t)*(uint16_t *)dp;
      else
	*(int32_t *)dp = ctr->size == 1 ? (int32_t)*(int8_t *)dp :
					  (int32_t)*(int16_t *)dp;
    }
#if LJ_TARGET_X64
    /* Always zero-extend results to 64 bits. */
    if (ctr->size <= 4 && ctype_isinteger_or_bool(ctr->info))
      *(uint64_t *)dp = (uint64_t)*(uint32_t *)dp;
#endif
  }
}

/* Select the thread for a callback. This is the thread which called the C
** function. But an event loop may also run a callback after this call has
** returned. The thread may have yielded, ended or been freed since then.
*/
void lj_ccallback_thread(CTState *cts)
{
  global_State *g = cts->g;
  lua_State *L = cts->L, *mainL = mainthread(g);
  if (L->cframe == NULL && (L != mainL || L->status != LUA_OK)) {
    GCRef *root = &g->gcroot[GCROOT_FFI_CBTHREAD];
    /* NOBARRIER: g->gcroot[] is a GC root. A thread is never black. */
    if (gcref(*root) == NULL)
      setgcref(*root, obj2gco(lj_state_new(mainL)));
    L = gco2th(gcref(*root));
    setgcrefr(L->env, mainL->env);
    cts->L = L;
  }
}

/* Enter callback. */
lua_State * LJ_FASTCALL lj_ccallback_enter(CTState *cts, void *cf)
{
  lua_State *L = cts->L;
  global_State *g = cts->g;
  lj_assertG(L != NULL, "uninitialized cts->L in callback");
  lj_assertG(!isdead(g, obj2gco(L)), "dead cts->L in callback");
  if (tvref(g->jit_base)) {
    setstrV(L, L->top++, lj_err_str(L, LJ_ERR_FFI_BADCBACK));
    if (g->panic) g->panic(L);
    exit(EXIT_FAILURE);
  }
  lj_trace_abort(g);  /* Never record across callback. */
  setgcref(g->cur_L, obj2gco(L));
  /* Setup C frame. */
  cframe_prev(cf) = L->cframe;
  setcframe_L(cf, L);
  cframe_errfunc(cf) = -1;
  cframe_nres(cf) = 0;
  L->cframe = cf;
  callback_conv_args(cts, L);
  return L;  /* Now call the function on this stack. */
}

/* Leave callback. */
void LJ_FASTCALL lj_ccallback_leave(CTState *cts, TValue *o)
{
  lua_State *L = cts->L;
  GCfunc *fn;
  TValue *obase = L->base;
  L->base = L->top;  /* Keep continuation frame for throwing errors. */
  if (o >= L->base) {
    /* PC of RET* is lost. Point to last line for result conv. errors. */
    fn = curr_func(L);
    if (isluafunc(fn)) {
      GCproto *pt = funcproto(fn);
      setcframe_pc(L->cframe, proto_bc(pt)+pt->sizebc+1);
    }
  }
  callback_conv_result(cts, L, o);
  /* Finally drop C frame and continuation frame. */
  L->top -= 2+2*LJ_FR2;
  L->base = obase;
  L->cframe = cframe_prev(L->cframe);
  cts->cb.slot = 0;  /* Blacklist C function that called the callback. */
}

/* -- C callback management ----------------------------------------------- */

/* Get an unused slot in the callback slot table. */
static MSize callback_slot_new(CTState *cts, CType *ct)
{
  CTypeID id = ctype_typeid(cts, ct);
#if LJ_TARGET_WASM
  return callback_slot_wasm(cts, lj_ccall_sig(cts, ct), id);
#else
  MSize slot;
  if (CALLBACK_MAX_SLOT && !cts->cb.cbid) {
    cts->cb.cbid = lj_mem_newvec(cts->L, CALLBACK_MAX_SLOT, CTypeID1);
    cts->cb.sizeid = CALLBACK_MAX_SLOT;
    memset(cts->cb.cbid, 0, CALLBACK_MAX_SLOT*sizeof(CTypeID1));
  }
  for (slot = 0; slot < cts->cb.sizeid; slot++) {
    if (cts->cb.cbid[slot] == 0 && callback_slot_acquire(cts, slot)) {
      cts->cb.cbid[slot] = (CTypeID1)id;
      return slot;
    }
  }
  lj_err_caller(cts->L, LJ_ERR_FFI_CBACKOV);
  return 0;  /* unreachable */
#endif
}

/* Check for function pointer and supported argument/result types. */
static CType *callback_checkfunc(CTState *cts, CType *ct)
{
  int narg = 0;
  if (!ctype_isptr(ct->info) || (LJ_64 && ct->size != CTSIZE_PTR))
    return NULL;
  ct = ctype_rawchild(cts, ct);
  if (ctype_isfunc(ct->info)) {
    CType *ctr = ctype_rawchild(cts, ct);
    CTypeID fid = ct->sib;
    if (!(ctype_isvoid(ctr->info) || ctype_isenum(ctr->info) ||
	  ctype_isptr(ctr->info) || (ctype_isnum(ctr->info) && ctr->size <= 8)))
      return NULL;
    if ((ct->info & CTF_VARARG))
      return NULL;
    while (fid) {
      CType *ctf = ctype_get(cts, fid);
      if (!ctype_isattrib(ctf->info)) {
	CType *cta;
	lj_assertCTS(ctype_isfield(ctf->info), "field expected");
	cta = ctype_rawchild(cts, ctf);
	if (!(ctype_isenum(cta->info) || ctype_isptr(cta->info) ||
	      (ctype_isnum(cta->info) && cta->size <= 8)) ||
	    ++narg >= LUA_MINSTACK-3)
	  return NULL;
      }
      fid = ctf->sib;
    }
    return ct;
  }
  return NULL;
}

/* Create a new callback and return the callback function pointer. */
void *lj_ccallback_new(CTState *cts, CType *ct, GCfunc *fn)
{
  ct = callback_checkfunc(cts, ct);
  if (ct) {
    MSize slot = callback_slot_new(cts, ct);
    GCtab *t = cts->miscmap;
    setfuncV(cts->L, lj_tab_setint(cts->L, t, (int32_t)slot), fn);
    lj_gc_anybarriert(cts->L, t);
#if LJ_TARGET_WASM
    return (void *)callback_slot2fn(cts, slot);
#else
    return callback_slot2ptr(cts, slot);
#endif
  }
  return NULL;  /* Bad conversion. */
}

#endif
