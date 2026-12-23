// Lua compiler (source code -> bytecode).
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "compile/load.h"

LJ_FUNC GCproto *lj_compile(LoadState *ls);
LJ_FUNC void lj_compile_open(lua_State *L);
