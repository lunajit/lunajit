// Lua/C API: tables, metatables, environments and upvalues.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// Major portions taken verbatim or adapted from the Lua interpreter.
// Copyright (C) 1994-2008 Lua.org, PUC-Rio. See COPYRIGHT.

#include "api/api.h"
#include "core/gc.h"
#include "core/state.h"
#include "core/str.h"
#include "core/tab.h"
#include "vm/debug.h"
#include "vm/err.h"
#include "vm/meta.h"
#include "vm/vm.h"

// -- Object getters -----------------------------------------------------------

// Call the __index metamethod for lj_meta_tget().
static cTValue *api_callindex(lua_State *L) {
	L->top += 2;
	lj_vm_call(L, L->top - 2, 1 + 1);
	L->top -= 3;
	return L->top + 2;
}

LUA_API void lua_gettable(lua_State *L, int idx) {
	cTValue *t = api_slot_check(L, idx);
	cTValue *v = lj_meta_tget(L, t, L->top - 1);
	if (v == NULL)
		v = api_callindex(L);
	copyTV(L, L->top - 1, v);
}

LUA_API void lua_getfield(lua_State *L, int idx, const char *k) {
	cTValue *v, *t = api_slot_check(L, idx);
	TValue key;
	setstrV(L, &key, lj_str_newz(L, k));
	v = lj_meta_tget(L, t, &key);
	if (v == NULL)
		v = api_callindex(L);
	copyTV(L, L->top, v);
	incr_top(L);
}

LUA_API void lua_rawget(lua_State *L, int idx) {
	cTValue *t = lj_api_slot(L, idx);
	lj_checkapi(tvistab(t), "stack slot %d is not a table", idx);
	copyTV(L, L->top - 1, lj_tab_get(L, tabV(t), L->top - 1));
}

LUA_API void lua_rawgeti(lua_State *L, int idx, int n) {
	cTValue *v, *t = lj_api_slot(L, idx);
	lj_checkapi(tvistab(t), "stack slot %d is not a table", idx);
	v = lj_tab_getint(tabV(t), n);
	if (v) {
		copyTV(L, L->top, v);
	} else {
		setnilV(L->top);
	}
	incr_top(L);
}

LUA_API int lua_getmetatable(lua_State *L, int idx) {
	cTValue *o = lj_api_slot(L, idx);
	GCtab *mt = NULL;
	if (tvistab(o))
		mt = tabref(tabV(o)->metatable);
	else if (tvisudata(o))
		mt = tabref(udataV(o)->metatable);
	else
		mt = tabref(*basemt_obj(G(L), o));
	if (mt == NULL)
		return 0;
	settabV(L, L->top, mt);
	incr_top(L);
	return 1;
}

LUALIB_API int luaL_getmetafield(lua_State *L, int idx, const char *field) {
	if (lua_getmetatable(L, idx)) {
		cTValue *tv = lj_tab_getstr(tabV(L->top - 1), lj_str_newz(L, field));
		if (tv && !tvisnil(tv)) {
			copyTV(L, L->top - 1, tv);
			return 1;
		}
		L->top--;
	}
	return 0;
}

LUA_API void lua_getfenv(lua_State *L, int idx) {
	cTValue *o = api_slot_check(L, idx);
	if (tvisfunc(o)) {
		settabV(L, L->top, tabref(funcV(o)->c.env));
	} else if (tvisudata(o)) {
		settabV(L, L->top, tabref(udataV(o)->env));
	} else if (tvisthread(o)) {
		settabV(L, L->top, tabref(threadV(o)->env));
	} else {
		setnilV(L->top);
	}
	incr_top(L);
}

LUA_API int lua_next(lua_State *L, int idx) {
	cTValue *t = lj_api_slot(L, idx);
	lj_checkapi(tvistab(t), "stack slot %d is not a table", idx);
	int more = lj_tab_next(tabV(t), L->top - 1, L->top - 1);
#if LJ_HASFFI
	if (more < 0 && tviscdata(L->top - 1))
		more = lj_tab_nextcdata(L, tabV(t), L->top - 1, L->top - 1);
#endif
	if (more > 0) {
		incr_top(L);    // Return new key and value slot.
	} else if (!more) { // End of traversal.
		L->top--;       // Remove key slot.
	} else {
		lj_err_msg(L, LJ_ERR_NEXTIDX);
	}
	return more;
}

LUA_API const char *lua_getupvalue(lua_State *L, int idx, int n) {
	TValue *val;
	GCobj *o;
	const char *name = lj_debug_uvnamev(lj_api_slot(L, idx), (uint32_t)(n - 1), &val, &o);
	if (name) {
		copyTV(L, L->top, val);
		incr_top(L);
	}
	return name;
}

LUA_API void *lua_upvalueid(lua_State *L, int idx, int n) {
	GCfunc *fn = funcV(lj_api_slot(L, idx));
	n--;
	lj_checkapi((uint32_t)n < fn->l.nupvalues, "bad upvalue %d", n);
	return isluafunc(fn) ? (void *)gcref(fn->l.uvptr[n]) : (void *)&fn->c.upvalue[n];
}

LUA_API void lua_upvaluejoin(lua_State *L, int idx1, int n1, int idx2, int n2) {
	GCfunc *fn1 = funcV(lj_api_slot(L, idx1));
	GCfunc *fn2 = funcV(lj_api_slot(L, idx2));
	n1--;
	n2--;
	lj_checkapi(isluafunc(fn1), "stack slot %d is not a Lua function", idx1);
	lj_checkapi(isluafunc(fn2), "stack slot %d is not a Lua function", idx2);
	lj_checkapi((uint32_t)n1 < fn1->l.nupvalues, "bad upvalue %d", n1 + 1);
	lj_checkapi((uint32_t)n2 < fn2->l.nupvalues, "bad upvalue %d", n2 + 1);
	setgcrefr(fn1->l.uvptr[n1], fn2->l.uvptr[n2]);
	lj_gc_objbarrier(L, fn1, gcref(fn1->l.uvptr[n1]));
}

LUALIB_API void *luaL_testudata(lua_State *L, int idx, const char *tname) {
	cTValue *o = lj_api_slot(L, idx);
	if (tvisudata(o)) {
		GCudata *ud = udataV(o);
		cTValue *tv = lj_tab_getstr(tabV(registry(L)), lj_str_newz(L, tname));
		if (tv && tvistab(tv) && tabV(tv) == tabref(ud->metatable))
			return uddata(ud);
	}
	return NULL; // value is not a userdata with a metatable
}

LUALIB_API void *luaL_checkudata(lua_State *L, int idx, const char *tname) {
	void *p = luaL_testudata(L, idx, tname);
	if (!p)
		lj_err_argtype(L, idx, tname);
	return p;
}

// -- Object setters -----------------------------------------------------------

// Call the __newindex metamethod for lj_meta_tset().
static void api_callnewindex(lua_State *L) {
	TValue *base = L->top;
	copyTV(L, base + 2, base - 5);
	L->top = base + 3;
	lj_vm_call(L, base, 0 + 1);
	L->top -= 2;
}

LUA_API void lua_settable(lua_State *L, int idx) {
	cTValue *t = api_slot_check(L, idx);
	lj_checkapi_slot(2);
	TValue *o = lj_meta_tset(L, t, L->top - 2);
	if (o) {
		// NOBARRIER: lj_meta_tset ensures the table is not black.
		L->top -= 2;
		copyTV(L, o, L->top + 1);
	} else {
		api_callnewindex(L);
		L->top -= 2;
	}
}

LUA_API void lua_setfield(lua_State *L, int idx, const char *k) {
	TValue key;
	cTValue *t = api_slot_check(L, idx);
	lj_checkapi_slot(1);
	setstrV(L, &key, lj_str_newz(L, k));
	TValue *o = lj_meta_tset(L, t, &key);
	if (o) {
		// NOBARRIER: lj_meta_tset ensures the table is not black.
		copyTV(L, o, --L->top);
	} else {
		api_callnewindex(L);
		L->top--;
	}
}

LUA_API void lua_rawset(lua_State *L, int idx) {
	GCtab *t = tabV(lj_api_slot(L, idx));
	lj_checkapi_slot(2);
	TValue *key = L->top - 2;
	TValue *dst = lj_tab_set(L, t, key);
	copyTV(L, dst, key + 1);
	lj_gc_anybarriert(L, t);
	L->top = key;
}

LUA_API void lua_rawseti(lua_State *L, int idx, int n) {
	GCtab *t = tabV(lj_api_slot(L, idx));
	lj_checkapi_slot(1);
	TValue *dst = lj_tab_setint(L, t, n);
	TValue *src = L->top - 1;
	copyTV(L, dst, src);
	lj_gc_barriert(L, t, dst);
	L->top = src;
}

LUA_API int lua_setmetatable(lua_State *L, int idx) {
	GCtab *mt;
	cTValue *o = api_slot_check(L, idx);
	lj_checkapi_slot(1);
	if (tvisnil(L->top - 1)) {
		mt = NULL;
	} else {
		lj_checkapi(tvistab(L->top - 1), "top stack slot is not a table");
		mt = tabV(L->top - 1);
	}
	global_State *g = G(L);
	if (tvistab(o)) {
		setgcref(tabV(o)->metatable, obj2gco(mt));
		if (mt)
			lj_gc_objbarriert(L, tabV(o), mt);
	} else if (tvisudata(o)) {
		setgcref(udataV(o)->metatable, obj2gco(mt));
		if (mt)
			lj_gc_objbarrier(L, udataV(o), mt);
	} else {
		if (tvisbool(o)) {
			// NOBARRIER: basemt is a GC root.
			setgcref(*basemt_it(g, LJ_TTRUE), obj2gco(mt));
			setgcref(*basemt_it(g, LJ_TFALSE), obj2gco(mt));
		} else {
			// NOBARRIER: basemt is a GC root.
			setgcref(*basemt_obj(g, o), obj2gco(mt));
		}
	}
	L->top--;
	return 1;
}

LUALIB_API void luaL_setmetatable(lua_State *L, const char *tname) {
	lua_getfield(L, LUA_REGISTRYINDEX, tname);
	lua_setmetatable(L, -2);
}

LUA_API int lua_setfenv(lua_State *L, int idx) {
	cTValue *o = api_slot_check(L, idx);
	lj_checkapi_slot(1);
	lj_checkapi(tvistab(L->top - 1), "top stack slot is not a table");
	GCtab *t = tabV(L->top - 1);
	if (tvisfunc(o)) {
		setgcref(funcV(o)->c.env, obj2gco(t));
	} else if (tvisudata(o)) {
		setgcref(udataV(o)->env, obj2gco(t));
	} else if (tvisthread(o)) {
		setgcref(threadV(o)->env, obj2gco(t));
	} else {
		L->top--;
		return 0;
	}
	lj_gc_objbarrier(L, gcV(o), t);
	L->top--;
	return 1;
}

LUA_API const char *lua_setupvalue(lua_State *L, int idx, int n) {
	cTValue *f = lj_api_slot(L, idx);
	TValue *val;
	GCobj *o;
	lj_checkapi_slot(1);
	const char *name = lj_debug_uvnamev(f, (uint32_t)(n - 1), &val, &o);
	if (name) {
		L->top--;
		copyTV(L, val, L->top);
		lj_gc_barrier(L, o, L->top);
	}
	return name;
}
