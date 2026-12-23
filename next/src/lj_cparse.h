/*
** C declaration parser.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#ifndef _LJ_CPARSE_H
#define _LJ_CPARSE_H

#include "lj_obj.h"
#include "lj_ctype.h"

#if LJ_HASFFI

LJ_FUNC CTypeID lj_cparse(lua_State *L, GCstr *src, TValue *param, int multi);
LJ_FUNC void lj_cparse_open(lua_State *L);

#endif

#endif
