// lj — dispatch of a Lua call to whatever kind of callable it names.

#pragma once

#include "interp.h"
#include "value.h"

// A compiled callee runs its machine code directly, skipping call()'s generic
// dispatch; a bail falls back to the interpreter, as call() does.
int callDispatch(Value fn, Value *args, int nargs, Value *out, int want);
