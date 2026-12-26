/*
** Host functions for web apps. The text between the markers is also used as
** the ffi.cdef for the web module.
*/
#ifndef WEB_H
#define WEB_H

#include <stdint.h>

/* CDEF */
enum {
  WEB_RESIZE, WEB_POINTERDOWN, WEB_POINTERMOVE, WEB_POINTERUP,
  WEB_POINTERCANCEL, WEB_WHEEL, WEB_KEYDOWN, WEB_KEYUP, WEB_FOCUS, WEB_BLUR,
  WEB_SHOW, WEB_HIDE, WEB_POINTERLEAVE, WEB_POINTERMOTION
};
enum { WEB_MOUSE, WEB_TOUCH, WEB_PEN };
enum { WEB_SHIFT = 1, WEB_CTRL = 2, WEB_ALT = 4, WEB_META = 8, WEB_CAPS = 16 };

typedef struct WebEvent {
  int32_t type;		/* WEB_RESIZE ... */
  int32_t device;	/* Pointer: WEB_MOUSE, WEB_TOUCH, WEB_PEN. */
  int32_t id;		/* Pointer: differs for every finger. */
  int32_t button;	/* Pointer: 0 = left, 1 = middle, 2 = right, -1 = none. */
  int32_t buttons;	/* Pointer: bit set of pressed buttons. */
  int32_t mods;		/* WEB_SHIFT ... */
  int32_t repeated;	/* Key: 1 for auto-repeat. */
  float x, y;		/* Position or new size of the canvas in pixels. */
  float dx, dy;		/* Wheel: distance in pixels. Pointer motion: movement. */
  char key[24];		/* Key: physical key, e.g. "KeyA" or "ArrowLeft". */
  char text[24];	/* Key: text or name for the layout, e.g. "a", "Enter". */
} WebEvent;

int web_event(WebEvent *e);	/* Get the next event. Returns 0 if none. */
int web_wait(void);		/* Suspend C code until the next frame. */
double web_now(void);		/* Time in milliseconds. */
int web_width(void);		/* Size of the canvas in pixels. */
int web_height(void);
double web_scale(void);		/* Pixels per CSS pixel. */
/* What web.window, web.new and web.define of the Lua module are made of. */
typedef struct WebValue {
  int32_t type;		/* nil, boolean, number, string, object, function, int64, Lua function. */
  int32_t ref;		/* A boolean, the number of an object, or the address of a string. */
  union { double number; int64_t integer; };	/* Also the size of a string. */
} WebValue;
int web_name(const char *name, int size);
int web_do(int what, int ref, int name, const WebValue *args, int count, WebValue *result);
int web_define(const char *source, int size, const char *kinds, int count, int32_t *length, int run);
void web_drop(int ref);
void web_closed(int run);

/* Reading a file which host.mount() put there holds up the page until the disk has answered. After
** web_later(path, 1) a read fails instead if its data is not there yet, and
** the browser gets that data. web_later(path, 0) ends this and returns 1 if a
** read has failed so: try again when web_loading(path) is 0. The data is only
** kept for a while, so read normally after a few tries. Go through many files
** like this, and with several at once.
*/
int web_later(const char *path, int on);
int web_loading(const char *path);

/* Run Lua code beside the page: in another instance of the app, on a thread of
** its own. It has the modules of the app, but no page, no GPU and no files
** other than those: /data is empty and not kept. Returns 0 if the browser cannot do this.
** Two instances only share what they send. The other side of a worker is 0.
*/
int web_worker(const char *code, int size);
int web_isworker(void);
void web_worker_end(int worker);
/* Let a worker read a file under the same path. Goes before what is sent next. */
int web_worker_file(int worker, const char *path);
void web_send(int worker, const void *data, int size);
/* The next message, until the next call. Without one, size is -1, or -2 if
** the worker has ended.
*/
const char *web_receive(int worker, int *size);
/* In a worker, poll() returns as soon as there is a message. Without one it
** does after this time, or never if it is negative. Holds for one poll().
*/
void web_sleep(double ms);

/* END */

#endif
