// lj — metamethods and indexing.

#pragma once

#include "value.h"

// Order must match MM_NAMES in meta.c; MM_ADD..MM_POW line up with ADD..POW.
enum { MM_INDEX, MM_NEWINDEX, MM_CALL, MM_EQ, MM_LT, MM_LE, MM_LEN,
       MM_CONCAT, MM_UNM, MM_TOSTRING, MM_ADD };
#define NMM 17

extern Value mmName[NMM + 1];   // the extra slot holds the string "string"

void initMeta(void);

Value getmeta(Value v, int mm);
Value tableIndex(Value t, Value k);
void newindex(Value t, Value k, Value v);
Value metaBin(int mm, Value x, Value y, const char *what);
Value call1(Value fn, Value a, Value b);   // call with 2 args, 1 result
