/*
** lde module import stub.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
**
** Import-library equivalent for native modules built against an lde
** distribution. Every public LuaJIT C API function is defined here with
** hidden visibility and tail-calls through a function pointer table that
** is filled by a constructor:
**
**   - lde-built executable: resolve everything through its lde_sym.
**   - stock LuaJIT (e.g. "lde bundle" on plain luajit): resolve every
**     name through the dynamic linker / PE export tables.
**
** Link this archive into the module instead of libluajit.a/libluajit.so.
** dlopen() needs -ldl on old glibc only at the final (module) link; the
** archive itself has no such dependency.
*/

/* glibc and musl only declare RTLD_DEFAULT with _GNU_SOURCE (newer glibc
** happens to expose it by default, which hid this locally).
*/
#if !defined(_WIN32) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include <stdarg.h>
#include <stddef.h>

#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
#include "luajit.h"

#include "lde_api_list.h"

#if defined(_WIN32)
#define WIN32_LEAN_AND_MEAN
#include <windows.h>
#else
#include <dlfcn.h>
#endif

typedef void *(*lde_stub_symfn)(const char *);

/* Function pointer table filled by the constructor below. */
static struct {
#define LDE_STUB_FIELD(ret, name, params, args) ret (*name) params;
  LDE_API_FUNCS(LDE_STUB_FIELD)
  LDE_API_VOID_FUNCS(LDE_STUB_FIELD)
#undef LDE_STUB_FIELD
} api;

/* -- Hidden-visibility trampolines -------------------------------------- */

#define LDE_STUB_FUNC(ret, name, params, args) \
  ret name params { return api.name args; }
LDE_API_FUNCS(LDE_STUB_FUNC)
#undef LDE_STUB_FUNC

#define LDE_STUB_VFUNC(ret, name, params, args) \
  ret name params { api.name args; }
LDE_API_VOID_FUNCS(LDE_STUB_VFUNC)
#undef LDE_STUB_VFUNC

/* lua_pushfstring and luaL_error are variadic, so they cannot forward
** through a function pointer of their own. Build them on the va_list API.
*/
const char *lua_pushfstring(lua_State *L, const char *fmt, ...)
{
  va_list argp;
  const char *s;
  va_start(argp, fmt);
  s = api.lua_pushvfstring(L, fmt, argp);
  va_end(argp);
  return s;
}

int luaL_error(lua_State *L, const char *fmt, ...)
{
  va_list argp;
  api.luaL_where(L, 1);
  va_start(argp, fmt);
  api.lua_pushvfstring(L, fmt, argp);
  va_end(argp);
  api.lua_concat(L, 2);
  return api.lua_error(L);
}

/* -- Symbol resolver ---------------------------------------------------- */

#if defined(_WIN32)

static lde_stub_symfn lde_stub_findsym(void)
{
  return (lde_stub_symfn)(void *)GetProcAddress(GetModuleHandleA(NULL),
					       "lde_sym");
}

static void *lde_stub_lookup(const char *name)
{
  HMODULE h = GetModuleHandleA(NULL);
  void *p = h ? (void *)GetProcAddress(h, name) : NULL;
  if (!p) {
    h = GetModuleHandleA("lua51.dll");
    if (h) p = (void *)GetProcAddress(h, name);
  }
  return p;
}

#else

static lde_stub_symfn lde_stub_findsym(void)
{
  return (lde_stub_symfn)dlsym(RTLD_DEFAULT, "lde_sym");
}

static void *lde_stub_lookup(const char *name)
{
  return dlsym(RTLD_DEFAULT, name);
}

#endif

static void lde_stub_resolve(void) __attribute__((constructor));
static void lde_stub_resolve(void)
{
  lde_stub_symfn sym = lde_stub_findsym();
  if (sym) {
#define LDE_STUB_BIND(ret, name, params, args) \
    api.name = (ret (*) params)sym(#name);
    LDE_API_FUNCS(LDE_STUB_BIND)
    LDE_API_VOID_FUNCS(LDE_STUB_BIND)
#undef LDE_STUB_BIND
  } else {
#define LDE_STUB_BIND(ret, name, params, args) \
    api.name = (ret (*) params)lde_stub_lookup(#name);
    LDE_API_FUNCS(LDE_STUB_BIND)
    LDE_API_VOID_FUNCS(LDE_STUB_BIND)
#undef LDE_STUB_BIND
  }
}

/* -- Hide the definitions from the module's export table ---------------- */
/* LUA_API gives the declarations default visibility before we define
** them, which overrides -fvisibility=hidden. Apply the hidden attribute
** at the assembler level instead; this does not conflict.
*/

#if defined(__ELF__)
#define LDE_STUB_HIDE(ret, name, params, args) __asm__(".hidden " #name);
#define LDE_STUB_HIDE_E(name) __asm__(".hidden " #name);
LDE_API_FUNCS(LDE_STUB_HIDE)
LDE_API_VOID_FUNCS(LDE_STUB_HIDE)
LDE_API_VARIADIC(LDE_STUB_HIDE_E)
#undef LDE_STUB_HIDE
#undef LDE_STUB_HIDE_E
#elif defined(__MACH__)
#define LDE_STUB_HIDE(ret, name, params, args) \
  __asm__(".private_extern _" #name);
#define LDE_STUB_HIDE_E(name) __asm__(".private_extern _" #name);
LDE_API_FUNCS(LDE_STUB_HIDE)
LDE_API_VOID_FUNCS(LDE_STUB_HIDE)
LDE_API_VARIADIC(LDE_STUB_HIDE_E)
#undef LDE_STUB_HIDE
#undef LDE_STUB_HIDE_E
#endif
