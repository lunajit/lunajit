/*
** Bytecode instruction modes.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#define lj_bc_c
#define LUA_CORE

#include "lj_obj.h"
#include "lj_bc.h"

/* List of ASM fast functions. */
#include "lj_bcdef.h"

/* Bytecode instruction modes. */
LJ_DATADEF const uint16_t lj_bc_mode[] = {
BCDEF(BCMODE)
#define FFMODE(name)	BCMODE_FF,
FFASMDEF(FFMODE)
#undef FFMODE
};

