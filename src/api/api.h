// Access to stack slots for the functions of the Lua/C API.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

#define lj_checkapi_slot(idx) \
	lj_checkapi((idx) <= (L->top - L->base), "stack slot %d out of range", (idx))

// Slot for an index. A pseudo-index for an environment gives a temporary copy.
// Returns niltv(L) if there is no such slot.
LJ_FUNC TValue *lj_api_slot(lua_State *L, int idx);

// Environment for new functions and userdata.
LJ_FUNC GCtab *lj_api_env(lua_State *L);

// The slot must exist.
static LJ_AINLINE TValue *api_slot_check(lua_State *L, int idx) {
	TValue *o = lj_api_slot(L, idx);
	lj_checkapi(o != niltv(L), "invalid stack slot %d", idx);
	return o;
}

// The slot must exist and be on the stack.
static LJ_AINLINE TValue *api_slot_stack(lua_State *L, int idx) {
	if (idx > 0) {
		lj_checkapi(L->base + (idx - 1) < L->top, "invalid stack slot %d", idx);
		return L->base + (idx - 1);
	} else {
		lj_checkapi(idx != 0 && -idx <= L->top - L->base, "invalid stack slot %d", idx);
		return L->top + idx;
	}
}
