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
void web_title(const char *title);
void web_cursor(const char *name);	/* CSS name. */
void web_lock(int on);		/* Hide the pointer and only report motion. */
void web_copy(const char *text);	/* Put text on the clipboard. */
/* Text of the last copy() or paste. Valid until the next call. May be NULL. */
const char *web_pasted(void);

/* Audio streams of 16 bit samples, interleaved. They are mixed. The browser
** keeps all of them silent, without losing anything, until the user has clicked
** or pressed a key. While there is sound to play, frames go on in a page which
** is not visible, but fewer of them.
*/
int web_audio_open(int rate, int channels);	/* Returns 0 if it cannot. */
void web_audio_close(int stream);
/* All samples are taken. Later calls to avail() count them. */
void web_audio_write(int stream, const int16_t *samples, int frames);
int web_audio_avail(int stream);	/* Frames to write now, to not run out. */
int web_audio_delay(int stream);	/* Frames written, but not heard yet. */
void web_audio_pause(int stream, int on);
void web_audio_flush(int stream);	/* Drop what was not heard yet. */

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

typedef struct WebGlyph {
  double advance;
  int left, top;	/* From the pen on the baseline, downwards. */
  int width, height;	/* 0 if there is nothing to see. */
  int isColour;		/* Like an emoji. Has 4 bytes per pixel then: blue, green, red, multiplied with alpha. */
  void *pixels;		/* One byte per pixel otherwise. To be freed with free(). */
} WebGlyph;

/* Draw a character, or a few, with the fonts of the system, which a page
** cannot read. The size is that of the letters in pixels, the weight as in
** CSS, and the offset a part of a pixel to the right.
*/
void web_glyph(const char *text, double size, int weight, double offset, WebGlyph *glyph);

/* Open a page in another tab. Needs a click or a key shortly before. */
void web_open(const char *url);

/* Give the user a file: it goes where the browser puts downloads. */
void web_save(const char *name, const void *data, int size);

/* Let the user pick a file or a folder, shortly after a click or a key. It is
** then in /files under its own name, read only, and is read when the program
** does so: a folder may be larger than memory. A browser which cannot pick
** folders lets the user pick several files, which are in a folder then.
** The types are for files, like ".flac,.json", and may be NULL.
*/
void web_pick(int folder, const char *types);
/* Returns -1 while the user picks, 0 if there is nothing, or the length of
** the path. That is only returned once.
*/
int web_picked(char *path, int size);
/* A folder picked in an earlier visit: 0 if it is not there, 1 if it is, and
** 2 if the browser remembers it, but asks the user after the next click.
*/
int web_folder(const char *path);
/* Reading a picked file holds up the page until the disk has answered. After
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
** other than those: /data is empty and not kept. Audio streams work there and
** play on whatever the page does. Returns 0 if the browser cannot do this.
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

typedef struct WebResponse {
  int32_t status;	/* HTTP status. 0 if there was no answer. */
  int32_t size;		/* Of the body, so far. */
  double total;		/* Of the body, or 0 if that's not known. */
  char *body;		/* NULL until all of it is there. */
  char *headers;	/* Lines of "name: value". Or the error. */
} WebResponse;

/* A request. Other sites have to allow it. The headers are lines, too.
** Returns its number for the other functions.
*/
int web_fetch(const char *method, const char *url, const char *headers,
	      const void *body, int size, int timeout);
int web_fetched(int request, WebResponse *r);	/* 0 until it is done. */
void web_fetch_end(int request);  /* Free it, or stop it. */
/* END */

#endif
