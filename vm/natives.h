// lj — native functions exposed to Lua.

#pragma once

#include "value.h"

// The table of C primitives handed to the stdlib chunk.  Nothing is installed
// into _G here; src/stdlib/init.lua decides what becomes public.
Value openLibs(void);

// Turns source into bytecode through the embedded compiler (bytecode input
// passes through).  On failure returns NIL and sets *err.
Value toBytecode(Value src, Value name, Value *err);

// The type() name machinery, shared with the interpreter's folded `type(v)`
// paths (TYPEEQ and CALLG1), which must not pay an out-of-line call: `type`'s
// row spent most of its native time in that call once the dispatch around it
// was fused.
//
// vm/libs.c owns both tables.  `ljTypeStrs` is the seven interned names, filled
// and rooted by openLibs (the intern table is weak, so they must be GC roots);
// `ljObjTypeName` holds the same seven Values copied per object kind, so a
// type() of an object is one load after its kind byte.  Only openLibs writes
// either array.
extern Value ljTypeStrs[7];
extern Value ljObjTypeName[O_CDV + 1];

// The registered type() native itself.  A folded call site may answer
// `type(v)` with ljTypeName only when the global it resolved is exactly this
// function: a rebound or wrapped `type` must still be called, because it may be
// a Lua function or a different native.
extern NativeFn ljTypeNativeFn;

// The name type() returns for v.  Object kinds index the per-kind table
// directly; a number, nil or a boolean has no kind byte to read.  Nothing here
// allocates or can fail, so it is valid anywhere the native call is.
static inline Value ljTypeName(Value v) {
    if (isObj(v)) return ljObjTypeName[((GCHead *)asObj(v))->kind];
    if (isNum(v)) return ljTypeStrs[1];
    if (v == NIL) return ljTypeStrs[0];
    return ljTypeStrs[2];   // TRUE and FALSE are the only remaining values
}
