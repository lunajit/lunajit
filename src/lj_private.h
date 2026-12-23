/*
** Private threads for the parts of the VM that are written in Lua.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#ifndef _LJ_PRIVATE_H
#define _LJ_PRIVATE_H

#include "lj_obj.h"

LJ_FUNC lua_State *lj_private_start(lua_State *L, PrivateID id);
LJ_FUNC int lj_private_resume(lua_State *L, lua_State *L1, TValue *base);
LJ_FUNC void lj_private_finish(lua_State *L1, PrivateID id);
LJ_FUNC void lj_private_unwind(global_State *g, GCobj *o);

/* throw(err): raise an error. The user of the private thread handles it. */
LJ_FUNC int lj_private_throw(lua_State *L);

/* The innermost running private thread. */
#define lj_private_current(g)	(gcref((g)->gcroot[GCROOT_PRIVATE]))

/* Push private copies of the libraries. */
LJ_FUNC void lj_private_lib_base(lua_State *L);
LJ_FUNC void lj_private_lib_string(lua_State *L);
LJ_FUNC void lj_private_lib_bit(lua_State *L);

#endif
