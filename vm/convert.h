// lj — value conversions and type checks.

#pragma once

#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>

#include "value.h"

// Numbers, and strings that look like numbers, are usable as numbers.
bool coerce(Value v, double *out);

double toNum(Value v, const char *what);
int64_t toInt(Value v, const char *what);

// Renders `v` into `buf` (must hold 32 bytes) and returns the text; for strings
// it returns the string's own storage and ignores the buffer.
const char *toStr(Value v, char *buf, uint32_t *len);

void writeValue(FILE *f, Value v);

Str *checkStr(Value v, const char *what);
Table *checkTab(Value v, const char *what);
