// lj — interned strings.
//
// Every string in the system is unique, so `a == b` on Values is string
// equality and table keys need no special casing.  The intern table holds a
// root reference on every string, so strings are effectively immortal.

#pragma once

#include "value.h"

// Returns the interned string for these bytes, creating it if needed.
Value newStr(const char *s, uint32_t len);

// newStr for NUL-terminated text.
Value str(const char *s);
