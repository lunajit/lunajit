// Low-overhead profiling.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

#if LJ_HASPROFILE

LJ_FUNC void lj_profile_interpreter(lua_State *L);
LJ_FUNC void lj_profile_private(global_State *g);
#if !LJ_PROFILE_SIGPROF
LJ_FUNC void lj_profile_hook_enter(global_State *g);
LJ_FUNC void lj_profile_hook_leave(global_State *g);
LJ_FUNC int lj_profile_lock(void);
LJ_FUNC void lj_profile_unlock(void);
#endif

#endif
