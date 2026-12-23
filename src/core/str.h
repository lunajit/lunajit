// String handling.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include <stdarg.h>

#include "core/obj.h"

// String helpers.
LJ_FUNC int32_t lj_str_cmp(GCstr *a, GCstr *b);
LJ_FUNC const char *lj_str_find(const char *s, const char *f, MSize slen, MSize flen);
LJ_FUNC int lj_str_haspattern(GCstr *s);

// String interning.
LJ_FUNC void lj_str_resize(lua_State *L, MSize newmask);
LJ_FUNCA GCstr *lj_str_new(lua_State *L, const char *str, size_t len);
LJ_FUNC void lj_str_free(global_State *g, GCstr *s);
LJ_FUNC void lj_str_init(lua_State *L);
#define lj_str_freetab(g) (lj_mem_freevec(g, g->str.tab, g->str.mask + 1, GCRef))

static LJ_AINLINE GCstr *lj_str_newz(lua_State *L, const char *s) {
	return lj_str_new(L, s, strlen(s));
}

#define lj_str_newlit(L, s) (lj_str_new(L, "" s, sizeof(s) - 1))

// Zero-terminated and padded with zeros to a multiple of 4.
static LJ_AINLINE size_t lj_str_size(MSize len) { return sizeof(GCstr) + ((len + 4) & ~(MSize)3); }
