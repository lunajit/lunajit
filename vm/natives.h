// lj — native functions exposed to Lua.

#pragma once

#include "value.h"

// Builds the table of C primitives handed to the stdlib chunk.  Nothing is
// installed into _G here; src/stdlib/init.lua decides what becomes public.
Value openLibs(void);

// Turns source into bytecode through the embedded compiler (bytecode input
// passes through).  On failure returns NIL and sets *err.
Value toBytecode(Value src, Value name, Value *err);
