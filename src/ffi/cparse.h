// C declaration parser.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"
#include "ffi/ctype.h"

#if LJ_HASFFI

LJ_FUNC CTypeID lj_cparse(lua_State *L, GCstr *src, TValue *param, int multi);
LJ_FUNC void lj_cparse_open(lua_State *L);

#endif
