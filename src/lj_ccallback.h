/*
** FFI C callback handling.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#ifndef _LJ_CCALLBACK_H
#define _LJ_CCALLBACK_H

#include "lj_obj.h"
#include "lj_ctype.h"

#if LJ_HASFFI

/* Size of the process-wide pool of callback slots: 32, 64, 128 or 256. */
#if LJ_TARGET_X64 || (LJ_TARGET_ARM64 && !LJ_ABI_WIN)
#ifdef LUAJIT_CALLBACK_SLOTS
#define CALLBACK_MAX_SLOT	LUAJIT_CALLBACK_SLOTS
#else
#define CALLBACK_MAX_SLOT	256
#endif
#else
#define CALLBACK_MAX_SLOT	0
#endif

#if LJ_TARGET_WASM
/* Callback slot with an entry created at runtime. */
typedef struct CCallbackDyn {
  WasmSig sig;		/* Signature of the entry. */
  WasmFunc fn;		/* Entry or NULL. */
} CCallbackDyn;
#endif

#if CALLBACK_MAX_SLOT
/* Number of entry points per slot. Only the POSIX/x64 ABI can return both a
** GPR and an FPR from a C function. All others need separate entry points.
*/
#if LJ_TARGET_X64 && !LJ_ABI_WIN
#define CALLBACK_NUM_ENTRY	1
#else
#define CALLBACK_NUM_ENTRY	2
#endif

/* Return value of a callback: first GPR and first FPR. */
typedef struct CCallbackRet {
  intptr_t gpr;
  double fpr;
} CCallbackRet;

/* Entry points for the callback slots. The second half returns an FPR. */
LJ_DATA const ASMFunction
  lj_ccallback_entry[CALLBACK_NUM_ENTRY*CALLBACK_MAX_SLOT];

LJ_FUNCA void lj_ccallback_run(MSize slot, CCallbackRet *ret,
			      const intptr_t *gpr, const double *fpr,
			      intptr_t *stack);
#endif

/* Really belongs to lj_vm.h. */
LJ_FUNCA void lj_vm_ffi_callback(CTState *cts);

LJ_FUNC MSize lj_ccallback_ptr2slot(CTState *cts, void *p);
LJ_FUNCA void lj_ccallback_thread(CTState *cts);
LJ_FUNCA lua_State * LJ_FASTCALL lj_ccallback_enter(CTState *cts, void *cf);
LJ_FUNCA void LJ_FASTCALL lj_ccallback_leave(CTState *cts, TValue *o);
LJ_FUNC void *lj_ccallback_new(CTState *cts, CType *ct, GCfunc *fn);
LJ_FUNC void lj_ccallback_free(CTState *cts, MSize slot);
LJ_FUNC void lj_ccallback_freestate(CTState *cts);

#endif

#endif
