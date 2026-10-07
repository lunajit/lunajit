// lj — error handling.
//
// Errors unwind to the innermost pcall; with none active they end the
// process.

#pragma once

#include <setjmp.h>

#include "value.h"

extern jmp_buf *errJmp;
extern Value errValue;

// The chain of interpreted frames currently on the C stack, innermost
// first. run() pushes one per frame and keeps its `pc` current, so an
// uncaught error can print a traceback with source positions. A caught
// error (pcall) restores the head it captured before the call.
typedef struct ErrFrame {
    struct ErrFrame *prev;
    Closure *cl;
    // The instruction being executed, as a code pointer.  This is a per-op
    // store -- the traceback's position comes from it -- so it is kept as the
    // pointer the interpreter already has rather than the op *index* the
    // traceback wants: converting costs arithmetic at every op, and the
    // conversion is only needed when an uncaught error actually prints.
    const uint8_t *ip;
} ErrFrame;

extern ErrFrame *errTop;

__attribute__((noreturn)) void throwValue(Value v);
__attribute__((noreturn)) void fail(const char *msg);
