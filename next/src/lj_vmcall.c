/*
** Entry points from C to the interpreter.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#define lj_vmcall_c
#define LUA_CORE

#include "lj_obj.h"
#include "lj_err.h"
#include "lj_meta.h"
#include "lj_state.h"
#include "lj_frame.h"
#include "lj_dispatch.h"
#if LJ_HASFFI
#include "lj_ctype.h"
#include "lj_ccallback.h"
#endif
#include "lj_vm.h"

#if LJ_ABI_WIN
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#include <excpt.h>
#endif

/*
** All C frames of the interpreter are created here. Every one of them needs
** a jump buffer, because a pcall() in the Lua code below it resumes there.
**
** External unwinding additionally needs a personality routine for lj_vm_enter().
** This cannot be expressed in C. But the cleanup attribute makes the compiler
** reference the personality routine for C code (__gcc_personality_v0) and the
** Makefile replaces it with lj_err_unwind_dwarf in the compiler output.
** The personality routine never runs the cleanup function in lj_vm_enter().
**
** Windows has structured exception handling in C, so none of this is needed.
*/

/* Ways to enter the interpreter. */
enum {
  VMENTER_CALL,		/* Unprotected call. */
  VMENTER_PCALL,	/* Protected call. */
  VMENTER_CPCALL,	/* Protected call of a C function. */
  VMENTER_RESUME,	/* Start or resume a coroutine. */
  VMENTER_CALLBACK	/* FFI callback. */
};

/* Arguments for VMENTER_CPCALL. */
typedef struct VMCPCallArgs {
  lua_CPFunction cp;
  lua_CFunction func;
  void *ud;
} VMCPCallArgs;

#if !LJ_ABI_WIN
static LJ_AINLINE void vm_leave(CFrame **cfp)
{
  cframe_leave(*cfp);
}
#endif

#if LJ_ABI_WIN
/* The size of the C stack is set by the executable and may be small. So check
** what's left, too. The TEB holds the lowest address of the stack of a thread.
*/
#include <intrin.h>
#define vm_cstack_left(cf) \
  ((uintptr_t)(cf) - (uintptr_t)__readgsqword(0x1478))
#define VM_CSTACK_MIN		(128*1024)	/* Raise an error. */
#define VM_CSTACK_MINERR	(48*1024)	/* Ditto, while handling it. */
#else
#define vm_cstack_left(cf)	(UNUSED(cf), (uintptr_t)1)
#define VM_CSTACK_MIN		0
#define VM_CSTACK_MINERR	0
#endif

/* Too many nested calls from C. This would overflow the C stack. */
static LJ_NOINLINE void vm_ccalls_overflow(lua_State *L, CFrame *cf)
{
  if (cf->oldccalls >= LJ_MAX_CCALLS) {
    /* Already handling the error. Give the error handler some headroom. */
    if (cf->ccalls <= LJ_MAX_CCALLS + LJ_MAX_CCALLS/8 &&
	vm_cstack_left(cf) >= VM_CSTACK_MINERR) return;
    L->status = LUA_ERRERR;
  } else if (cf->ccalls < LJ_MAX_CCALLS) {  /* Out of stack before that. */
    G(L)->ccalls = cf->ccalls = LJ_MAX_CCALLS;
  }
  lj_err_stkov(L);
}

/* Count nested calls. The frame of the called function is already set up. */
static LJ_AINLINE void vm_ccalls_check(lua_State *L, CFrame *cf)
{
  if (LJ_UNLIKELY(cf->ccalls >= LJ_MAX_CCALLS ||
		  vm_cstack_left(cf) < VM_CSTACK_MIN))
    vm_ccalls_overflow(L, cf);
}

/* An FFI callback needs more C stack than the other calls. */
#define VM_CCALLS_CALLBACK	3

/* Start running the interpreter in a new C frame. */
static LJ_AINLINE int vm_start(lua_State *L, CFrame *cf, void *arg, int how)
{
  TValue *base = (TValue *)arg;
  ptrdiff_t link = FRAME_CP;
  global_State *g;
#if LJ_HASFFI
  if (how == VMENTER_CALLBACK) {
    L = lj_ccallback_enter((CTState *)arg, cf);
    setvmstate(G(L), INTERP);
    vm_ccalls_check(L, cf);
    return lj_vm_run_call(L);
  }
#endif
  g = G(L);
  setgcref(g->cur_L, obj2gco(L));
  if (how == VMENTER_RESUME && L->status != LUA_OK) {
    /* Resume after yield (like a return). */
    L->status = LUA_OK;
    setvmstate(g, INTERP);
    vm_ccalls_check(L, cf);
    return lj_vm_run_ret(L, base);
  } else if (how == VMENTER_CPCALL) {
    VMCPCallArgs *a = (VMCPCallArgs *)arg;
    /* Handler may change cframe_nres(L->cframe) or cframe_errfunc(). */
    base = a->cp(L, a->func, a->ud);
    if (!base) {  /* No base? Just remove C frame. */
      L->cframe = cf->prev;
      return LUA_OK;
    }
    setgcref(g->cur_L, obj2gco(L));
  } else if (how == VMENTER_CALL) {
    link = FRAME_C;
  }
  setvmstate(g, INTERP);
  link += (char *)base - (char *)L->base;
  if (LJ_UNLIKELY(!tvisfunc(base-2))) {
    setcframe_pc(cf, (const BCIns *)link);
    lj_meta_call(L, base-2, L->top);
    L->top++;
  }
  setframe_ftsz(base-1, link);
  L->base = base;
  vm_ccalls_check(L, cf);
  return lj_vm_run_call(L);
}

/* Handle an error caught in this C frame. */
static LJ_NOINLINE int vm_caught(CFrame *cf)
{
  lua_State *L = cf->L;
  global_State *g = G(L);
  cf->foreign = 0;
  g->ccalls = cf->ccalls;
  if (cf->status == LJ_VMUNWIND_FF) {  /* Error caught by a pcall frame. */
    cf->status = LUA_ERRRUN;
    setvmstate(g, INTERP);
    return lj_vm_run_err(L);
  }
  setvmstate(g, C);
  return cf->status;
}

/* Set up a C frame. */
static LJ_AINLINE lua_State *vm_enter(lua_State *L, CFrame *cf, void *arg,
				      int how, int32_t nres1, int32_t errf)
{
  global_State *g;
  cf->self = cf;
  cf->foreign = 0;
  cf->nres = nres1;
  cf->errf = errf;
#if LJ_HASFFI
  if (how == VMENTER_CALLBACK) {
    L = ((CTState *)arg)->L;
    cf->pc = NULL;
  } else
#endif
  if (how == VMENTER_RESUME) {
    cf->pc = NULL;
    cf->prev = NULL;
    L->cframe = (void *)((intptr_t)cf | CFRAME_RESUME);
  } else {
    cf->pc = (const BCIns *)L;  /* Any value outside of bytecode is ok. */
    cf->prev = L->cframe;
    L->cframe = cf;
  }
  cf->L = L;
  cf->multres = L->multres;
  g = G(L);
  cf->oldccalls = g->ccalls;
  cf->ccalls = cf->oldccalls +
	       (how == VMENTER_CALLBACK ? VM_CCALLS_CALLBACK : 1);
  g->ccalls = cf->ccalls;
  return L;
}

#if LJ_ABI_WIN

/* Run the interpreter in the C frame. The compiler doesn't inline this. */
static int vm_run(lua_State *L, CFrame *cf, void *arg, int how, int caught)
{
  /* Only errors which cannot be thrown as an exception jump back here. */
  if (cframe_setjmp(cf->jb) == 0 && !caught)
    return vm_start(L, cf, arg, how);
  else
    return vm_caught(cf);
}

/* Create a C frame, run the interpreter and return the status. */
static int lj_vm_enter(lua_State *L, void *arg, int how, int32_t nres1,
		       int32_t errf, size_t size)
{
  CFrame cframe, *cf = &cframe;
  int caught = 0;
  UNUSED(size);
  L = vm_enter(L, cf, arg, how, nres1, errf);
  cf->status = LUA_ERRRUN;
  for (;;) {
    int status = 0, done = 0;
    cf->exrec = NULL;
    __try {
      __try {
	status = vm_run(L, cf, arg, how, caught);
	done = 1;
      } __finally {
	if (AbnormalTermination()) lj_err_unwind_win(cf);
      }
    } __except (lj_err_filter_win(GetExceptionInformation(), cf)) {
    }
    if (done) {
      cframe_leave(cf);
      return status;
    }
    caught = 1;
  }
}

#else

/* Sanitizers must not move the C frame. */
#if defined(__SANITIZE_ADDRESS__)
#define VMENTER_ATTR	__attribute__((no_sanitize_address))
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define VMENTER_ATTR	__attribute__((no_sanitize_address))
#endif
#endif
#ifndef VMENTER_ATTR
#define VMENTER_ATTR
#endif

/* Create a C frame, run the interpreter and return the status.
**
** The C frame must be the last object on the stack, below all spill slots.
** See lj_err_unwind_dwarf(). Only an allocation with an unknown size is
** guaranteed to end up there. So SIZE is an argument and this function is
** not static, since the compiler would propagate the constant.
*/
LJ_FUNCA int lj_vm_enter(lua_State *L, void *arg, int how, int32_t nres1,
			 int32_t errf, size_t size);

VMENTER_ATTR LJ_NOINLINE int lj_vm_enter(lua_State *L, void *arg, int how,
					 int32_t nres1, int32_t errf,
					 size_t size)
{
  CFrame *cf __attribute__((cleanup(vm_leave))) =
    (CFrame *)__builtin_alloca(size);
  L = vm_enter(L, cf, arg, how, nres1, errf);
  /* An error handled by a pcall() in this C frame jumps back here. This may
  ** happen more than once. Only CF is used afterwards.
  */
  if (LJ_LIKELY(cframe_setjmp(cf->jb) == 0))
    return vm_start(L, cf, arg, how);
  else
    return vm_caught(cf);
}

#endif

/* Call a function. */
void lj_vm_call(lua_State *L, TValue *base, int nres1)
{
  lj_vm_enter(L, base, VMENTER_CALL, nres1, -1, sizeof(CFrame));
}

/* Call a function in protected mode. */
int lj_vm_pcall(lua_State *L, TValue *base, int nres1, ptrdiff_t ef)
{
  return lj_vm_enter(L, base, VMENTER_PCALL, nres1, (int32_t)ef,
		     sizeof(CFrame));
}

/* Call a C function in protected mode. */
int lj_vm_cpcall(lua_State *L, lua_CFunction func, void *ud, lua_CPFunction cp)
{
  VMCPCallArgs a;
  a.cp = cp; a.func = func; a.ud = ud;
  /* Negative number of results: C frame without Lua frame. No error function. */
  return lj_vm_enter(L, &a, VMENTER_CPCALL, (int32_t)-savestack(L, L->top), 0,
		     sizeof(CFrame));
}

/* Start or resume a coroutine. */
int lj_vm_resume(lua_State *L, TValue *base, int nres1, ptrdiff_t ef)
{
  return lj_vm_enter(L, base, VMENTER_RESUME, nres1, (int32_t)ef,
		     sizeof(CFrame));
}

#if LJ_HASFFI
/* Run an FFI callback. The arguments and results are in cts->cb. */
void lj_vm_ffi_callback(CTState *cts)
{
  lj_ccallback_thread(cts);
  lj_vm_enter(NULL, cts, VMENTER_CALLBACK, 0, -1, sizeof(CFrame));
}
#endif

/* Unwind C stack, return from the C frame. */
LJ_NOINLINE void LJ_FASTCALL lj_vm_unwind_c(void *cframe, int errcode)
{
  CFrame *cf = (CFrame *)cframe;
  cf->status = errcode;
  cframe_longjmp(cf->jb);
}

/* Unwind C stack, return from a pcall frame. */
LJ_NOINLINE void LJ_FASTCALL lj_vm_unwind_ff(void *cframe)
{
  CFrame *cf = (CFrame *)cframe;
  cf->status = LJ_VMUNWIND_FF;
  cframe_longjmp(cf->jb);
}

