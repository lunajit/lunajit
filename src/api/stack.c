// Lua/C API: stack slots and new values.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// Major portions taken verbatim or adapted from the Lua interpreter.
// Copyright (C) 1994-2008 Lua.org, PUC-Rio. See COPYRIGHT.

#include "api/api.h"
#include "core/func.h"
#include "core/gc.h"
#include "core/state.h"
#include "core/str.h"
#include "core/tab.h"
#include "core/udata.h"
#include "text/strfmt.h"
#include "vm/err.h"
#include "vm/meta.h"
#include "vm/vm.h"

TValue *lj_api_slot(lua_State *L, int idx) {
	if (idx > 0) {
		TValue *o = L->base + (idx - 1);
		return o < L->top ? o : niltv(L);
	} else if (idx > LUA_REGISTRYINDEX) {
		lj_checkapi(idx != 0 && -idx <= L->top - L->base, "bad stack slot %d", idx);
		return L->top + idx;
	} else if (idx == LUA_GLOBALSINDEX) {
		TValue *o = &G(L)->tmptv;
		settabV(L, o, tabref(L->env));
		return o;
	} else if (idx == LUA_REGISTRYINDEX) {
		return registry(L);
	} else {
		GCfunc *fn = curr_func(L);
		lj_checkapi(fn->c.gct == ~LJ_TFUNC && !isluafunc(fn), "calling frame is not a C function");
		if (idx == LUA_ENVIRONINDEX) {
			TValue *o = &G(L)->tmptv;
			settabV(L, o, tabref(fn->c.env));
			return o;
		} else {
			idx = LUA_GLOBALSINDEX - idx;
			return idx <= fn->c.nupvalues ? &fn->c.upvalue[idx - 1] : niltv(L);
		}
	}
}

GCtab *lj_api_env(lua_State *L) {
	GCfunc *fn = curr_func(L);
	return fn->c.gct == ~LJ_TFUNC ? tabref(fn->c.env) : tabref(L->env);
}

// -- Size of the stack and state of the thread ----------------------------------------------

LUA_API int lua_status(lua_State *L) { return L->status; }

LUA_API int lua_checkstack(lua_State *L, int size) {
	if (size > LUAI_MAXCSTACK || (L->top - L->base + size) > LUAI_MAXCSTACK) {
		return 0; // Stack overflow.
	} else if (size > 0) {
		int avail = (int)(mref(L->maxstack, TValue) - L->top);
		if (size > avail && lj_state_cpgrowstack(L, (MSize)(size - avail)) != LUA_OK) {
			L->top--;
			return 0; // Out of memory.
		}
	}
	return 1;
}

LUALIB_API void luaL_checkstack(lua_State *L, int size, const char *msg) {
	if (!lua_checkstack(L, size))
		lj_err_callerv(L, LJ_ERR_STKOVM, msg);
}

LUA_API void lua_xmove(lua_State *L, lua_State *to, int n) {
	if (L == to)
		return;
	lj_checkapi_slot(n);
	lj_checkapi(G(L) == G(to), "move across global states");
	lj_state_checkstack(to, (MSize)n);
	TValue *f = L->top;
	TValue *t = to->top = to->top + n;
	while (--n >= 0)
		copyTV(to, --t, --f);
	L->top = f;
}

LUA_API const lua_Number *lua_version(lua_State *L) {
	static const lua_Number version = LUA_VERSION_NUM;
	UNUSED(L);
	return &version;
}

// -- Stack manipulation -------------------------------------------------------

LUA_API int lua_gettop(lua_State *L) { return (int)(L->top - L->base); }

LUA_API void lua_settop(lua_State *L, int idx) {
	if (idx >= 0) {
		lj_checkapi(idx <= tvref(L->maxstack) - L->base, "bad stack slot %d", idx);
		if (L->base + idx > L->top) {
			if (L->base + idx >= tvref(L->maxstack))
				lj_state_growstack(L, (MSize)idx - (MSize)(L->top - L->base));
			do {
				setnilV(L->top++);
			} while (L->top < L->base + idx);
		} else {
			L->top = L->base + idx;
		}
	} else {
		lj_checkapi(-(idx + 1) <= (L->top - L->base), "bad stack slot %d", idx);
		L->top += idx + 1; // Shrinks top (idx < 0).
	}
}

LUA_API void lua_remove(lua_State *L, int idx) {
	TValue *p = api_slot_stack(L, idx);
	while (++p < L->top)
		copyTV(L, p - 1, p);
	L->top--;
}

LUA_API void lua_insert(lua_State *L, int idx) {
	TValue *q, *p = api_slot_stack(L, idx);
	for (q = L->top; q > p; q--)
		copyTV(L, q, q - 1);
	copyTV(L, p, L->top);
}

static void copy_slot(lua_State *L, TValue *f, int idx) {
	if (idx == LUA_GLOBALSINDEX) {
		lj_checkapi(tvistab(f), "stack slot %d is not a table", idx);
		// NOBARRIER: A thread (i.e. L) is never black.
		setgcref(L->env, obj2gco(tabV(f)));
	} else if (idx == LUA_ENVIRONINDEX) {
		GCfunc *fn = curr_func(L);
		if (fn->c.gct != ~LJ_TFUNC)
			lj_err_msg(L, LJ_ERR_NOENV);
		lj_checkapi(tvistab(f), "stack slot %d is not a table", idx);
		setgcref(fn->c.env, obj2gco(tabV(f)));
		lj_gc_barrier(L, fn, f);
	} else {
		TValue *o = api_slot_check(L, idx);
		copyTV(L, o, f);
		if (idx < LUA_GLOBALSINDEX) // Need a barrier for upvalues.
			lj_gc_barrier(L, curr_func(L), f);
	}
}

LUA_API void lua_replace(lua_State *L, int idx) {
	lj_checkapi_slot(1);
	copy_slot(L, L->top - 1, idx);
	L->top--;
}

LUA_API void lua_copy(lua_State *L, int fromidx, int toidx) {
	copy_slot(L, lj_api_slot(L, fromidx), toidx);
}

LUA_API void lua_pushvalue(lua_State *L, int idx) {
	copyTV(L, L->top, lj_api_slot(L, idx));
	incr_top(L);
}

// -- New values ------------------------------------------

LUA_API void lua_pushnil(lua_State *L) {
	setnilV(L->top);
	incr_top(L);
}

LUA_API void lua_pushnumber(lua_State *L, lua_Number n) {
	setnumV(L->top, n);
	if (LJ_UNLIKELY(tvisnan(L->top)))
		setnanV(L->top); // Canonicalize injected NaNs.
	incr_top(L);
}

LUA_API void lua_pushinteger(lua_State *L, lua_Integer n) {
	setnumV(L->top, (lua_Number)n);
	incr_top(L);
}

LUA_API void lua_pushlstring(lua_State *L, const char *str, size_t len) {
	lj_gc_check(L);
	GCstr *s = lj_str_new(L, str, len);
	setstrV(L, L->top, s);
	incr_top(L);
}

LUA_API void lua_pushstring(lua_State *L, const char *str) {
	if (str == NULL) {
		setnilV(L->top);
	} else {
		lj_gc_check(L);
		GCstr *s = lj_str_newz(L, str);
		setstrV(L, L->top, s);
	}
	incr_top(L);
}

LUA_API const char *lua_pushvfstring(lua_State *L, const char *fmt, va_list argp) {
	lj_gc_check(L);
	return lj_strfmt_pushvf(L, fmt, argp);
}

LUA_API const char *lua_pushfstring(lua_State *L, const char *fmt, ...) {
	va_list argp;
	lj_gc_check(L);
	va_start(argp, fmt);
	const char *ret = lj_strfmt_pushvf(L, fmt, argp);
	va_end(argp);
	return ret;
}

LUA_API void lua_pushcclosure(lua_State *L, lua_CFunction f, int n) {
	lj_gc_check(L);
	lj_checkapi_slot(n);
	GCfunc *fn = lj_func_newC(L, (MSize)n, lj_api_env(L));
	fn->c.f = f;
	L->top -= n;
	while (n--)
		copyTV(L, &fn->c.upvalue[n], L->top + n);
	setfuncV(L, L->top, fn);
	lj_assertL(iswhite(obj2gco(fn)), "new GC object is not white");
	incr_top(L);
}

LUA_API void lua_pushboolean(lua_State *L, int b) {
	setboolV(L->top, (b != 0));
	incr_top(L);
}

LUA_API void lua_pushlightuserdata(lua_State *L, void *p) {
#if LJ_64
	p = lj_lightud_intern(L, p);
#endif
	setrawlightudV(L->top, p);
	incr_top(L);
}

LUA_API void lua_createtable(lua_State *L, int narray, int nrec) {
	lj_gc_check(L);
	settabV(L, L->top, lj_tab_new_ah(L, (uint32_t)narray, (uint32_t)nrec));
	incr_top(L);
}

LUALIB_API int luaL_newmetatable(lua_State *L, const char *tname) {
	GCtab *regt = tabV(registry(L));
	TValue *tv = lj_tab_setstr(L, regt, lj_str_newz(L, tname));
	if (tvisnil(tv)) {
		GCtab *mt = lj_tab_new(L, 0, 1);
		settabV(L, tv, mt);
		settabV(L, L->top++, mt);
		lj_gc_anybarriert(L, regt);
		return 1;
	} else {
		copyTV(L, L->top++, tv);
		return 0;
	}
}

LUA_API int lua_pushthread(lua_State *L) {
	setthreadV(L, L->top, L);
	incr_top(L);
	return (mainthread(G(L)) == L);
}

LUA_API lua_State *lua_newthread(lua_State *L) {
	lj_gc_check(L);
	lua_State *L1 = lj_state_new(L);
	setthreadV(L, L->top, L1);
	incr_top(L);
	return L1;
}

LUA_API void *lua_newuserdata(lua_State *L, size_t size) {
	lj_gc_check(L);
	if (size > LJ_MAX_UDATA)
		lj_err_msg(L, LJ_ERR_UDATAOV);
	GCudata *ud = lj_udata_new(L, (MSize)size, lj_api_env(L));
	setudataV(L, L->top, ud);
	incr_top(L);
	return uddata(ud);
}
