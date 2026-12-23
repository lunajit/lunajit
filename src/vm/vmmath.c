// Math helper functions.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include <math.h>

#include "core/obj.h"
#include "vm/vm.h"

// -- Number conversions -------------------------------------------------------

// Convert a double to uint64_t. Accepts the unsigned + signed range.
uint64_t lj_num2u64(double x) {
	int64_t i = lj_num2i64(x);
#if LJ_TARGET_ARM64
	return i == INT64_MAX ? (uint64_t)x : (uint64_t)i;
#else
	if (i == INT64_MIN)
		i = lj_num2i64(x - 18446744073709551616.0);
	return (uint64_t)i;
#endif
}

// -- Helper functions ---------------------------------------------------------

// Arithmetic operations, relative to MM_add.
enum { VMARITH_ADD, VMARITH_SUB, VMARITH_MUL, VMARITH_DIV, VMARITH_MOD, VMARITH_POW, VMARITH_UNM };

// Required to prevent the C compiler from applying FMA optimizations.
//
// Yes, there's -ffp-contract and the FP_CONTRACT pragma ... in theory.
// But the current state of C compilers is a mess in this regard.
// Also, this function is not performance sensitive at all.
LJ_NOINLINE static double vm_floormul(double x, double y) { return lj_vm_floor(x / y) * y; }

double lj_vm_foldarith(double x, double y, int op) {
	switch (op) {
	case VMARITH_ADD: return x + y; break;
	case VMARITH_SUB: return x - y; break;
	case VMARITH_MUL: return x * y; break;
	case VMARITH_DIV: return x / y; break;
	case VMARITH_MOD: return x - vm_floormul(x, y); break;
	case VMARITH_POW: return pow(x, y); break;
	case VMARITH_UNM: return -x; break;
	default: return x;
	}
}
