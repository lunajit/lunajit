// Pseudo-random number generation.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/def.h"

LJ_FUNC int lj_prng_seed_secure(PRNGState *rs);
LJ_FUNC uint64_t lj_prng_u64(PRNGState *rs);
LJ_FUNC uint64_t lj_prng_u64d(PRNGState *rs);

// This is just the precomputed result of lib/math.c:random_seed(rs, 0.0).
static LJ_AINLINE void lj_prng_seed_fixed(PRNGState *rs) {
	rs->u[0] = U64x(a0d27757, 0a345b8c);
	rs->u[1] = U64x(764a296c, 5d4aa64f);
	rs->u[2] = U64x(51220704, 070adeaa);
	rs->u[3] = U64x(2a2717b5, a7b7b927);
}
