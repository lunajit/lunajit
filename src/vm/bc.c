// Bytecode instruction modes.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include "vm/bc.h"
#include "core/obj.h"

// List of ASM fast functions.
#include "gen/bcdef.h"

// Bytecode instruction modes.
const uint16_t lj_bc_mode[] = {BCDEF(BCMODE)
#define FFMODE(name) BCMODE_FF,
		FFASMDEF(FFMODE)
#undef FFMODE
};
