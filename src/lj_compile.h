/*
** Lua compiler (source code -> bytecode).
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#ifndef _LJ_COMPILE_H
#define _LJ_COMPILE_H

#include "lj_load.h"

LJ_FUNC GCproto *lj_compile(LoadState *ls);
LJ_FUNC void lj_compile_open(lua_State *L);

#endif
