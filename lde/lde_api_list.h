// LuaJIT/lde public C API list (X-macro).
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// Single sorted source of truth for the lde_sym built-in table
// (lde/lde_sym.c) and the module import stub (lde/lde_stub.c).
//
// LDE_API_FUNCS(X)      non-void return, non-variadic:
//                         X(ret, name, (params), (args))
// LDE_API_VOID_FUNCS(X) void return, non-variadic:
//                         X(ret, name, (params), (args))
// LDE_API_VARIADIC(X)   variadic (declared with "..."):
//                         X(name)
//
// All entries below are in strict strcmp(name) order so that
// lde_sym.c can use a static table with bsearch and no init.

#ifndef LDE_API_LIST_H
#define LDE_API_LIST_H

#define LDE_API_ALL(XF, XV, XE) \
	XF(const char *, luaJIT_profile_dumpstack, \
		(lua_State * L, const char *fmt, int depth, size_t *len), (L, fmt, depth, len)) \
	XV(void, luaJIT_profile_start, \
		(lua_State * L, const char *mode, luaJIT_profile_callback cb, void *data), \
		(L, mode, cb, data)) \
	XV(void, luaJIT_profile_stop, (lua_State * L), (L)) \
	XF(int, luaJIT_setmode, (lua_State * L, int idx, int mode), (L, idx, mode)) \
	XV(void, luaJIT_suspend, (lua_State * L), (L)) \
	XV(void, luaJIT_unsuspend, (lua_State * L), (L)) \
	XV(void, luaL_addlstring, (luaL_Buffer * B, const char *s, size_t l), (B, s, l)) \
	XV(void, luaL_addstring, (luaL_Buffer * B, const char *s), (B, s)) \
	XV(void, luaL_addvalue, (luaL_Buffer * B), (B)) \
	XF(int, luaL_argerror, (lua_State * L, int numarg, const char *extramsg), \
		(L, numarg, extramsg)) \
	XV(void, luaL_buffinit, (lua_State * L, luaL_Buffer * B), (L, B)) \
	XF(int, luaL_callmeta, (lua_State * L, int obj, const char *e), (L, obj, e)) \
	XV(void, luaL_checkany, (lua_State * L, int narg), (L, narg)) \
	XF(lua_Integer, luaL_checkinteger, (lua_State * L, int numArg), (L, numArg)) \
	XF(const char *, luaL_checklstring, (lua_State * L, int numArg, size_t *l), (L, numArg, l)) \
	XF(lua_Number, luaL_checknumber, (lua_State * L, int numArg), (L, numArg)) \
	XF(int, luaL_checkoption, (lua_State * L, int narg, const char *def, const char *const lst[]), \
		(L, narg, def, lst)) \
	XV(void, luaL_checkstack, (lua_State * L, int sz, const char *msg), (L, sz, msg)) \
	XV(void, luaL_checktype, (lua_State * L, int narg, int t), (L, narg, t)) \
	XF(void *, luaL_checkudata, (lua_State * L, int ud, const char *tname), (L, ud, tname)) \
	XE(luaL_error) \
	XF(int, luaL_execresult, (lua_State * L, int stat), (L, stat)) \
	XF(int, luaL_fileresult, (lua_State * L, int stat, const char *fname), (L, stat, fname)) \
	XF(const char *, luaL_findtable, (lua_State * L, int idx, const char *fname, int szhint), \
		(L, idx, fname, szhint)) \
	XF(int, luaL_getmetafield, (lua_State * L, int obj, const char *e), (L, obj, e)) \
	XF(const char *, luaL_gsub, (lua_State * L, const char *s, const char *p, const char *r), \
		(L, s, p, r)) \
	XF(int, luaL_loadbuffer, (lua_State * L, const char *buff, size_t sz, const char *name), \
		(L, buff, sz, name)) \
	XF(int, luaL_loadbufferx, \
		(lua_State * L, const char *buff, size_t sz, const char *name, const char *mode), \
		(L, buff, sz, name, mode)) \
	XF(int, luaL_loadfile, (lua_State * L, const char *filename), (L, filename)) \
	XF(int, luaL_loadfilex, (lua_State * L, const char *filename, const char *mode), \
		(L, filename, mode)) \
	XF(int, luaL_loadstring, (lua_State * L, const char *s), (L, s)) \
	XF(int, luaL_newmetatable, (lua_State * L, const char *tname), (L, tname)) \
	XF(lua_State *, luaL_newstate, (void), ()) \
	XV(void, luaL_openlib, (lua_State * L, const char *libname, const luaL_Reg *l, int nup), \
		(L, libname, l, nup)) \
	XV(void, luaL_openlibs, (lua_State * L), (L)) \
	XF(lua_Integer, luaL_optinteger, (lua_State * L, int nArg, lua_Integer def), (L, nArg, def)) \
	XF(const char *, luaL_optlstring, (lua_State * L, int numArg, const char *def, size_t *l), \
		(L, numArg, def, l)) \
	XF(lua_Number, luaL_optnumber, (lua_State * L, int nArg, lua_Number def), (L, nArg, def)) \
	XF(char *, luaL_prepbuffer, (luaL_Buffer * B), (B)) \
	XV(void, luaL_pushmodule, (lua_State * L, const char *modname, int sizehint), \
		(L, modname, sizehint)) \
	XV(void, luaL_pushresult, (luaL_Buffer * B), (B)) \
	XF(int, luaL_ref, (lua_State * L, int t), (L, t)) \
	XV(void, luaL_register, (lua_State * L, const char *libname, const luaL_Reg *l), \
		(L, libname, l)) \
	XV(void, luaL_setfuncs, (lua_State * L, const luaL_Reg *l, int nup), (L, l, nup)) \
	XV(void, luaL_setmetatable, (lua_State * L, const char *tname), (L, tname)) \
	XF(void *, luaL_testudata, (lua_State * L, int ud, const char *tname), (L, ud, tname)) \
	XV(void, luaL_traceback, (lua_State * L, lua_State * L1, const char *msg, int level), \
		(L, L1, msg, level)) \
	XF(int, luaL_typerror, (lua_State * L, int narg, const char *tname), (L, narg, tname)) \
	XV(void, luaL_unref, (lua_State * L, int t, int ref), (L, t, ref)) \
	XV(void, luaL_where, (lua_State * L, int lvl), (L, lvl)) \
	XF(lua_CFunction, lua_atpanic, (lua_State * L, lua_CFunction panicf), (L, panicf)) \
	XV(void, lua_call, (lua_State * L, int nargs, int nresults), (L, nargs, nresults)) \
	XF(int, lua_checkstack, (lua_State * L, int sz), (L, sz)) \
	XV(void, lua_close, (lua_State * L), (L)) \
	XV(void, lua_concat, (lua_State * L, int n), (L, n)) \
	XV(void, lua_copy, (lua_State * L, int fromidx, int toidx), (L, fromidx, toidx)) \
	XF(int, lua_cpcall, (lua_State * L, lua_CFunction func, void *ud), (L, func, ud)) \
	XV(void, lua_createtable, (lua_State * L, int narr, int nrec), (L, narr, nrec)) \
	XF(int, lua_dump, (lua_State * L, lua_Writer writer, void *data), (L, writer, data)) \
	XF(int, lua_equal, (lua_State * L, int idx1, int idx2), (L, idx1, idx2)) \
	XF(int, lua_error, (lua_State * L), (L)) \
	XF(int, lua_gc, (lua_State * L, int what, int data), (L, what, data)) \
	XF(lua_Alloc, lua_getallocf, (lua_State * L, void **ud), (L, ud)) \
	XV(void, lua_getfenv, (lua_State * L, int idx), (L, idx)) \
	XV(void, lua_getfield, (lua_State * L, int idx, const char *k), (L, idx, k)) \
	XF(lua_Hook, lua_gethook, (lua_State * L), (L)) \
	XF(int, lua_gethookcount, (lua_State * L), (L)) \
	XF(int, lua_gethookmask, (lua_State * L), (L)) \
	XF(int, lua_getinfo, (lua_State * L, const char *what, lua_Debug *ar), (L, what, ar)) \
	XF(const char *, lua_getlocal, (lua_State * L, const lua_Debug *ar, int n), (L, ar, n)) \
	XF(int, lua_getmetatable, (lua_State * L, int objindex), (L, objindex)) \
	XF(int, lua_getstack, (lua_State * L, int level, lua_Debug *ar), (L, level, ar)) \
	XV(void, lua_gettable, (lua_State * L, int idx), (L, idx)) \
	XF(int, lua_gettop, (lua_State * L), (L)) \
	XF(const char *, lua_getupvalue, (lua_State * L, int funcindex, int n), (L, funcindex, n)) \
	XV(void, lua_insert, (lua_State * L, int idx), (L, idx)) \
	XF(int, lua_iscfunction, (lua_State * L, int idx), (L, idx)) \
	XF(int, lua_isnumber, (lua_State * L, int idx), (L, idx)) \
	XF(int, lua_isstring, (lua_State * L, int idx), (L, idx)) \
	XF(int, lua_isuserdata, (lua_State * L, int idx), (L, idx)) \
	XF(int, lua_isyieldable, (lua_State * L), (L)) \
	XF(int, lua_lessthan, (lua_State * L, int idx1, int idx2), (L, idx1, idx2)) \
	XF(int, lua_load, (lua_State * L, lua_Reader reader, void *dt, const char *chunkname), \
		(L, reader, dt, chunkname)) \
	XF(int, lua_loadx, \
		(lua_State * L, lua_Reader reader, void *dt, const char *chunkname, const char *mode), \
		(L, reader, dt, chunkname, mode)) \
	XF(lua_State *, lua_newstate, (lua_Alloc f, void *ud), (f, ud)) \
	XF(lua_State *, lua_newthread, (lua_State * L), (L)) \
	XF(void *, lua_newuserdata, (lua_State * L, size_t sz), (L, sz)) \
	XF(int, lua_next, (lua_State * L, int idx), (L, idx)) \
	XF(size_t, lua_objlen, (lua_State * L, int idx), (L, idx)) \
	XF(int, lua_pcall, (lua_State * L, int nargs, int nresults, int errfunc), \
		(L, nargs, nresults, errfunc)) \
	XV(void, lua_pushboolean, (lua_State * L, int b), (L, b)) \
	XV(void, lua_pushcclosure, (lua_State * L, lua_CFunction fn, int n), (L, fn, n)) \
	XE(lua_pushfstring) \
	XV(void, lua_pushinteger, (lua_State * L, lua_Integer n), (L, n)) \
	XV(void, lua_pushlightuserdata, (lua_State * L, void *p), (L, p)) \
	XV(void, lua_pushlstring, (lua_State * L, const char *s, size_t l), (L, s, l)) \
	XV(void, lua_pushnil, (lua_State * L), (L)) \
	XV(void, lua_pushnumber, (lua_State * L, lua_Number n), (L, n)) \
	XV(void, lua_pushstring, (lua_State * L, const char *s), (L, s)) \
	XF(int, lua_pushthread, (lua_State * L), (L)) \
	XV(void, lua_pushvalue, (lua_State * L, int idx), (L, idx)) \
	XF(const char *, lua_pushvfstring, (lua_State * L, const char *fmt, va_list argp), \
		(L, fmt, argp)) \
	XF(int, lua_rawequal, (lua_State * L, int idx1, int idx2), (L, idx1, idx2)) \
	XV(void, lua_rawget, (lua_State * L, int idx), (L, idx)) \
	XV(void, lua_rawgeti, (lua_State * L, int idx, int n), (L, idx, n)) \
	XV(void, lua_rawset, (lua_State * L, int idx), (L, idx)) \
	XV(void, lua_rawseti, (lua_State * L, int idx, int n), (L, idx, n)) \
	XV(void, lua_remove, (lua_State * L, int idx), (L, idx)) \
	XV(void, lua_replace, (lua_State * L, int idx), (L, idx)) \
	XF(int, lua_resume, (lua_State * L, int narg), (L, narg)) \
	XV(void, lua_setallocf, (lua_State * L, lua_Alloc f, void *ud), (L, f, ud)) \
	XF(int, lua_setfenv, (lua_State * L, int idx), (L, idx)) \
	XV(void, lua_setfield, (lua_State * L, int idx, const char *k), (L, idx, k)) \
	XF(int, lua_sethook, (lua_State * L, lua_Hook func, int mask, int count), \
		(L, func, mask, count)) \
	XF(const char *, lua_setlocal, (lua_State * L, const lua_Debug *ar, int n), (L, ar, n)) \
	XF(int, lua_setmetatable, (lua_State * L, int objindex), (L, objindex)) \
	XV(void, lua_settable, (lua_State * L, int idx), (L, idx)) \
	XV(void, lua_settop, (lua_State * L, int idx), (L, idx)) \
	XF(const char *, lua_setupvalue, (lua_State * L, int funcindex, int n), (L, funcindex, n)) \
	XF(int, lua_status, (lua_State * L), (L)) \
	XF(int, lua_toboolean, (lua_State * L, int idx), (L, idx)) \
	XF(lua_CFunction, lua_tocfunction, (lua_State * L, int idx), (L, idx)) \
	XF(lua_Integer, lua_tointeger, (lua_State * L, int idx), (L, idx)) \
	XF(lua_Integer, lua_tointegerx, (lua_State * L, int idx, int *isnum), (L, idx, isnum)) \
	XF(const char *, lua_tolstring, (lua_State * L, int idx, size_t *len), (L, idx, len)) \
	XF(lua_Number, lua_tonumber, (lua_State * L, int idx), (L, idx)) \
	XF(lua_Number, lua_tonumberx, (lua_State * L, int idx, int *isnum), (L, idx, isnum)) \
	XF(const void *, lua_topointer, (lua_State * L, int idx), (L, idx)) \
	XF(lua_State *, lua_tothread, (lua_State * L, int idx), (L, idx)) \
	XF(void *, lua_touserdata, (lua_State * L, int idx), (L, idx)) \
	XF(int, lua_type, (lua_State * L, int idx), (L, idx)) \
	XF(const char *, lua_typename, (lua_State * L, int tp), (L, tp)) \
	XF(void *, lua_upvalueid, (lua_State * L, int idx, int n), (L, idx, n)) \
	XV(void, lua_upvaluejoin, (lua_State * L, int idx1, int n1, int idx2, int n2), \
		(L, idx1, n1, idx2, n2)) \
	XF(const lua_Number *, lua_version, (lua_State * L), (L)) \
	XV(void, lua_xmove, (lua_State * from, lua_State * to, int n), (from, to, n)) \
	XF(int, lua_yield, (lua_State * L, int nresults), (L, nresults)) \
	XF(int, luaopen_base, (lua_State * L), (L)) \
	XF(int, luaopen_bit, (lua_State * L), (L)) \
	XF(int, luaopen_debug, (lua_State * L), (L)) \
	XF(int, luaopen_ffi, (lua_State * L), (L)) \
	XF(int, luaopen_io, (lua_State * L), (L)) \
	XF(int, luaopen_jit, (lua_State * L), (L)) \
	XF(int, luaopen_math, (lua_State * L), (L)) \
	XF(int, luaopen_os, (lua_State * L), (L)) \
	XF(int, luaopen_package, (lua_State * L), (L)) \
	XF(int, luaopen_string, (lua_State * L), (L)) \
	XF(int, luaopen_string_buffer, (lua_State * L), (L)) \
	XF(int, luaopen_table, (lua_State * L), (L)) \
	// end of API list

#define LDE_API_NO_X(ret, name, params, args)
#define LDE_API_NO_V(ret, name, params, args)
#define LDE_API_NO_E(name)

#define LDE_API_FUNCS(X)      LDE_API_ALL(X, LDE_API_NO_V, LDE_API_NO_E)
#define LDE_API_VOID_FUNCS(X) LDE_API_ALL(LDE_API_NO_X, X, LDE_API_NO_E)
#define LDE_API_VARIADIC(X)   LDE_API_ALL(LDE_API_NO_X, LDE_API_NO_V, X)

#endif
