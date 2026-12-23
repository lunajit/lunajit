/*
** Entry points for FFI C callbacks.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
**
** Every callback slot needs its own function pointer. This is a fixed pool of
** small functions, which pass their slot number and the argument registers to
** a common function.
*/

#include "lj_obj.h"

#if LJ_HASFFI

#include "lj_ctype.h"
#include "lj_ccall.h"
#include "lj_ccallback.h"

#if CALLBACK_MAX_SLOT

#if LJ_TARGET_X64 && LJ_ABI_WIN

/* The register for an argument depends on its type, but the entry points need
** to get all of them. This is what the __vectorcall convention does for four
** integers, followed by a struct with four FP numbers. It's the same as the
** standard convention in all other aspects. The stack arguments are behind the
** return address and the 32 byte register area of the caller.
*/
typedef struct CCallbackFPR {
  double d0, d1, d2, d3;
} CCallbackFPR;

void *_AddressOfReturnAddress(void);
#ifdef _MSC_VER
#pragma intrinsic(_AddressOfReturnAddress)
#define CALLBACK_CONV		__vectorcall
#else
#define CALLBACK_CONV		__attribute__((vectorcall))
#endif

/* Common part of all entry points. The argument registers come first, so an
** entry point doesn't touch them and only has to store the other arguments.
*/
#define CALLBACK_COMMON(rtype, name) \
static LJ_NOINLINE rtype CALLBACK_CONV callback_common_##name( \
  intptr_t g0, intptr_t g1, intptr_t g2, intptr_t g3, CCallbackFPR f, \
  intptr_t slot, intptr_t *stack) \
{ \
  intptr_t gpr[4]; \
  double fpr[4]; \
  CCallbackRet ret; \
  gpr[0] = g0; gpr[1] = g1; gpr[2] = g2; gpr[3] = g3; \
  fpr[0] = f.d0; fpr[1] = f.d1; fpr[2] = f.d2; fpr[3] = f.d3; \
  lj_ccallback_run((MSize)slot, &ret, gpr, fpr, stack); \
  return ret.name; \
}

CALLBACK_COMMON(intptr_t, gpr)
CALLBACK_COMMON(double, fpr)

#define CALLBACK_ENTRY_RET(h, l, rtype, name) \
static rtype CALLBACK_CONV callback_entry_##name##_##h##_##l( \
  intptr_t g0, intptr_t g1, intptr_t g2, intptr_t g3, CCallbackFPR f) \
{ \
  return callback_common_##name(g0, g1, g2, g3, f, 8*h+l, \
				(intptr_t *)_AddressOfReturnAddress() + 1+4); \
}

#elif LJ_TARGET_X64

/* Start of the stack arguments. They are passed by value, so this is a view
** of the stack of the caller. The real size depends on the callback type.
*/
typedef struct CCallbackStack {
  intptr_t w[LUA_MINSTACK];
} CCallbackStack;

/* Argument registers. */
#define CALLBACK_REGS(_) \
  _(intptr_t, g0), _(intptr_t, g1), _(intptr_t, g2), _(intptr_t, g3), \
  _(intptr_t, g4), _(intptr_t, g5), _(double, f0), _(double, f1), \
  _(double, f2), _(double, f3), _(double, f4), _(double, f5), \
  _(double, f6), _(double, f7)
#define CALLBACK_REGDEF(t, r)	t r
#define CALLBACK_REGUSE(t, r)	r

/* Common part of all entry points. The argument registers come first, so an
** entry point doesn't touch them and only has to push the other arguments.
*/
static LJ_NOINLINE CCallbackRet callback_common(CALLBACK_REGS(CALLBACK_REGDEF),
						intptr_t slot, intptr_t *stack)
{
  intptr_t gpr[6] = { g0, g1, g2, g3, g4, g5 };
  double fpr[8] = { f0, f1, f2, f3, f4, f5, f6, f7 };
  CCallbackRet ret;
  lj_ccallback_run((MSize)slot, &ret, gpr, fpr, stack);
  return ret;
}

/* The slot number is 8*h+l. */
#define CALLBACK_ENTRY(h, l) \
static CCallbackRet callback_entry_##h##_##l( \
  CALLBACK_REGS(CALLBACK_REGDEF), CCallbackStack stack) \
{ \
  return callback_common(CALLBACK_REGS(CALLBACK_REGUSE), 8*h+l, stack.w); \
}

#elif LJ_TARGET_ARM64

#include <stdarg.h>

/* The named arguments use up all registers. So the variable arguments start
** with the first stack argument, no matter what the caller passes.
*/
#if defined(__APPLE__)
#define CALLBACK_STACK(ap)	((intptr_t *)(ap))
#else
#define CALLBACK_STACK(ap)	((intptr_t *)(ap).__stack)
#endif

#define CALLBACK_REGS(_) \
  _(intptr_t, g0), _(intptr_t, g1), _(intptr_t, g2), _(intptr_t, g3), \
  _(intptr_t, g4), _(intptr_t, g5), _(intptr_t, g6), _(intptr_t, g7), \
  _(double, f0), _(double, f1), _(double, f2), _(double, f3), \
  _(double, f4), _(double, f5), _(double, f6), _(double, f7)
#define CALLBACK_REGDEF(t, r)	t r
#define CALLBACK_REGUSE(t, r)	r

/* Common part of all entry points. The argument registers come first, so an
** entry point doesn't touch them and only has to store the other arguments.
*/
#define CALLBACK_COMMON(rtype, name) \
static LJ_NOINLINE rtype callback_common_##name( \
  CALLBACK_REGS(CALLBACK_REGDEF), intptr_t slot, intptr_t *stack) \
{ \
  intptr_t gpr[8] = { g0, g1, g2, g3, g4, g5, g6, g7 }; \
  double fpr[8] = { f0, f1, f2, f3, f4, f5, f6, f7 }; \
  CCallbackRet ret; \
  lj_ccallback_run((MSize)slot, &ret, gpr, fpr, stack); \
  return ret.name; \
}

CALLBACK_COMMON(intptr_t, gpr)
CALLBACK_COMMON(double, fpr)

#define CALLBACK_ENTRY_RET(h, l, rtype, name) \
static rtype callback_entry_##name##_##h##_##l( \
  CALLBACK_REGS(CALLBACK_REGDEF), ...) \
{ \
  rtype r; \
  va_list ap; \
  va_start(ap, f7); \
  r = callback_common_##name(CALLBACK_REGS(CALLBACK_REGUSE), 8*h+l, \
			     CALLBACK_STACK(ap)); \
  va_end(ap); \
  return r; \
}

#endif

#if CALLBACK_NUM_ENTRY > 1
#define CALLBACK_ENTRY(h, l) \
  CALLBACK_ENTRY_RET(h, l, intptr_t, gpr) \
  CALLBACK_ENTRY_RET(h, l, double, fpr)
#endif

#define CALLBACK_SLOTDEF8(_, h) \
  _(h, 0) _(h, 1) _(h, 2) _(h, 3) _(h, 4) _(h, 5) _(h, 6) _(h, 7)
#define CALLBACK_SLOTDEF32(_) \
  CALLBACK_SLOTDEF8(_, 0) CALLBACK_SLOTDEF8(_, 1) \
  CALLBACK_SLOTDEF8(_, 2) CALLBACK_SLOTDEF8(_, 3)
#define CALLBACK_SLOTDEF64(_) \
  CALLBACK_SLOTDEF32(_) \
  CALLBACK_SLOTDEF8(_, 4) CALLBACK_SLOTDEF8(_, 5) \
  CALLBACK_SLOTDEF8(_, 6) CALLBACK_SLOTDEF8(_, 7)
#define CALLBACK_SLOTDEF128(_) \
  CALLBACK_SLOTDEF64(_) \
  CALLBACK_SLOTDEF8(_, 8) CALLBACK_SLOTDEF8(_, 9) \
  CALLBACK_SLOTDEF8(_, 10) CALLBACK_SLOTDEF8(_, 11) \
  CALLBACK_SLOTDEF8(_, 12) CALLBACK_SLOTDEF8(_, 13) \
  CALLBACK_SLOTDEF8(_, 14) CALLBACK_SLOTDEF8(_, 15)
#define CALLBACK_SLOTDEF256(_) \
  CALLBACK_SLOTDEF128(_) \
  CALLBACK_SLOTDEF8(_, 16) CALLBACK_SLOTDEF8(_, 17) \
  CALLBACK_SLOTDEF8(_, 18) CALLBACK_SLOTDEF8(_, 19) \
  CALLBACK_SLOTDEF8(_, 20) CALLBACK_SLOTDEF8(_, 21) \
  CALLBACK_SLOTDEF8(_, 22) CALLBACK_SLOTDEF8(_, 23) \
  CALLBACK_SLOTDEF8(_, 24) CALLBACK_SLOTDEF8(_, 25) \
  CALLBACK_SLOTDEF8(_, 26) CALLBACK_SLOTDEF8(_, 27) \
  CALLBACK_SLOTDEF8(_, 28) CALLBACK_SLOTDEF8(_, 29) \
  CALLBACK_SLOTDEF8(_, 30) CALLBACK_SLOTDEF8(_, 31)

#if CALLBACK_MAX_SLOT == 32
#define CALLBACK_SLOTDEF	CALLBACK_SLOTDEF32
#elif CALLBACK_MAX_SLOT == 64
#define CALLBACK_SLOTDEF	CALLBACK_SLOTDEF64
#elif CALLBACK_MAX_SLOT == 128
#define CALLBACK_SLOTDEF	CALLBACK_SLOTDEF128
#elif CALLBACK_MAX_SLOT == 256
#define CALLBACK_SLOTDEF	CALLBACK_SLOTDEF256
#else
#error "LUAJIT_CALLBACK_SLOTS must be 32, 64, 128 or 256"
#endif

CALLBACK_SLOTDEF(CALLBACK_ENTRY)

LJ_DATADEF const ASMFunction
  lj_ccallback_entry[CALLBACK_NUM_ENTRY*CALLBACK_MAX_SLOT] = {
#if CALLBACK_NUM_ENTRY > 1
#define CALLBACK_ENTRYGPR(h, l)	(ASMFunction)callback_entry_gpr_##h##_##l,
#define CALLBACK_ENTRYFPR(h, l)	(ASMFunction)callback_entry_fpr_##h##_##l,
CALLBACK_SLOTDEF(CALLBACK_ENTRYGPR)
CALLBACK_SLOTDEF(CALLBACK_ENTRYFPR)
#undef CALLBACK_ENTRYGPR
#undef CALLBACK_ENTRYFPR
#else
#define CALLBACK_ENTRYPTR(h, l)	(ASMFunction)callback_entry_##h##_##l,
CALLBACK_SLOTDEF(CALLBACK_ENTRYPTR)
#undef CALLBACK_ENTRYPTR
#endif
};

#endif

#endif
