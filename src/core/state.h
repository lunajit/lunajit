// State and stack handling.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

// Offsets stay valid if the stack is reallocated.
static LJ_AINLINE ptrdiff_t savestack(const lua_State *L, cTValue *p) {
	return (const char *)p - mref(L->stack, char);
}

static LJ_AINLINE TValue *restorestack(const lua_State *L, ptrdiff_t ofs) {
	return (TValue *)(mref(L->stack, char) + ofs);
}

LJ_FUNC void lj_state_relimitstack(lua_State *L);
LJ_FUNC void lj_state_shrinkstack(lua_State *L, MSize used);
LJ_FUNCA void lj_state_growstack(lua_State *L, MSize need);
LJ_FUNC void lj_state_growstack1(lua_State *L);
LJ_FUNC int lj_state_cpgrowstack(lua_State *L, MSize need);

static LJ_AINLINE void lj_state_checkstack(lua_State *L, MSize need) {
	if ((mref(L->maxstack, char) - (char *)L->top) <= (ptrdiff_t)need * (ptrdiff_t)sizeof(TValue))
		lj_state_growstack(L, need);
}

static LJ_AINLINE void incr_top(lua_State *L) {
	if (++L->top >= tvref(L->maxstack))
		lj_state_growstack1(L);
}

LJ_FUNC lua_State *lj_state_new(lua_State *L);
LJ_FUNC void lj_state_free(global_State *g, lua_State *L);

#define LJ_ALLOCF_INTERNAL ((lua_Alloc)(void *)(uintptr_t)(1237 << 4))
