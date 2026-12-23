// String scanning.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

// Options for accepted/returned formats.
#define STRSCAN_OPT_TONUM 0x02 // Always convert to double.
#define STRSCAN_OPT_IMAG  0x04
#define STRSCAN_OPT_LL    0x08

// Returned format.
typedef enum {
	STRSCAN_ERROR,
	STRSCAN_NUM,
	STRSCAN_IMAG,
	STRSCAN_INT,
	STRSCAN_I64,
	STRSCAN_U64,
} StrScanFmt;

LJ_FUNC StrScanFmt lj_strscan_scan(const uint8_t *p, MSize len, TValue *o, uint32_t opt);
LJ_FUNC int lj_strscan_num(GCstr *str, TValue *o);

// Check for number or convert string to number in-place (!).
static LJ_AINLINE int lj_strscan_numberobj(TValue *o) {
	return tvisnum(o) || (tvisstr(o) && lj_strscan_num(strV(o), o));
}
