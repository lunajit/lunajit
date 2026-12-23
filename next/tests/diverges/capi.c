/* Lua/C API functions with cdata as table keys and as numbers. */

#include "lua.h"
#include "lauxlib.h"

static int gettable(lua_State *L)
{
  lua_settop(L, 2);
  lua_gettable(L, 1);
  return 1;
}

static int settable(lua_State *L)
{
  lua_settop(L, 3);
  lua_settable(L, 1);
  return 0;
}

static int rawget(lua_State *L)
{
  lua_settop(L, 2);
  lua_rawget(L, 1);
  return 1;
}

static int rawset(lua_State *L)
{
  lua_settop(L, 3);
  lua_rawset(L, 1);
  return 0;
}

static int next(lua_State *L)
{
  lua_settop(L, 2);
  return lua_next(L, 1) ? 2 : 0;
}

/* rawgeti(t, k) for a small integer. */
static int rawgeti(lua_State *L)
{
  lua_rawgeti(L, 1, (int)lua_tointeger(L, 2));
  return 1;
}

/* All ways to get a number from an argument which don't raise an error. */
static int tonumbers(lua_State *L)
{
  int ok = -1;
  lua_pushboolean(L, lua_isnumber(L, 1));
  lua_pushnumber(L, lua_tonumber(L, 1));
  lua_pushnumber(L, lua_tonumberx(L, 1, &ok));
  lua_pushinteger(L, ok);
  lua_pushnumber(L, (lua_Number)lua_tointeger(L, 1));
  lua_pushnumber(L, (lua_Number)lua_tointegerx(L, 1, &ok));
  lua_pushinteger(L, ok);
  lua_pushstring(L, lua_typename(L, lua_type(L, 1)));
  return 8;
}

static int checknumber(lua_State *L)
{
  lua_pushnumber(L, luaL_checknumber(L, 1));
  return 1;
}

static int optnumber(lua_State *L)
{
  lua_pushnumber(L, luaL_optnumber(L, 1, 99));
  return 1;
}

static int checkinteger(lua_State *L)
{
  lua_pushnumber(L, (lua_Number)luaL_checkinteger(L, 1));
  return 1;
}

static int optinteger(lua_State *L)
{
  lua_pushnumber(L, (lua_Number)luaL_optinteger(L, 1, 99));
  return 1;
}

static const luaL_Reg lib[] = {
  { "gettable", gettable },
  { "settable", settable },
  { "rawget", rawget },
  { "rawset", rawset },
  { "next", next },
  { "rawgeti", rawgeti },
  { "tonumbers", tonumbers },
  { "checknumber", checknumber },
  { "optnumber", optnumber },
  { "checkinteger", checkinteger },
  { "optinteger", optinteger },
  { NULL, NULL }
};

LUALIB_API int luaopen_capi(lua_State *L)
{
  lua_newtable(L);
  luaL_register(L, NULL, lib);
  return 1;
}
