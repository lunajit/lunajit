// lj — error handling.
//
// Errors unwind to the innermost pcall; with none active they end the
// process.

#pragma once

#include <setjmp.h>

#include "value.h"

extern jmp_buf *errJmp;
extern Value errValue;

void throwValue(Value v);
void fail(const char *msg);
