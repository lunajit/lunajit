// Lua/C API: types and values of stack slots.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// Major portions taken verbatim or adapted from the Lua interpreter.
// Copyright (C) 1994-2008 Lua.org, PUC-Rio. See COPYRIGHT.

#include "api/api.h"
#include "core/gc.h"
#include "core/tab.h"
#include "text/strfmt.h"
#include "text/strscan.h"
#include "vm/bc.h"
#include "vm/err.h"
#include "vm/meta.h"
#include "vm/vm.h"
#if LJ_HASFFI
#include "ffi/cdata.h"
#endif

// Coerce string or cdata to number. Only the checks for arguments raise an
// error for integers which would lose precision. NARG is 0 for all others.
static bool api_tonumber(lua_State *L, cTValue *o, TValue *tmp, int narg) {
	if (tvisstr(o))
		return lj_strscan_num(strV(o), tmp);
#if LJ_HASFFI
	if (tviscdata(o)) {
		CDataValue v;
		int kind = lj_cdata_value(G(L), cdataV(o), &v);
		if (kind == CDV_INT && narg)
			lj_err_arg(L, narg, LJ_ERR_FFI_NUMLOSS);
		if (kind != CDV_NUM)
			return false;
		copyTV(L, tmp, &v.tv);
		return true;
	}
#endif
	UNUSED(L);
	UNUSED(narg);
	return false;
}

// Returns a number, which may be converted to TMP, or NULL.
static LJ_AINLINE cTValue *api_num(lua_State *L, cTValue *o, TValue *tmp, int narg) {
	if (LJ_LIKELY(tvisnum(o)))
		return o;
	return api_tonumber(L, o, tmp, narg) ? tmp : NULL;
}

LUA_API int lua_type(lua_State *L, int idx) {
	cTValue *o = lj_api_slot(L, idx);
	if (tvisnum(o)) {
		return LUA_TNUMBER;
	} else if (o == niltv(L)) {
		return LUA_TNONE;
	} else { // Magic internal/external tag conversion. ORDER LJ_T
		uint32_t t = ~itype(o);
#if LJ_64
		int tt = (int)((U64x(75a06, 98042110) >> 4 * t) & 15u);
#else
		int tt = (int)(((t < 8 ? 0x98042110u : 0x75a06u) >> 4 * (t & 7)) & 15u);
#endif
		lj_assertL(tt != LUA_TNIL || tvisnil(o), "bad tag conversion");
		return tt;
	}
}

LUALIB_API void luaL_checktype(lua_State *L, int idx, int tt) {
	if (lua_type(L, idx) != tt)
		lj_err_argt(L, idx, tt);
}

LUALIB_API void luaL_checkany(lua_State *L, int idx) {
	if (lj_api_slot(L, idx) == niltv(L))
		lj_err_arg(L, idx, LJ_ERR_NOVAL);
}

LUA_API const char *lua_typename(lua_State *L, int t) {
	UNUSED(L);
	return lj_obj_typename[t + 1];
}

LUA_API int lua_iscfunction(lua_State *L, int idx) {
	cTValue *o = lj_api_slot(L, idx);
	return tvisfunc(o) && !isluafunc(funcV(o));
}

LUA_API int lua_isnumber(lua_State *L, int idx) {
	TValue tmp;
	return api_num(L, lj_api_slot(L, idx), &tmp, 0) != NULL;
}

LUA_API int lua_isstring(lua_State *L, int idx) {
	cTValue *o = lj_api_slot(L, idx);
	return (tvisstr(o) || tvisnum(o));
}

LUA_API int lua_isuserdata(lua_State *L, int idx) {
	cTValue *o = lj_api_slot(L, idx);
	return (tvisudata(o) || tvislightud(o));
}

LUA_API int lua_rawequal(lua_State *L, int idx1, int idx2) {
	cTValue *o1 = lj_api_slot(L, idx1);
	cTValue *o2 = lj_api_slot(L, idx2);
	return (o1 == niltv(L) || o2 == niltv(L)) ? 0 : lj_obj_equal(o1, o2);
}

// Call a comparison metamethod. BASE is its frame or already the result.
static int api_callcomp(lua_State *L, TValue *base) {
	if ((uintptr_t)base <= 1)
		return (int)(uintptr_t)base;
	L->top = base + 2;
	lj_vm_call(L, base, 1 + 1);
	L->top -= 3;
	return tvistruecond(L->top + 2);
}

LUA_API int lua_equal(lua_State *L, int idx1, int idx2) {
	cTValue *o1 = lj_api_slot(L, idx1);
	cTValue *o2 = lj_api_slot(L, idx2);
	if (tvisnum(o1) && tvisnum(o2))
		return numV(o1) == numV(o2);
	if (itype(o1) != itype(o2))
		return 0;
	if (tvispri(o1))
		return o1 != niltv(L) && o2 != niltv(L);
	if (o1->u64 == o2->u64)
		return 1;
	if (!tvistabud(o1))
		return 0;
	return api_callcomp(L, lj_meta_equal(L, gcV(o1), gcV(o2), 0));
}

LUA_API int lua_lessthan(lua_State *L, int idx1, int idx2) {
	cTValue *o1 = lj_api_slot(L, idx1);
	cTValue *o2 = lj_api_slot(L, idx2);
	if (o1 == niltv(L) || o2 == niltv(L))
		return 0;
	if (tvisnum(o1) && tvisnum(o2))
		return numV(o1) < numV(o2);
	return api_callcomp(L, lj_meta_comp(L, o1, o2, 0));
}

LUA_API lua_Number lua_tonumberx(lua_State *L, int idx, int *ok) {
	TValue tmp;
	cTValue *n = api_num(L, lj_api_slot(L, idx), &tmp, 0);
	if (ok)
		*ok = n != NULL;
	return n ? numV(n) : 0;
}

LUA_API lua_Number lua_tonumber(lua_State *L, int idx) { return lua_tonumberx(L, idx, NULL); }

LUA_API lua_Integer lua_tointegerx(lua_State *L, int idx, int *ok) {
	return (lua_Integer)lj_num2i64(lua_tonumberx(L, idx, ok));
}

LUA_API lua_Integer lua_tointeger(lua_State *L, int idx) { return lua_tointegerx(L, idx, NULL); }

LUALIB_API lua_Number luaL_checknumber(lua_State *L, int idx) {
	TValue tmp;
	cTValue *n = api_num(L, lj_api_slot(L, idx), &tmp, idx);
	if (!n)
		lj_err_argt(L, idx, LUA_TNUMBER);
	return numV(n);
}

LUALIB_API lua_Number luaL_optnumber(lua_State *L, int idx, lua_Number def) {
	return tvisnil(lj_api_slot(L, idx)) ? def : luaL_checknumber(L, idx);
}

LUALIB_API lua_Integer luaL_checkinteger(lua_State *L, int idx) {
	return (lua_Integer)lj_num2i64(luaL_checknumber(L, idx));
}

LUALIB_API lua_Integer luaL_optinteger(lua_State *L, int idx, lua_Integer def) {
	return tvisnil(lj_api_slot(L, idx)) ? def : luaL_checkinteger(L, idx);
}

LUA_API int lua_toboolean(lua_State *L, int idx) {
	cTValue *o = lj_api_slot(L, idx);
	return tvistruecond(o);
}

// Returns a string or NULL. Replaces a number in the stack slot.
static GCstr *api_str(lua_State *L, int idx) {
	TValue *o = lj_api_slot(L, idx);
	if (LJ_LIKELY(tvisstr(o)))
		return strV(o);
	if (!tvisnum(o))
		return NULL;
	lj_gc_check(L);
	o = lj_api_slot(L, idx); // GC may move the stack.
	GCstr *s = lj_strfmt_num(L, o);
	setstrV(L, o, s);
	return s;
}

LUA_API const char *lua_tolstring(lua_State *L, int idx, size_t *len) {
	GCstr *s = api_str(L, idx);
	if (len)
		*len = s ? s->len : 0;
	return s ? strdata(s) : NULL;
}

LUALIB_API const char *luaL_checklstring(lua_State *L, int idx, size_t *len) {
	GCstr *s = api_str(L, idx);
	if (!s)
		lj_err_argt(L, idx, LUA_TSTRING);
	if (len)
		*len = s->len;
	return strdata(s);
}

LUALIB_API const char *luaL_optlstring(lua_State *L, int idx, const char *def, size_t *len) {
	if (!tvisnil(lj_api_slot(L, idx)))
		return luaL_checklstring(L, idx, len);
	if (len)
		*len = def ? strlen(def) : 0;
	return def;
}

LUALIB_API int luaL_checkoption(lua_State *L, int idx, const char *def, const char *const lst[]) {
	const char *s = lua_tolstring(L, idx, NULL);
	if (s == NULL && (s = def) == NULL)
		lj_err_argt(L, idx, LUA_TSTRING);
	for (ptrdiff_t i = 0; lst[i]; i++)
		if (strcmp(lst[i], s) == 0)
			return (int)i;
	lj_err_argv(L, idx, LJ_ERR_INVOPTM, s);
}

LUA_API size_t lua_objlen(lua_State *L, int idx) {
	TValue *o = lj_api_slot(L, idx);
	if (tvisstr(o)) {
		return strV(o)->len;
	} else if (tvistab(o)) {
		return (size_t)lj_tab_len(tabV(o));
	} else if (tvisudata(o)) {
		return udataV(o)->len;
	} else if (tvisnum(o)) {
		GCstr *s = lj_strfmt_num(L, o);
		setstrV(L, o, s);
		return s->len;
	} else {
		return 0;
	}
}

LUA_API lua_CFunction lua_tocfunction(lua_State *L, int idx) {
	cTValue *o = lj_api_slot(L, idx);
	if (tvisfunc(o)) {
		BCOp op = bc_op(*mref(funcV(o)->c.pc, BCIns));
		if (op == BC_FUNCC || op == BC_FUNCCW)
			return funcV(o)->c.f;
	}
	return NULL;
}

LUA_API void *lua_touserdata(lua_State *L, int idx) {
	cTValue *o = lj_api_slot(L, idx);
	if (tvisudata(o))
		return uddata(udataV(o));
	else if (tvislightud(o))
		return lightudV(G(L), o);
	else
		return NULL;
}

LUA_API lua_State *lua_tothread(lua_State *L, int idx) {
	cTValue *o = lj_api_slot(L, idx);
	return (!tvisthread(o)) ? NULL : threadV(o);
}

LUA_API const void *lua_topointer(lua_State *L, int idx) {
	return lj_obj_ptr(G(L), lj_api_slot(L, idx));
}
