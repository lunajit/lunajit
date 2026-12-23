#include "lauxlib.h"
#include "lua.h"
#include "lualib.h"
#include <emscripten.h>
#include <stdio.h>
int t_sleep(int ms) {
	emscripten_sleep(ms);
	return ms;
}
int t_call(int (*cb)(int), int n) { return cb(n) + 1; }
int main(int argc, char **argv) {
	lua_State *L = luaL_newstate();
	luaL_openlibs(L);
	if (argc < 2 || luaL_dofile(L, argv[1]))
		printf("FAILED %s\n", lua_tostring(L, -1));
	return 0;
}
