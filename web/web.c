/*
** Host for web apps. Runs main.lua in a coroutine, one step per frame.
**
** poll() in web.lua yields to web_step(). Where it cannot yield, it calls
** web_wait(), which suspends the C stack with JSPI, if the browser has it.
*/

#include <stdlib.h>
#include <string.h>
#include <unistd.h>
#include <emscripten.h>

#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
#include "luajit.h"
#include "web.h"

/* In library_web.js. */
extern void web_js_start(void);
extern int web_js_wait(void);
extern void web_js_error(const char *msg);
extern double web_js_scale(void);
extern void web_js_title(const char *title);
extern void web_js_cursor(const char *name);
extern void web_js_lock(int on);
extern void web_js_copy(const char *text);
extern char *web_js_pasted(void);
extern int web_js_audio_open(int rate, int channels);
extern void web_js_audio_close(int stream);
extern void web_js_audio_write(int stream, const int16_t *samples, int frames);
extern int web_js_audio_avail(int stream);
extern int web_js_audio_delay(int stream);
extern void web_js_audio_pause(int stream, int on);
extern void web_js_audio_flush(int stream);
extern int web_js_name(const char *name, int size);
extern int web_js_do(int what, int ref, int name, const WebValue *args, int count, WebValue *result);
extern int web_js_define(const char *source, int size, const char *kinds, int count, int32_t *length, int run);
extern void web_js_drop(int ref);
extern void web_js_closed(int run);
extern void web_js_glyph(const char *text, double size, int weight, double offset, WebGlyph *glyph);
extern void web_js_open(const char *url);
extern void web_js_save(const char *name, const void *data, int size);
extern void web_js_pick(int folder, const char *types);
extern int web_js_picked(char *path, int size);
extern int web_js_folder(const char *path);
extern int web_js_later(const char *path, int on);
extern int web_js_loading(const char *path);
extern int web_js_fetch(const char *method, const char *url, const char *headers,
			const void *body, int size, int timeout);
extern int web_js_fetched(int request, WebResponse *r);
extern void web_js_fetch_end(int request);

extern int web_js_isworker(void);
extern int web_js_worker(const char *code, int size);
extern void web_js_worker_end(int worker);
extern int web_js_worker_file(int worker, const char *path);
extern void web_js_send(int worker, const void *data, int size);
extern char *web_js_receive(int worker, int *size);
extern void web_js_sleep(double ms);

/* Lua modules written in C, from the symbol table of the app. */
__attribute__((weak)) const luaL_Reg web_modules[] = { { 0, 0 } };

/* The program is the only one in this instance of the module. */
static struct {
  lua_State *L;		/* Main thread. Never runs Lua code of the app. */
  lua_State *co;	/* The app. */
  WebEvent *ev;		/* Queued events. */
  uint32_t evpos, evtop, evsize;
  int running;		/* Inside of web_step(). */
  int suspended;	/* Suspended by web_wait(). */
  int width, height;
} web;

/* -- Events --------------------------------------------------------------- */

/* Add an event. Called by JS, which fills in the rest. Successive events of
** a type which can be merged share one.
*/
EMSCRIPTEN_KEEPALIVE WebEvent *web_push(int type, int id, int merge)
{
  WebEvent *e;
  if (merge && web.evtop > web.evpos) {
    e = &web.ev[web.evtop-1];
    if (e->type == type && e->id == id) return e;
  }
  if (web.evtop == web.evsize) {
    uint32_t size = web.evsize ? 2*web.evsize : 64;
    e = (WebEvent *)realloc(web.ev, size * sizeof(WebEvent));
    if (!e) abort();
    web.ev = e;
    web.evsize = size;
  }
  e = &web.ev[web.evtop++];
  memset(e, 0, sizeof(WebEvent));
  e->type = type;
  e->id = id;
  return e;
}

EMSCRIPTEN_KEEPALIVE void web_setsize(int width, int height)
{
  WebEvent *e;
  if (width == web.width && height == web.height) return;
  web.width = width;
  web.height = height;
  e = web_push(WEB_RESIZE, 0, 0);
  e->x = (float)width;
  e->y = (float)height;
}

int web_event(WebEvent *e)
{
  if (web.evpos == web.evtop) {
    web.evpos = web.evtop = 0;
    return 0;
  }
  *e = web.ev[web.evpos++];
  return 1;
}

int web_width(void) { return web.width; }
int web_height(void) { return web.height; }
double web_scale(void) { return web_js_scale(); }
double web_now(void) { return emscripten_get_now(); }

void web_title(const char *title) { web_js_title(title); }
void web_cursor(const char *name) { web_js_cursor(name); }
void web_lock(int on) { web_js_lock(on); }
void web_copy(const char *text) { web_js_copy(text); }

const char *web_pasted(void)
{
  static char *text;
  free(text);
  return text = web_js_pasted();
}

int web_audio_open(int rate, int channels)
{
  return web_js_audio_open(rate, channels);
}

void web_audio_close(int stream) { web_js_audio_close(stream); }

void web_audio_write(int stream, const int16_t *samples, int frames)
{
  if (frames > 0) web_js_audio_write(stream, samples, frames);
}

int web_audio_avail(int stream) { return web_js_audio_avail(stream); }
int web_audio_delay(int stream) { return web_js_audio_delay(stream); }
void web_audio_pause(int stream, int on) { web_js_audio_pause(stream, on); }
void web_audio_flush(int stream) { web_js_audio_flush(stream); }

int web_name(const char *name, int size) { return web_js_name(name, size); }

int web_do(int what, int ref, int name, const WebValue *args, int count, WebValue *result)
{
  return web_js_do(what, ref, name, args, count, result);
}

int web_define(const char *source, int size, const char *kinds, int count, int32_t *length, int run)
{
  return web_js_define(source, size, kinds, count, length, run);
}

void web_drop(int ref) { web_js_drop(ref); }
void web_closed(int run) { web_js_closed(run); }

void web_glyph(const char *text, double size, int weight, double offset, WebGlyph *glyph)
{
  web_js_glyph(text, size, weight, offset, glyph);
}

void web_open(const char *url) { web_js_open(url); }
void web_save(const char *name, const void *data, int size) { web_js_save(name, data, size); }
void web_pick(int folder, const char *types) { web_js_pick(folder, types); }
int web_picked(char *path, int size) { return web_js_picked(path, size); }
int web_folder(const char *path) { return web_js_folder(path); }
int web_later(const char *path, int on) { return web_js_later(path, on); }
int web_loading(const char *path) { return web_js_loading(path); }

int web_fetch(const char *method, const char *url, const char *headers,
	      const void *body, int size, int timeout)
{
  return web_js_fetch(method, url, headers, body, size, timeout);
}

int web_fetched(int request, WebResponse *r)
{
  return web_js_fetched(request, r);
}

void web_fetch_end(int request) { web_js_fetch_end(request); }

int web_worker(const char *code, int size) { return web_js_worker(code, size); }
int web_isworker(void) { return web_js_isworker(); }
void web_worker_end(int worker) { web_js_worker_end(worker); }
int web_worker_file(int worker, const char *path) { return web_js_worker_file(worker, path); }
void web_send(int worker, const void *data, int size) { web_js_send(worker, data, size); }
void web_sleep(double ms) { web_js_sleep(ms); }

const char *web_receive(int worker, int *size)
{
  static char *data;
  free(data);
  return data = web_js_receive(worker, size);
}

/* -- Main loop ------------------------------------------------------------ */

/* Push the error message with a traceback of thread L1. */
static const char *web_traceback(lua_State *L, lua_State *L1)
{
  if (!lua_isstring(L1, -1) && luaL_callmeta(L1, -1, "__tostring"))
    lua_replace(L1, -2);
  luaL_traceback(L, L1, lua_isstring(L1, -1) ? lua_tostring(L1, -1) :
		 lua_pushfstring(L1, "(error object is a %s value)",
				 luaL_typename(L1, -1)), 0);
  return lua_tostring(L, -1);
}

/* An error in a callback from the event loop. The VM calls exit() afterwards.
** This abandons the C stack, but there may still be other callbacks.
*/
static int web_panic(lua_State *L)
{
  web_js_error(web_traceback(L, L));
  luaJIT_suspend(L);
  return 0;
}

/* Run the app until it waits for the next frame. Returns 0 at the end. */
EMSCRIPTEN_KEEPALIVE int web_step(void)
{
  int status;
  web.running = 1;
  status = lua_resume(web.co, 0);
  web.running = 0;
  if (status > LUA_YIELD)
    web_js_error(web_traceback(web.L, web.co));
  return status == LUA_YIELD;
}

/* Get a traceback after the program has crashed, if that's still possible. */
EMSCRIPTEN_KEEPALIVE const char *web_crash(const char *msg)
{
  luaL_traceback(web.L, web.co, msg, 0);
  return lua_tostring(web.L, -1);
}

/* Wait for the next frame without returning to web_step().
** Returns 1 if the browser cannot do this. Returns 2 in a callback from the
** event loop, because only a single C stack can be suspended.
*/
int web_wait(void)
{
  int res;
  if (!web.running || web.suspended) return 2;
  luaJIT_suspend(web.L);
  web.suspended = 1;
  res = web_js_wait();
  web.suspended = 0;
  luaJIT_unsuspend(web.L);
  return res;
}

/* The program is in a coroutine, so that it can wait for the next frame. It
** should not notice: libraries look for the main thread.
*/
static const char web_main[] =
  "local main, running, isyieldable = coroutine.running(), coroutine.running, coroutine.isyieldable\n"
  "function coroutine.running()\n"
  "  local co = running()\n"
  "  if co ~= main then return co end\n"
  "end\n"
  "function coroutine.isyieldable() return running() ~= main and isyieldable() end\n";

/* Load the web module and main.lua. */
static int web_load(lua_State *L)
{
  lua_getglobal(L, "package");
  lua_pushliteral(L, "./?.lua;./?/init.lua");
  lua_setfield(L, -2, "path");
  lua_pushliteral(L, "");
  lua_setfield(L, -2, "cpath");
  lua_getfield(L, -1, "preload");
  luaL_register(L, NULL, web_modules);
  lua_getglobal(L, "require");
  lua_pushliteral(L, "web");
  lua_call(L, 1, 0);  /* This remembers the coroutine. */
  if (luaL_loadbuffer(L, web_main, sizeof(web_main) - 1, "=coroutine")) lua_error(L);
  lua_call(L, 0, 0);  /* From here on, only that module knows of it. */
  if (luaL_loadfile(L, web_js_isworker() ? "/worker.lua" : "main.lua")) lua_error(L);
  return 1;
}

int main(void)
{
  lua_State *L = web.L = luaL_newstate();
  if (!L || chdir("/app") || setenv("HOME", "/data", 1) || setenv("PWD", "/app", 1)) return 1;
  lua_atpanic(L, web_panic);
  luaL_openlibs(L);
  web.co = lua_newthread(L);
  luaL_ref(L, LUA_REGISTRYINDEX);
  lua_pushcfunction(web.co, web_load);
  if (lua_pcall(web.co, 0, 1, 0))
    web_js_error(web_traceback(L, web.co));
  else
    web_js_start();
  return 0;  /* The runtime stays alive. */
}
