// Tagged values.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/ref.h"

// Tagged value. The layout is the same for all targets.
typedef LJ_ALIGN(8) union TValue {
	uint64_t u64; // Number or tagged pointer.
	lua_Number n; // Number. Overlaps the tag.
	int64_t it64;
	struct {
		int32_t i;
		uint32_t it; // Internal object tag.
	};
	int64_t ftsz; // Frame type and size of previous frame, or PC.
	struct {
		uint32_t lo;
		uint32_t hi;
	} u32; // Halves of a number.
} TValue;

typedef const TValue cTValue;

// Internal object tags.
//
// Internal tags overlap the MSW of a number object (must be a double).
// Interpreted as a double these are special NaNs. The FPU only generates
// one type of NaN (0xfff8_0000_0000_0000).
//
// The upper 13 bits must be 1 (0xfff8...) for a special NaN. The next
// 4 bits hold the internal tag. The lowest 47 bits either hold a pointer
// or all bits set to 1 for primitive types.
//
//                     ------MSW------.------LSW------
// primitive types    |1..1|itype|1..................1|
// GC objects         |1..1|itype|-------GCRef--------|
// lightuserdata      |1..1|itype|seg|------ofs-------|  (64 bit platforms)
// lightuserdata      |1..1|itype|0..0|---- void * ---|  (32 bit platforms)
// number              ------------double-------------
//
// ORDER LJ_T
// Primitive types nil/false/true must be first, lightuserdata next.
// GC objects are at the end, table/userdata must be lowest.
#define LJ_TNIL     (~0u)
#define LJ_TFALSE   (~1u)
#define LJ_TTRUE    (~2u)
#define LJ_TLIGHTUD (~3u)
#define LJ_TSTR     (~4u)
#define LJ_TUPVAL   (~5u)
#define LJ_TTHREAD  (~6u)
#define LJ_TPROTO   (~7u)
#define LJ_TFUNC    (~8u)
#define LJ_TTRACE   (~9u)
#define LJ_TCDATA   (~10u)
#define LJ_TTAB     (~11u)
#define LJ_TUDATA   (~12u)
// The type of numbers in some places. The tag of a double is below this.
#define LJ_TNUMX (~13u)

#define LJ_TISNUM      LJ_TNUMX
#define LJ_TISTRUECOND LJ_TFALSE
#define LJ_TISPRI      LJ_TTRUE
#define LJ_TISGCV      (LJ_TSTR + 1)
#define LJ_TISTABUD    LJ_TTAB

// More external tags for internal objects.
#define LUA_TPROTO (LUA_TTHREAD + 1)
#define LUA_TCDATA (LUA_TTHREAD + 2)

// Type marker for slot holding a traversal index. Must be lightuserdata.
#define LJ_KEYINDEX 0xfffe7fffu

#define LJ_GCVMASK (((uint64_t)1 << 47) - 1)

// To stay within 47 bits, lightuserdata is segmented on 64 bit targets.
#define LJ_LIGHTUD_BITS_SEG 8
#define LJ_LIGHTUD_BITS_LO  (47 - LJ_LIGHTUD_BITS_SEG)

static LJ_AINLINE TValue *tvref(MRef r) { return mref(r, TValue); }

// -- Type checks --------------------------------------------------------------

static LJ_AINLINE uint32_t itype(cTValue *o) { return (uint32_t)(o->it64 >> 47); }

static LJ_AINLINE bool tvisnil(cTValue *o) { return o->it64 == -1; }

static LJ_AINLINE bool tvisfalse(cTValue *o) { return itype(o) == LJ_TFALSE; }

static LJ_AINLINE bool tvistrue(cTValue *o) { return itype(o) == LJ_TTRUE; }

static LJ_AINLINE bool tvisbool(cTValue *o) { return tvisfalse(o) || tvistrue(o); }

static LJ_AINLINE bool tvislightud(cTValue *o) { return itype(o) == LJ_TLIGHTUD; }

static LJ_AINLINE bool tvisstr(cTValue *o) { return itype(o) == LJ_TSTR; }

static LJ_AINLINE bool tvisfunc(cTValue *o) { return itype(o) == LJ_TFUNC; }

static LJ_AINLINE bool tvisthread(cTValue *o) { return itype(o) == LJ_TTHREAD; }

static LJ_AINLINE bool tvisproto(cTValue *o) { return itype(o) == LJ_TPROTO; }

static LJ_AINLINE bool tviscdata(cTValue *o) { return itype(o) == LJ_TCDATA; }

static LJ_AINLINE bool tvistab(cTValue *o) { return itype(o) == LJ_TTAB; }

static LJ_AINLINE bool tvisudata(cTValue *o) { return itype(o) == LJ_TUDATA; }

static LJ_AINLINE bool tvisnum(cTValue *o) { return itype(o) < LJ_TISNUM; }

static LJ_AINLINE bool tvistruecond(cTValue *o) { return itype(o) < LJ_TISTRUECOND; }

static LJ_AINLINE bool tvispri(cTValue *o) { return itype(o) >= LJ_TISPRI; }

// Table or userdata. Must not be a number.
static LJ_AINLINE bool tvistabud(cTValue *o) { return itype(o) <= LJ_TISTABUD; }

static LJ_AINLINE bool tvisgcv(cTValue *o) {
	return (itype(o) - LJ_TISGCV) > (LJ_TNUMX - LJ_TISGCV);
}

static LJ_AINLINE bool tvisnan(cTValue *o) { return o->n != o->n; }

static LJ_AINLINE bool tvismzero(cTValue *o) // -0.
{
	return o->u64 == U64x(80000000, 00000000);
}

// Index for lj_obj_itypename and the metatables of the base types.
static LJ_AINLINE uint32_t itypemap(cTValue *o) { return tvisnum(o) ? ~LJ_TNUMX : ~itype(o); }

// -- Values without a reference to an object ----------------------------------

static LJ_AINLINE lua_Number numV(cTValue *o) {
	lj_assertX(tvisnum(o), "number expected");
	return o->n;
}

static LJ_AINLINE uint32_t boolV(cTValue *o) {
	lj_assertX(tvisbool(o), "boolean expected");
	return LJ_TFALSE - itype(o);
}

static LJ_AINLINE void setnilV(TValue *o) { o->it64 = -1; }

static LJ_AINLINE void setpriV(TValue *o, uint32_t it) {
	o->it64 = (int64_t)~((uint64_t)~it << 47);
}

// X must be 0 or 1.
static LJ_AINLINE void setboolV(TValue *o, uint32_t x) {
	o->it64 = (int64_t)~((uint64_t)(x + 1) << 47);
}

static LJ_AINLINE void setnumV(TValue *o, lua_Number n) { o->n = n; }

static LJ_AINLINE void setintV(TValue *o, int32_t i) { o->n = (lua_Number)i; }

static LJ_AINLINE void setnanV(TValue *o) { o->u64 = U64x(fff80000, 00000000); }

static LJ_AINLINE void setpinfV(TValue *o) { o->u64 = U64x(7ff00000, 00000000); }

static LJ_AINLINE void setminfV(TValue *o) { o->u64 = U64x(fff00000, 00000000); }

static LJ_AINLINE void setrawlightudV(TValue *o, void *p) {
	o->u64 = u64ptr(p) | ((uint64_t)LJ_TLIGHTUD << 47);
}
