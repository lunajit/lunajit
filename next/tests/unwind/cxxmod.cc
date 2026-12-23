#include <cstdio>
#include <stdexcept>

extern "C" {
#include "lua.h"
#include "lauxlib.h"
}

namespace {

struct DtorPrint {
  const char *line;
  explicit DtorPrint(const char *s) : line(s) {}
  ~DtorPrint() {
    std::fputs(line, stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
  }
};

struct DtorApi {
  lua_State *L;
  int ref;
  DtorApi(lua_State *l, int r) : L(l), ref(r) {}
  ~DtorApi() {
    lua_pushstring(L, "dtor-temp");
    lua_pop(L, 1);
    luaL_unref(L, LUA_REGISTRYINDEX, ref);
    std::fputs("cxx:dtor-api", stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
  }
};

int cpp_error_through_dtor(lua_State *L)
{
  DtorPrint guard("cxx:dtor-print");
  lua_settop(L, 1);
  lua_call(L, 0, LUA_MULTRET);
  return lua_gettop(L);
}

int cpp_error_dtor_api(lua_State *L)
{
  int ref;
  lua_pushliteral(L, "cxxmod-ref");
  ref = luaL_ref(L, LUA_REGISTRYINDEX);
  DtorApi guard(L, ref);
  lua_settop(L, 1);
  lua_call(L, 0, LUA_MULTRET);
  return lua_gettop(L);
}

int cpp_swallow_lua_error(lua_State *L)
{
  lua_settop(L, 1);
  try {
    lua_call(L, 0, 0);
  } catch (...) {
    std::fputs("cxx:caught-swallow", stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
    lua_pushliteral(L, "swallowed");
    return 1;
  }
  return 0;
}

int cpp_rethrow_lua_error(lua_State *L)
{
  lua_settop(L, 1);
  try {
    lua_call(L, 0, 0);
  } catch (...) {
    std::fputs("cxx:caught-rethrow", stdout);
    std::fputc('\n', stdout);
    std::fflush(stdout);
    throw;
  }
  return 0;
}

int cpp_throw_int(lua_State *L)
{
  (void)L;
  std::fputs("cxx:throw-int", stdout);
  std::fputc('\n', stdout);
  std::fflush(stdout);
  throw 42;
}

int cpp_throw_runtime(lua_State *L)
{
  (void)L;
  std::fputs("cxx:throw-runtime", stdout);
  std::fputc('\n', stdout);
  std::fflush(stdout);
  throw std::runtime_error("runtime boom");
}

/* A hook has no Lua frame. Its C++ frame must still be unwound. */
int hook_mode;

void cpp_hook(lua_State *L, lua_Debug *)
{
  DtorPrint guard("cxx:dtor-hook");
  lua_sethook(L, NULL, 0, 0);
  if (hook_mode == 1) {  /* An error in a coroutine marks the hook inactive. */
    lua_State *co = lua_newthread(L);
    luaL_loadstring(co, "error('co-error', 0)");
    std::printf("cxx:hook-resume %d\n", lua_resume(co, 0));
    std::fflush(stdout);
    lua_pop(L, 1);
    luaL_loadstring(L, "return 1");  /* Makes L the current thread again. */
    lua_call(L, 0, 0);
  } else if (hook_mode == 2) {
    throw 42;
  }
  luaL_error(L, "hook-error");
}

int cpp_sethook(lua_State *L)
{
  hook_mode = luaL_checkint(L, 1);
  lua_sethook(L, cpp_hook, LUA_MASKCOUNT, 3);
  return 0;
}

/* Reader for lua_load(). */
const char *cpp_reader(lua_State *L, void *, size_t *)
{
  DtorPrint guard("cxx:dtor-reader");
  luaL_error(L, "reader-error");
  return NULL;
}

int cpp_load(lua_State *L)
{
  DtorPrint guard("cxx:dtor-load");
  lua_pushinteger(L, lua_load(L, cpp_reader, NULL, "=cpp"));
  lua_insert(L, -2);
  return 2;
}

/* Error from a metamethod and from __gc. */
int cpp_metamethod(lua_State *L)
{
  DtorPrint guard("cxx:dtor-metamethod");
  return luaL_error(L, "metamethod-error");
}

const luaL_Reg cxxmod_funcs[] = {
  { "sethook", cpp_sethook },
  { "load", cpp_load },
  { "metamethod", cpp_metamethod },
  { "error_through_dtor", cpp_error_through_dtor },
  { "error_dtor_api", cpp_error_dtor_api },
  { "swallow_lua_error", cpp_swallow_lua_error },
  { "rethrow_lua_error", cpp_rethrow_lua_error },
  { "throw_int", cpp_throw_int },
  { "throw_runtime", cpp_throw_runtime },
  { NULL, NULL }
};

}  /* namespace */

extern "C" int luaopen_cxxmod(lua_State *L)
{
  luaL_register(L, "cxxmod", cxxmod_funcs);
  return 1;
}
