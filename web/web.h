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
/* END */

#endif
