/*
** Interpreter interface definitions.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#ifndef _LJ_VM_H
#define _LJ_VM_H

#include <math.h>

#include "lj_obj.h"

/* Entry points of the interpreter. */
LJ_FUNCA void lj_vm_call(lua_State *L, TValue *base, int nres1);
LJ_FUNCA int lj_vm_pcall(lua_State *L, TValue *base, int nres1, ptrdiff_t ef);
typedef TValue *(*lua_CPFunction)(lua_State *L, lua_CFunction func, void *ud);
LJ_FUNCA int lj_vm_cpcall(lua_State *L, lua_CFunction func, void *ud,
			 lua_CPFunction cp);
LJ_FUNCA int lj_vm_resume(lua_State *L, TValue *base, int nres1, ptrdiff_t ef);
LJ_FUNCA_NORET void LJ_FASTCALL lj_vm_unwind_c(void *cframe, int errcode);
LJ_FUNCA_NORET void LJ_FASTCALL lj_vm_unwind_ff(void *cframe);

/* Defined in lib_base.c. Rethrows the error of a wrapped coroutine. */
LJ_FUNCA_NORET void LJ_FASTCALL lj_ffh_coroutine_wrap_err(lua_State *L,
							 lua_State *co);

/* Status of a C frame for errors caught by a pcall frame. The other values
** are error codes.
*/
#define LJ_VMUNWIND_FF	(-1)

/* Run the interpreter until it returns to C. Only used by lj_vm_enter():
** - call: call the function with the frame at L->base.
** - ret: return the results from O to L->top to the frame at L->base.
** - err: return the error message at L->base from a pcall frame.
*/
#if LJ_VM_TAIL
/* The caller has already saved all registers. */
#define VMCONV		__attribute__((preserve_none))
LJ_FUNCA VMCONV int lj_vm_run_call(lua_State *L);
LJ_FUNCA VMCONV int lj_vm_run_ret(lua_State *L, TValue *o);
LJ_FUNCA VMCONV int lj_vm_run_err(lua_State *L);
#else
enum { LJ_VMRUN_CALL, LJ_VMRUN_RET, LJ_VMRUN_ERR };
LJ_FUNCA int lj_vm_run(lua_State *L, int mode, TValue *o);
#define lj_vm_run_call(L)	lj_vm_run((L), LJ_VMRUN_CALL, NULL)
#define lj_vm_run_ret(L, o)	lj_vm_run((L), LJ_VMRUN_RET, (o))
#define lj_vm_run_err(L)	lj_vm_run((L), LJ_VMRUN_ERR, NULL)
#endif

/* Miscellaneous functions. */
LJ_FUNC LJ_CONSTF double lj_vm_foldarith(double x, double y, int op);
/* Declared in lj_obj.h:
** static LJ_AINLINE int32_t lj_vm_num2int(double x);
** static LJ_AINLINE int64_t lj_vm_num2int_check(double x);
** LJ_FUNC LJ_CONSTF int64_t lj_vm_num2i64(double x);
** LJ_FUNC LJ_CONSTF uint64_t lj_vm_num2u64(double x);
** LJ_FUNC LJ_CONSTF int32_t lj_vm_tobit(double x);
*/

/* Rounding. Keeps the sign of zero. */
#if LJ_TARGET_ARM64 || LJ_TARGET_WASM
#define lj_vm_floor	floor
#define lj_vm_ceil	ceil
#else
static LJ_AINLINE double lj_vm_floor(double x)
{
  double r = fabs(x);
  if (LJ_UNLIKELY(!(r < 4503599627370496.0))) return x;
  r = copysign((r + 4503599627370496.0) - 4503599627370496.0, x);
  return r - (x < r ? 1.0 : 0.0);
}
static LJ_AINLINE double lj_vm_ceil(double x)
{
  return -lj_vm_floor(-x);
}
#endif
#if LJ_TARGET_X64
static LJ_AINLINE double lj_vm_sqrt(double x)
{
  __m128d v = _mm_set_sd(x);
  return _mm_cvtsd_f64(_mm_sqrt_sd(v, v));
}
#else
#define lj_vm_sqrt	sqrt
#endif
#ifdef LUAJIT_NO_LOG2
#define lj_vm_log2(x)	(log((x)) * 1.4426950408889634074)
#else
#define lj_vm_log2	log2
#endif

/* Continuations for metamethods. Continuation IDs 0 and 1 are special, see
** lj_frame.h. They are only ever compared and never called.
*/
enum {
  LJ_CONT_CAT = 2,	/* Continue with concatenation. */
  LJ_CONT_RA,		/* Store result in RA from instruction. */
  LJ_CONT_NOP,		/* Do nothing, just continue execution. */
  LJ_CONT_CONDT,	/* Branch if result is true. */
  LJ_CONT_CONDF,	/* Branch if result is false. */
  LJ_CONT_HOOK		/* Continue from hook yield. */
};

#define lj_cont_cat	((ASMFunction)(uintptr_t)LJ_CONT_CAT)
#define lj_cont_ra	((ASMFunction)(uintptr_t)LJ_CONT_RA)
#define lj_cont_nop	((ASMFunction)(uintptr_t)LJ_CONT_NOP)
#define lj_cont_condt	((ASMFunction)(uintptr_t)LJ_CONT_CONDT)
#define lj_cont_condf	((ASMFunction)(uintptr_t)LJ_CONT_CONDF)
#define lj_cont_hook	((ASMFunction)(uintptr_t)LJ_CONT_HOOK)

#endif
