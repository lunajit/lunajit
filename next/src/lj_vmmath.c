/*
** Math helper functions.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#define lj_vmmath_c
#define LUA_CORE

#include <math.h>

#include "lj_obj.h"
#include "lj_vm.h"

/* -- Number conversions -------------------------------------------------- */

/* Convert a double to int64_t. Out-of-range values are arch-dependent. */
int64_t lj_vm_num2i64(double x)
{
#if LJ_TARGET_X64
  return _mm_cvttsd_si64(_mm_set_sd(x));
#elif LJ_TARGET_ARM64
  return (int64_t)x;  /* Saturates, NaN is 0. */
#else
  return (x >= -9223372036854775808.0 && x < 9223372036854775808.0) ?
	 (int64_t)x : (int64_t)U64x(80000000,00000000);
#endif
}

/* Convert a double to uint64_t. Accepts the unsigned + signed range. */
uint64_t lj_vm_num2u64(double x)
{
  int64_t i = lj_vm_num2i64(x);
#if LJ_TARGET_ARM64
  return i == (int64_t)U64x(7fffffff,ffffffff) ? (uint64_t)x : (uint64_t)i;
#else
  if (i == (int64_t)U64x(80000000,00000000))
    i = lj_vm_num2i64(x - 18446744073709551616.0);
  return (uint64_t)i;
#endif
}

/* Lua BitOp conversion semantics use the 2^52 + 2^51 trick. */
int32_t lj_vm_tobit(double x)
{
  TValue tv;
  tv.n = x + 6755399441055744.0;
  return (int32_t)tv.u32.lo;
}

/* -- Helper functions ---------------------------------------------------- */

/* Arithmetic operations, relative to MM_add. */
enum { VMARITH_ADD, VMARITH_SUB, VMARITH_MUL, VMARITH_DIV, VMARITH_MOD,
       VMARITH_POW, VMARITH_UNM };

/* Required to prevent the C compiler from applying FMA optimizations.
**
** Yes, there's -ffp-contract and the FP_CONTRACT pragma ... in theory.
** But the current state of C compilers is a mess in this regard.
** Also, this function is not performance sensitive at all.
*/
LJ_NOINLINE static double vm_floormul(double x, double y)
{
  return lj_vm_floor(x / y) * y;
}

double lj_vm_foldarith(double x, double y, int op)
{
  switch (op) {
  case VMARITH_ADD: return x+y; break;
  case VMARITH_SUB: return x-y; break;
  case VMARITH_MUL: return x*y; break;
  case VMARITH_DIV: return x/y; break;
  case VMARITH_MOD: return x-vm_floormul(x, y); break;
  case VMARITH_POW: return pow(x, y); break;
  case VMARITH_UNM: return -x; break;
  default: return x;
  }
}

