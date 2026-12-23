// Fast function IDs.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

// Fast function ID.
typedef enum {
	FF_LUA_ = FF_LUA, // Lua function (must be 0).
	FF_C_ = FF_C,     // Regular C function (must be 1).
#define FFDEF(name) FF_##name,
#include "gen/ffdef.h"
	FF__MAX
} FastFunc;
