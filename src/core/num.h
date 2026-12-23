// Conversion of numbers to integers.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/value.h"

#if LJ_TARGET_X64
#include <emmintrin.h>
#endif

// The C standard leaves many aspects of FP to integer conversions as undefined
// behavior. Hardware support varies and compilers fold constants in their own
// way. But the interpreter, the compiler and the FFI need the same results. So
// all conversions go through these functions.
//
// Out-of-range values and NaN return an arch-dependent result, but never cause
// undefined behavior.

static LJ_AINLINE int32_t lj_num2int(double x) {
#if LJ_TARGET_X64
	return _mm_cvttsd_si32(_mm_set_sd(x));
#elif LJ_TARGET_ARM64
	return (int32_t)x; // Saturates, NaN is 0. See src/Makefile.
#else
	return (x > -2147483649.0 && x < 2147483648.0) ? (int32_t)x : INT32_MIN;
#endif
}

static LJ_AINLINE int64_t lj_num2i64(double x) {
#if LJ_TARGET_X64
	return _mm_cvttsd_si64(_mm_set_sd(x));
#elif LJ_TARGET_ARM64
	return (int64_t)x; // Saturates, NaN is 0.
#else
	return (x >= -9223372036854775808.0 && x < 9223372036854775808.0) ? (int64_t)x : INT64_MIN;
#endif
}

// Accepts the union of the unsigned and signed range.
LJ_FUNC LJ_CONSTF uint64_t lj_num2u64(double x);

// Wraps around, like all functions of the bit library. Uses the 2^52 + 2^51 trick.
static LJ_AINLINE int32_t lj_num2bit(double x) {
	TValue tv;
	tv.n = x + 6755399441055744.0;
	return (int32_t)tv.u32.lo;
}

// Returns the zero-extended int32_t, if the conversion is exact. -0 is OK, too.
// Otherwise the result is negative and its lower half is 0x80000000. So a check
// for an upper limit may look at the lower half only.
static LJ_AINLINE int64_t lj_num2int_check(double x) {
	int32_t i = lj_num2int(x);
	return (double)i == x ? (int64_t)(uint32_t)i : (int64_t)U64x(80000000, 80000000);
}
