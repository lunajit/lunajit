// lj — interned strings.

#pragma once

#include "value.h"

// The interned string for these bytes, created if needed.
Value newStr(const char *s, uint32_t len);

// newStr for NUL-terminated text.
Value str(const char *s);
