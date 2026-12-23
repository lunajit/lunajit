// Private threads for the parts of the VM that are written in Lua.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

LJ_FUNC lua_State *lj_private_start(lua_State *L, PrivateID id);
LJ_FUNC int lj_private_resume(lua_State *L, lua_State *L1, TValue *base);
LJ_FUNC void lj_private_finish(lua_State *L1, PrivateID id);
LJ_FUNC void lj_private_unwind(global_State *g, GCobj *o);

// throw(err): raise an error. The user of the private thread handles it.
LJ_FUNC int lj_private_throw(lua_State *L);

// The innermost running private thread.
static LJ_AINLINE GCobj *lj_private_current(const global_State *g) {
	return gcref(g->gcroot[GCROOT_PRIVATE]);
}

// Push private copies of the libraries.
LJ_FUNC void lj_private_lib_base(lua_State *L);
LJ_FUNC void lj_private_lib_string(lua_State *L);
LJ_FUNC void lj_private_lib_bit(lua_State *L);
