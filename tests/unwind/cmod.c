#include <signal.h>
#include <stdint.h>
#include <string.h>
#include <sys/time.h>

#include "lua.h"
#include "lauxlib.h"

/* -- Calls ---------------------------------------------------------------- */

static int c_call(lua_State *L)
{
  int nargs = lua_gettop(L) - 1;
  lua_call(L, nargs, LUA_MULTRET);
  return lua_gettop(L);
}

static int c_pcall(lua_State *L)
{
  int nargs = lua_gettop(L) - 1;
  int st = lua_pcall(L, nargs, LUA_MULTRET, 0);
  lua_pushinteger(L, (lua_Integer)st);
  lua_insert(L, 1);
  return lua_gettop(L);
}

static int c_pcall_handler(lua_State *L)
{
  int top = lua_gettop(L);
  int nargs;
  int st;
  if (top < 2)
    return luaL_error(L, "pcall_handler needs function and handler");
  lua_pushvalue(L, 2);
  lua_insert(L, 1);
  lua_remove(L, 3);
  nargs = lua_gettop(L) - 2;
  st = lua_pcall(L, nargs, LUA_MULTRET, 1);
  lua_remove(L, 1);
  lua_pushinteger(L, (lua_Integer)st);
  lua_insert(L, 1);
  return lua_gettop(L);
}

typedef struct CPData {
  int argref;
  int resref;
} CPData;

static int cpcall_helper(lua_State *L)
{
  CPData *d = (CPData *)lua_touserdata(L, 1);
  int n, nr, i;
  lua_settop(L, 0);
  lua_rawgeti(L, LUA_REGISTRYINDEX, d->argref);
  n = (int)lua_objlen(L, 1);
  lua_rawgeti(L, 1, 1);  /* function */
  for (i = 2; i <= n; i++)
    lua_rawgeti(L, 1, i);
  lua_remove(L, 1);
  lua_call(L, n - 1, LUA_MULTRET);
  nr = lua_gettop(L);
  lua_createtable(L, nr, 0);
  for (i = 1; i <= nr; i++) {
    lua_pushvalue(L, i);
    lua_rawseti(L, -2, i);
  }
  d->resref = luaL_ref(L, LUA_REGISTRYINDEX);
  lua_settop(L, 0);
  return 0;
}

static int c_cpcall(lua_State *L)
{
  int top = lua_gettop(L);
  int argref, st, i, n;
  CPData d;
  lua_createtable(L, top, 0);
  for (i = 1; i <= top; i++) {
    lua_pushvalue(L, i);
    lua_rawseti(L, -2, i);
  }
  argref = luaL_ref(L, LUA_REGISTRYINDEX);
  lua_settop(L, 0);
  d.argref = argref;
  d.resref = LUA_NOREF;
  st = lua_cpcall(L, cpcall_helper, &d);
  luaL_unref(L, LUA_REGISTRYINDEX, argref);
  if (st == 0) {
    lua_rawgeti(L, LUA_REGISTRYINDEX, d.resref);
    luaL_unref(L, LUA_REGISTRYINDEX, d.resref);
    n = (int)lua_objlen(L, 1);
    lua_pushinteger(L, 0);
    lua_insert(L, 1);
    for (i = 1; i <= n; i++)
      lua_rawgeti(L, 2, i);
    lua_remove(L, 2);
    return lua_gettop(L);
  } else {
    lua_pushinteger(L, (lua_Integer)st);
    lua_insert(L, 1);
    return lua_gettop(L);
  }
}

static int c_error(lua_State *L)
{
  return luaL_error(L, "%s", "cmod error");
}

static int c_yield(lua_State *L)
{
  int n = lua_gettop(L);
  return lua_yield(L, n);
}

/* -- SIGALRM hook --------------------------------------------------------- */

static lua_State *alarm_L = NULL;

static void alarm_hook(lua_State *L, lua_Debug *ar)
{
  (void)ar;
  lua_sethook(L, NULL, 0, 0);
  luaL_where(L, 0);
  lua_pushfstring(L, "%sinterrupted!", lua_tostring(L, -1));
  lua_error(L);
}

static void alarm_handler(int sig)
{
  (void)sig;
  if (alarm_L)
    lua_sethook(alarm_L, alarm_hook,
                LUA_MASKCALL | LUA_MASKRET | LUA_MASKCOUNT, 1);
}

static int c_alarm_start(lua_State *L)
{
  int ms = luaL_optint(L, 1, 50);
  struct sigaction sa;
  struct itimerval it;
  memset(&sa, 0, sizeof(sa));
  sa.sa_handler = alarm_handler;
  sigemptyset(&sa.sa_mask);
  sigaction(SIGALRM, &sa, NULL);
  memset(&it, 0, sizeof(it));
  it.it_value.tv_sec = ms / 1000;
  it.it_value.tv_usec = (ms % 1000) * 1000;
  alarm_L = L;
  setitimer(ITIMER_REAL, &it, NULL);
  return 0;
}

static int c_alarm_stop(lua_State *L)
{
  struct itimerval it;
  memset(&it, 0, sizeof(it));
  setitimer(ITIMER_REAL, &it, NULL);
  if (alarm_L)
    lua_sethook(alarm_L, NULL, 0, 0);
  alarm_L = NULL;
  return 0;
}

static const luaL_Reg cmod_funcs[] = {
  { "call", c_call },
  { "pcall", c_pcall },
  { "pcall_handler", c_pcall_handler },
  { "cpcall", c_cpcall },
  { "error", c_error },
  { "yield", c_yield },
  { "alarm_start", c_alarm_start },
  { "alarm_stop", c_alarm_stop },
  { NULL, NULL }
};

int luaopen_cmod(lua_State *L)
{
  luaL_register(L, "cmod", cmod_funcs);
  return 1;
}
