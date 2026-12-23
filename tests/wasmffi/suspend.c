#include "lauxlib.h"
#include "lua.h"
#include "luajit.h"
#include "lualib.h"
#include <emscripten.h>
#include <stdio.h>
static lua_State *mainL;
int t_sleep(int ms) {
	luaJIT_suspend(mainL);
	emscripten_sleep(ms);
	luaJIT_unsuspend(mainL);
	return ms;
}
// C code goes on after the suspension and calls back into Lua.
int t_sleepcall(int ms, int (*cb)(int)) { return cb(t_sleep(ms)) + 1; }
int t_call(int (*cb)(int), int n) { return cb(n) + 1; }
// Run a callback from the event loop. It may suspend, too.
typedef void (*Callback)(int);
EMSCRIPTEN_KEEPALIVE void t_fire(Callback cb, int n) { cb(n); }
// clang-format off
EM_JS(void, later, (Callback cb, int n, int ms), {
	setTimeout(() => { _t_fire(cb, n).catch((e) => process.exit(e.status)); }, ms);
});
// clang-format on
void t_later(Callback cb, int n, int ms) { later(cb, n, ms); }
int main(int argc, char **argv) {
	lua_State *L = mainL = luaL_newstate();
	luaL_openlibs(L);
	if (argc != 3 || luaL_loadfile(L, argv[1]))
		return 1;
	lua_pushstring(L, argv[2]);
	if (lua_pcall(L, 1, 0, 0))
		printf("FAILED %s\n", lua_tostring(L, -1));
	return 0;
}
