// Helpers the traced fast functions call (src/trace/rec_ff.lua, rec_str.lua).
// The addresses are registered in vm/trace.c's ctx helper table.
#pragma once

#include "lj.h"

// number -> interned string, with the interpreter's exact formatting.
Str *traceNumStr(double x);
// GC object -> interned string, with toStr's "table: 0x..." formatting.
Str *traceObjStr(void *obj);
// String concatenation of already-coerced string pointers.
Str *traceConcat2(Str *a, Str *b);
Str *traceConcat3(Str *a, Str *b, Str *c);
Str *traceConcat4(Str *a, Str *b, Str *c, Str *d);
Str *traceConcat5(Str *a, Str *b, Str *c, Str *d, Str *e);
Str *traceConcat6(Str *a, Str *b, Str *c, Str *d, Str *e, Str *f);
// string.sub's native semantics, exactly (indices already defaulted).
Str *traceStrSub(Str *s, double i, double j);
// string.char over 1..4 already-truncated integer arguments.
Str *traceStrChar1(int a);
Str *traceStrChar2(int a, int b);
Str *traceStrChar3(int a, int b, int c);
Str *traceStrChar4(int a, int b, int c, int d);
// string._find_plain's native fast path: the 1-based match position, or -1.
double traceFindPlain(Str *s, Str *p, int init);
// 64-bit bitwise operators given number operands (op = BIT_BAND..BIT_SAR).
double traceBitOp(int op, double x, double y);
double traceBitNot(double x);
// Lua floor-modulo of two int32 operands with a positive divisor.
int32_t traceModInt(int32_t a, int32_t b);
// getmetatable/setmetatable on a table.
Table *traceGetMeta(Table *t);
void traceSetMeta(Table *t, Table *meta);
void traceSetMetaNil(Table *t);
