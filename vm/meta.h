// lj — metamethods and indexing.
//
// Only tables carry metatables; strings share the global `string` table as
// their __index, which is what makes ("x"):upper() work.  Ctypes share one
// metatable providing __call (construction).

#pragma once

#include "value.h"

// Order must match MM_NAMES in meta.c; MM_ADD..MM_POW line up with ADD..POW.
enum { MM_INDEX, MM_NEWINDEX, MM_CALL, MM_EQ, MM_LT, MM_LE, MM_LEN,
       MM_CONCAT, MM_UNM, MM_TOSTRING, MM_ADD };
#define NMM 17

extern Value mmName[NMM + 1];   // the extra slot holds the string "string"

// Fills mmName with the interned metamethod names and roots them.
void initMeta(void);

Value getmeta(Value v, int mm);
Value index(Value t, Value k);
void newindex(Value t, Value k, Value v);
Value metaBin(int mm, Value x, Value y, const char *what);   // binary-op fallback
Value call1(Value fn, Value a, Value b);           // call with 2 args, 1 result
