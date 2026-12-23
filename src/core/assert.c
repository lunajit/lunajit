// Internal assertions.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#if defined(LUA_USE_ASSERT) || defined(LUA_USE_APICHECK)

#include <stdio.h>

#include "core/obj.h"

void lj_assert_fail(
	global_State *g, const char *file, int line, const char *func, const char *fmt, ...) {
	va_list argp;
	va_start(argp, fmt);
	fprintf(stderr, "LuaJIT ASSERT %s:%d: %s: ", file, line, func);
	vfprintf(stderr, fmt, argp);
	fputc('\n', stderr);
	va_end(argp);
	UNUSED(g); // May be NULL. TODO: optionally dump state.
	abort();
}

#endif
