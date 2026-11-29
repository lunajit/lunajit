// lj — the call-side trace hooks: function-entry hot counting, the closure /
// upvalue helpers a trace calls, and the recorder natives for them.
#pragma once

#include "lj.h"

// Count one call to a Lua closure; when its proto is hot, start recording a
// function-entry root trace.  Returns true when a recording session started
// (the caller must then dispatch through recDisp).
bool traceHotcall(Closure *cl, int nargs);

// Register the C helpers a trace can call (ctx.helpers) and the extra
// recorder natives (the private `vm` table).
void traceCallHelpers(Table *h);
void traceCallNatives(Table *t);
