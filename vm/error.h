// lj — error handling: errors unwind to the innermost pcall, or end the
// process when none is active.

#pragma once

#include <setjmp.h>

#include "value.h"

extern jmp_buf *errJmp;
extern Value errValue;

// The chain of interpreted frames currently on the C stack, innermost first,
// which an uncaught error walks for its traceback.
typedef struct ErrFrame {
    struct ErrFrame *prev;
    Closure *cl;
    // The instruction being executed, as a code pointer: keeping it in the form
    // the interpreter already has avoids arithmetic at every op.
    const uint8_t *ip;
} ErrFrame;

extern ErrFrame *errTop;

__attribute__((noreturn)) void throwValue(Value v);
__attribute__((noreturn)) void fail(const char *msg);
