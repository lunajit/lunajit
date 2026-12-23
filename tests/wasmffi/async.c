#include <stdio.h>
#include <emscripten.h>
#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
static void (*later)(void *);
static void run(void *ud) { later(ud); }
/* Run a callback from the event loop. */
void t_later(void (*cb)(void *), void *ud) { later = cb; emscripten_async_call(run, ud, 0); }
int t_call(int (*cb)(int), int n) { return cb(n) + 1; }
int main(int argc, char **argv)
{
  lua_State *L = luaL_newstate();
  luaL_openlibs(L);
  if (argc != 3 || luaL_loadfile(L, argv[1])) return 1;
  lua_pushstring(L, argv[2]);
  if (lua_pcall(L, 1, 0, 0)) printf("FAILED %s\n", lua_tostring(L, -1));
  return 0;  /* The runtime and the Lua state stay alive. */
}
