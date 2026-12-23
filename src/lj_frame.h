/*
** Stack frames.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#ifndef _LJ_FRAME_H
#define _LJ_FRAME_H

/* Target for error handling. The compiler builtins only save the frame, the
** stack pointer and the resume address. setjmp() saves all callee-saved
** registers and more.
*/
#if (defined(__GNUC__) || defined(__clang__)) && defined(__x86_64__)
typedef void *CFrameJmpBuf[5];
#define cframe_setjmp(buf)	__builtin_setjmp((buf))
#define cframe_longjmp(buf)	__builtin_longjmp((buf), 1)
#elif defined(_WIN32)
/* Without a frame longjmp() doesn't unwind the C stack. */
#include <setjmp.h>
typedef jmp_buf CFrameJmpBuf;
#define cframe_setjmp(buf) \
  (_setjmp((buf)) || (((_JUMP_BUFFER *)(buf))->Frame = 0, 0))
#define cframe_longjmp(buf)	longjmp((buf), 1)
#else
#include <setjmp.h>
typedef jmp_buf CFrameJmpBuf;
#define cframe_setjmp(buf)	_setjmp((buf))
#define cframe_longjmp(buf)	longjmp((buf), 1)
#endif

#include "lj_obj.h"
#include "lj_bc.h"

/* -- Lua stack frame ----------------------------------------------------- */

/* Frame type markers in LSB of PC (4-byte aligned) or delta (8-byte aligned:
**
**    PC  00  Lua frame
** delta 001  C frame
** delta 010  Continuation frame
** delta 011  Lua vararg frame
** delta 101  cpcall() frame
** delta 110  ff pcall() frame
** delta 111  ff pcall() frame with active hook
*/
enum {
  FRAME_LUA, FRAME_C, FRAME_CONT, FRAME_VARG,
  FRAME_LUAP, FRAME_CP, FRAME_PCALL, FRAME_PCALLH
};
#define FRAME_TYPE		3
#define FRAME_P			4
#define FRAME_TYPEP		(FRAME_TYPE|FRAME_P)

/* Macros to access and modify Lua frames. */
/* Two-slot frame info, required for 64 bit PC/GCRef:
**
**                   base-2  base-1      |  base  base+1 ...
**                  [func   PC/delta/ft] | [slots ...]
**                  ^-- frame            | ^-- base   ^-- top
**
** Continuation frames:
**
**   base-4  base-3  base-2  base-1      |  base  base+1 ...
**  [cont      PC ] [func   PC/delta/ft] | [slots ...]
**                  ^-- frame            | ^-- base   ^-- top
*/
#define frame_gc(f)		(gcval((f)-1))
#define frame_ftsz(f)		((ptrdiff_t)(f)->ftsz)
#define frame_pc(f)		((const BCIns *)(uintptr_t)(f)->u64)
#define setframe_gc(f, p, tp)	(setgcVraw((f), (p), (tp)))
#define setframe_ftsz(f, sz)	((f)->ftsz = (sz))
#define setframe_pc(f, pc)	((f)->u64 = u64ptr(pc))

#define frame_type(f)		(frame_ftsz(f) & FRAME_TYPE)
#define frame_typep(f)		(frame_ftsz(f) & FRAME_TYPEP)
#define frame_islua(f)		(frame_type(f) == FRAME_LUA)
#define frame_isc(f)		(frame_type(f) == FRAME_C)
#define frame_iscont(f)		(frame_typep(f) == FRAME_CONT)
#define frame_isvarg(f)		(frame_typep(f) == FRAME_VARG)
#define frame_ispcall(f)	((frame_ftsz(f) & 6) == FRAME_PCALL)

#define frame_func(f)		(&frame_gc(f)->fn)
#define frame_delta(f)		(frame_ftsz(f) >> 3)
#define frame_sized(f)		(frame_ftsz(f) & ~FRAME_TYPEP)

enum { LJ_CONT_TAILCALL, LJ_CONT_FFI_CALLBACK };  /* Special continuations. */

#define frame_contpc(f)		(frame_pc((f)-2))
#define frame_contv(f)		(((f)-3)->u64)
#define frame_contf(f)		((ASMFunction)(uintptr_t)((f)-3)->u64)
#define frame_iscont_fficb(f) \
  (LJ_HASFFI && frame_contv(f) == LJ_CONT_FFI_CALLBACK)

#define frame_prevl(f)		((f) - (1+LJ_FR2+bc_a(frame_pc(f)[-1])))
#define frame_prevd(f)		((TValue *)((char *)(f) - frame_sized(f)))
#define frame_prev(f)		(frame_islua(f)?frame_prevl(f):frame_prevd(f))
/* Note: this macro does not skip over FRAME_VARG. */

/* -- C stack frame ------------------------------------------------------- */

/* Every entry to the interpreter from C creates one of these C frames. They
** form a chain, starting at L->cframe. See lj_vm_enter() in lj_vmcall.c.
*/
typedef struct CFrame {
  struct CFrame *self;	/* Consistency check for the external unwinder. */
  void *prev;		/* Previous L->cframe. */
  lua_State *L;
  const BCIns *pc;	/* Last saved PC of the Lua function on top. */
  int32_t nres;		/* Number of wanted results+1 or -savestack(L->top). */
  int32_t errf;		/* Error function or -1 if inherited. */
  uint32_t multres;	/* Saved L->multres of the interrupted frame. */
  uint32_t ccalls;	/* Nesting level of this frame. */
  uint32_t oldccalls;	/* Nesting level of the interrupted frame. */
  uint32_t foreign;	/* A user callback without a Lua frame is active. */
  int32_t status;	/* Reason for the jump to jb. */
#if LJ_ABI_WIN
  void *exrec;		/* Exception record, if it's caught by this frame. */
#endif
  CFrameJmpBuf jb;	/* Target for error handling. */
} CFrame;

/* Macros to access and modify the C stack frame chain. */

#define CFRAME_RESUME		1
#define CFRAME_UNWIND_FF	2  /* Only used in unwinder. */
#define CFRAME_RAWMASK		(~(intptr_t)(CFRAME_RESUME|CFRAME_UNWIND_FF))

#define cframe_errfunc(cf)	(((CFrame *)(cf))->errf)
#define cframe_nres(cf)		(((CFrame *)(cf))->nres)
#define cframe_prev(cf)		(((CFrame *)(cf))->prev)
#define cframe_L(cf)		(((CFrame *)(cf))->L)
#define cframe_pc(cf)		(((CFrame *)(cf))->pc)
#define setcframe_L(cf, L1)	(((CFrame *)(cf))->L = (L1))
#define setcframe_pc(cf, p)	(((CFrame *)(cf))->pc = (p))

/* Restore the state of the interrupted frame. Must be called for every C
** frame which is left. The error handling does this for skipped frames.
*/
static LJ_AINLINE void cframe_leave(CFrame *cf)
{
  lua_State *L = cf->L;
  L->multres = cf->multres;
  G(L)->ccalls = cf->oldccalls;
}

#define cframe_canyield(cf)	((intptr_t)(cf) & CFRAME_RESUME)
#define cframe_unwind_ff(cf)	((intptr_t)(cf) & CFRAME_UNWIND_FF)
#define cframe_raw(cf)		((void *)((intptr_t)(cf) & CFRAME_RAWMASK))
#define cframe_Lpc(L)		cframe_pc(cframe_raw(L->cframe))

#endif
