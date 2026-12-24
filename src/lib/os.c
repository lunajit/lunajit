// OS library.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// Major portions taken verbatim or adapted from the Lua interpreter.
// Copyright (C) 1994-2008 Lua.org, PUC-Rio. See COPYRIGHT.

#include <errno.h>
#include <time.h>

#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"

#include "core/buf.h"
#include "core/gc.h"
#include "core/obj.h"
#include "core/str.h"
#include "lib/lib.h"
#include "vm/err.h"

#if LJ_TARGET_POSIX || LJ_TARGET_WASM
#include <unistd.h>
#else
#include <stdio.h>
#endif

#include <locale.h>

// -----------------------------------------------------------------------------

#define LJLIB_MODULE_os

LJLIB_CF(os_execute) {
#if LJ_NO_SYSTEM
#if LJ_52
	errno = ENOSYS;
	return luaL_fileresult(L, 0, NULL);
#else
	lua_pushinteger(L, -1);
	return 1;
#endif
#else
	const char *cmd = luaL_optstring(L, 1, NULL);
	int stat = system(cmd);
#if LJ_52
	if (cmd)
		return luaL_execresult(L, stat);
	setboolV(L->top++, 1);
#else
	setintV(L->top++, stat);
#endif
	return 1;
#endif
}

LJLIB_CF(os_remove) {
	const char *filename = luaL_checkstring(L, 1);
	return luaL_fileresult(L, remove(filename) == 0, filename);
}

LJLIB_CF(os_rename) {
	const char *fromname = luaL_checkstring(L, 1);
	const char *toname = luaL_checkstring(L, 2);
	return luaL_fileresult(L, rename(fromname, toname) == 0, fromname);
}

#if LJ_TARGET_POSIX || (LJ_TARGET_WASM && !defined(__wasi__))
#define OS_MKSTEMP 1

// Resolve temporary directory (POSIX TMPDIR or /tmp fallback).
static const char *os_tmpdir(void) {
	const char *dir = getenv("TMPDIR");
	return dir ? dir : "/tmp";
}
#endif

LJLIB_CF(os_tmpname) {
#if LJ_TARGET_IOS || defined(__wasi__)
	lj_err_caller(L, LJ_ERR_OSUNIQF);
	return 0;
#else
#if OS_MKSTEMP
	const char *tmpdir = os_tmpdir();
	size_t dirlen = strlen(tmpdir);
	// dirlen + "/lua_XXXXXX" + NUL
	char *buf = lj_buf_need(lj_buf_tmp_(L), dirlen + 12);
	memcpy(buf, tmpdir, dirlen);
	buf[dirlen] = '/';
	memcpy(buf + dirlen + 1, "lua_XXXXXX", 11);
	int fp = mkstemp(buf);
	if (fp != -1)
		close(fp);
	else
		lj_err_caller(L, LJ_ERR_OSUNIQF);
	setstrV(L, L->top++, lj_str_new(L, buf, dirlen + 11));
	lj_gc_check(L); // Only after creating the string. It may shrink tmpbuf.
	return 1;
#else
	char buf[L_tmpnam];
	if (tmpnam(buf) == NULL)
		lj_err_caller(L, LJ_ERR_OSUNIQF);
	lua_pushstring(L, buf);
	return 1;
#endif
#endif
}

LJLIB_CF(os_getenv) {
	lua_pushstring(L, getenv(luaL_checkstring(L, 1))); // if NULL push nil
	return 1;
}

LJLIB_CF(os_exit) {
	int status;
	if (L->base < L->top && tvisbool(L->base))
		status = boolV(L->base) ? EXIT_SUCCESS : EXIT_FAILURE;
	else
		status = lj_lib_optint(L, 1, EXIT_SUCCESS);
	if (L->base + 1 < L->top && tvistruecond(L->base + 1))
		lua_close(L);
	exit(status);
	return 0; // Unreachable.
}

LJLIB_CF(os_clock) {
	setnumV(L->top++, ((lua_Number)clock()) * (1.0 / (lua_Number)CLOCKS_PER_SEC));
	return 1;
}

// -----------------------------------------------------------------------------

static void setfield(lua_State *L, const char *key, int value) {
	lua_pushinteger(L, value);
	lua_setfield(L, -2, key);
}

static void setboolfield(lua_State *L, const char *key, int value) {
	if (value < 0) // undefined?
		return;    // does not set field
	lua_pushboolean(L, value);
	lua_setfield(L, -2, key);
}

static int getboolfield(lua_State *L, const char *key) {
	lua_getfield(L, -1, key);
	int res = lua_isnil(L, -1) ? -1 : lua_toboolean(L, -1);
	lua_pop(L, 1);
	return res;
}

static int getfield(lua_State *L, const char *key, int d) {
	int res;
	lua_getfield(L, -1, key);
	if (lua_isnumber(L, -1)) {
		res = (int)lua_tointeger(L, -1);
	} else {
		if (d < 0)
			lj_err_callerv(L, LJ_ERR_OSDATEF, key);
		res = d;
	}
	lua_pop(L, 1);
	return res;
}

LJLIB_CF(os_date) {
	const char *s = luaL_optstring(L, 1, "%c");
	time_t t = lua_isnoneornil(L, 2) ? time(NULL) : (time_t)lj_num2i64(luaL_checknumber(L, 2));
	struct tm *stm;
#if LJ_TARGET_POSIX || LJ_TARGET_WASM
	struct tm rtm;
#endif
	if (*s == '!') { // UTC?
		s++;         // Skip '!'
#if LJ_TARGET_POSIX || LJ_TARGET_WASM
		stm = gmtime_r(&t, &rtm);
#else
		stm = gmtime(&t);
#endif
	} else {
#if LJ_TARGET_POSIX || LJ_TARGET_WASM
		stm = localtime_r(&t, &rtm);
#else
		stm = localtime(&t);
#endif
	}
	if (stm == NULL) { // Invalid date?
		setnilV(L->top++);
	} else if (strcmp(s, "*t") == 0) {
		lua_createtable(L, 0, 9); // 9 = number of fields
		setfield(L, "sec", stm->tm_sec);
		setfield(L, "min", stm->tm_min);
		setfield(L, "hour", stm->tm_hour);
		setfield(L, "day", stm->tm_mday);
		setfield(L, "month", stm->tm_mon + 1);
		setfield(L, "year", stm->tm_year + 1900);
		setfield(L, "wday", stm->tm_wday + 1);
		setfield(L, "yday", stm->tm_yday + 1);
		setboolfield(L, "isdst", stm->tm_isdst);
	} else if (*s) {
		SBuf *sb = &G(L)->tmpbuf;
		MSize sz = 0, retry = 4;
		for (const char *q = s; *q; q++)
			sz += (*q == '%') ? 30 : 1; // Overflow doesn't matter.
		setsbufL(sb, L);
		while (retry--) { // Limit growth for invalid format or empty result.
			char *buf = lj_buf_need(sb, sz);
			size_t len = strftime(buf, sbufsz(sb), s, stm);
			if (len) {
				setstrV(L, L->top++, lj_str_new(L, buf, len));
				lj_gc_check(L);
				break;
			}
			sz += (sz | 1);
		}
#if LJ_TARGET_WASM
		// This C library gives up on a format with a conversion it doesn't know.
		// Others copy it.
		if (retry == (MSize)-1) {
			lj_buf_reset(sb);
			for (; *s; s++) {
				char part[4] = { s[0], 0, 0, 0 };
				if (*s == '%' && s[1]) {
					part[1] = *++s;
					if ((*s == 'E' || *s == 'O') && s[1])
						part[2] = *++s;
				}
				char out[128];
				size_t len = part[1] ? strftime(out, sizeof(out), part, stm) : 0;
				if (!len && part[1] != 'p' && part[1] != 'Z') {
					len = strlen(part);
					memcpy(out, part, len);
				}
				lj_buf_putmem(sb, out, (MSize)len);
			}
			setstrV(L, L->top++, lj_buf_str(L, sb));
			lj_gc_check(L);
		}
#endif
	} else {
		setstrV(L, L->top++, &G(L)->strempty);
	}
	return 1;
}

LJLIB_CF(os_time) {
	time_t t;
	errno = 0;
	if (lua_isnoneornil(L, 1)) { // called without args?
		t = time(NULL);          // get current time
	} else {
		struct tm ts;
		luaL_checktype(L, 1, LUA_TTABLE);
		lua_settop(L, 1); // make sure table is at the top
		ts.tm_sec = getfield(L, "sec", 0);
		ts.tm_min = getfield(L, "min", 0);
		ts.tm_hour = getfield(L, "hour", 12);
		ts.tm_mday = getfield(L, "day", -1);
		ts.tm_mon = (int)((unsigned int)getfield(L, "month", -1) - 1u);
		ts.tm_year = (int)((unsigned int)getfield(L, "year", -1) - 1900u);
		ts.tm_isdst = getboolfield(L, "isdst");
		t = mktime(&ts);
	}
	if (t == (time_t)(-1) && errno != 0)
		lua_pushnil(L);
	else
		lua_pushnumber(L, (lua_Number)t);
	return 1;
}

LJLIB_CF(os_difftime) {
	lua_pushnumber(L, difftime((time_t)lj_num2i64(luaL_checknumber(L, 1)),
						  (time_t)lj_num2i64(luaL_optnumber(L, 2, (lua_Number)0))));
	return 1;
}

// -----------------------------------------------------------------------------

LJLIB_CF(os_setlocale) {
	GCstr *s = lj_lib_optstr(L, 1);
	const char *str = s ? strdata(s) : NULL;
	int opt = lj_lib_checkopt(L, 2, 6, "\5ctype\7numeric\4time\7collate\10monetary\1\377\3all");
	if (opt == 0)
		opt = LC_CTYPE;
	else if (opt == 1)
		opt = LC_NUMERIC;
	else if (opt == 2)
		opt = LC_TIME;
	else if (opt == 3)
		opt = LC_COLLATE;
	else if (opt == 4)
		opt = LC_MONETARY;
	else if (opt == 6)
		opt = LC_ALL;
	lua_pushstring(L, setlocale(opt, str));
	return 1;
}

// -----------------------------------------------------------------------------

#include "gen/libdef.h"

LUALIB_API int luaopen_os(lua_State *L) {
	LJ_LIB_REG(L, LUA_OSLIBNAME, os);
	return 1;
}
