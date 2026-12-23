// Object de/serialization.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/buf.h"
#include "core/obj.h"

#if LJ_HASBUFFER

#define LJ_SERIALIZE_DEPTH 100 // Default depth.

LJ_FUNC void lj_serialize_dict_prep_str(lua_State *L, GCtab *dict);
LJ_FUNC void lj_serialize_dict_prep_mt(lua_State *L, GCtab *dict);
LJ_FUNC SBufExt *lj_serialize_put(SBufExt *sbx, cTValue *o);
LJ_FUNC char *lj_serialize_get(SBufExt *sbx, TValue *o);
LJ_FUNC GCstr *lj_serialize_encode(lua_State *L, cTValue *o);
LJ_FUNC void lj_serialize_decode(lua_State *L, TValue *o, GCstr *str);

#endif
