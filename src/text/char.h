// Character types.
// Donated to the public domain.

#pragma once

#include "core/def.h"

#define LJ_CHAR_CNTRL  0x01
#define LJ_CHAR_SPACE  0x02
#define LJ_CHAR_PUNCT  0x04
#define LJ_CHAR_DIGIT  0x08
#define LJ_CHAR_XDIGIT 0x10
#define LJ_CHAR_UPPER  0x20
#define LJ_CHAR_LOWER  0x40
#define LJ_CHAR_IDENT  0x80
#define LJ_CHAR_ALPHA  (LJ_CHAR_LOWER | LJ_CHAR_UPPER)
#define LJ_CHAR_ALNUM  (LJ_CHAR_ALPHA | LJ_CHAR_DIGIT)
#define LJ_CHAR_GRAPH  (LJ_CHAR_ALNUM | LJ_CHAR_PUNCT)

LJ_DATA const uint8_t lj_char_bits[257];

// Only pass -1 or 0..255 to these functions. Never pass a signed char!
static LJ_AINLINE uint8_t lj_char_isa(int c, uint32_t t) { return lj_char_bits[c + 1] & t; }

static LJ_AINLINE bool lj_char_iscntrl(int c) { return lj_char_isa(c, LJ_CHAR_CNTRL) != 0; }

static LJ_AINLINE bool lj_char_isspace(int c) { return lj_char_isa(c, LJ_CHAR_SPACE) != 0; }

static LJ_AINLINE bool lj_char_ispunct(int c) { return lj_char_isa(c, LJ_CHAR_PUNCT) != 0; }

static LJ_AINLINE bool lj_char_isdigit(int c) { return lj_char_isa(c, LJ_CHAR_DIGIT) != 0; }

static LJ_AINLINE bool lj_char_isalpha(int c) { return lj_char_isa(c, LJ_CHAR_ALPHA) != 0; }

static LJ_AINLINE bool lj_char_isalnum(int c) { return lj_char_isa(c, LJ_CHAR_ALNUM) != 0; }
