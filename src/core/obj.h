// All objects and values of the VM. Every other file includes this one.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// Portions taken verbatim or adapted from the Lua interpreter.
// Copyright (C) 1994-2008 Lua.org, PUC-Rio. See COPYRIGHT.

#pragma once

#include "core/arch.h"
#include "core/def.h"
#include "core/global.h"
#include "core/num.h"
#include "core/object.h"
#include "core/ref.h"
#include "core/value.h"

// -- GC object definition and conversions -------------------------------------

// GC header for generic access to common fields of GC objects.
typedef struct GChead {
	GCHeader;
	uint8_t unused1;
	uint8_t unused2;
	GCRef env;
	GCRef gclist;
	GCRef metatable;
} GChead;

#define SAME_OFFSET(field, type) \
	static_assert(offsetof(GChead, field) == offsetof(type, field), \
		#field " must be at the same offset for all GC objects")
SAME_OFFSET(env, GCfuncL);
SAME_OFFSET(env, GCudata);
SAME_OFFSET(metatable, GCtab);
SAME_OFFSET(metatable, GCudata);
SAME_OFFSET(gclist, lua_State);
SAME_OFFSET(gclist, GCproto);
SAME_OFFSET(gclist, GCfuncL);
SAME_OFFSET(gclist, GCtab);
#undef SAME_OFFSET

union GCobj {
	GChead gch;
	GCstr str;
	GCupval uv;
	lua_State th;
	GCproto pt;
	GCfunc fn;
	GCcdata cd;
	GCtab tab;
	GCudata ud;
};

// Convert any collectable object into a GCobj pointer.
#define obj2gco(v) ((GCobj *)(v))

// Define a function to convert a GCobj pointer into a specific object, a
// function to get this object from a TValue and a function to store it.
#define GCOBJ_ACCESS(gco2x, xV, setxV, type, field, tag) \
	static LJ_AINLINE type *gco2x(GCobj *o) { \
		lj_assertX(o->gch.gct == ~tag, #type " expected"); \
		return &o->field; \
	} \
	static LJ_AINLINE type *xV(cTValue *o) { \
		lj_assertX(itype(o) == tag, #type " expected"); \
		return &gcval(o)->field; \
	} \
	static LJ_AINLINE void setxV(lua_State *L, TValue *o, const type *v) { \
		setgcV(L, o, obj2gco(v), tag); \
	}

static LJ_AINLINE GCobj *gcval(cTValue *o) { return (GCobj *)(uintptr_t)(o->u64 & LJ_GCVMASK); }

static LJ_AINLINE GCobj *gcV(cTValue *o) {
	lj_assertX(tvisgcv(o), "GC object expected");
	return gcval(o);
}

static LJ_AINLINE void checklivetv(lua_State *L, cTValue *o, const char *msg) {
#ifdef LUA_USE_ASSERT
	if (tvisgcv(o)) {
		lj_assertL(~itype(o) == gcval(o)->gch.gct, "mismatch of TValue type %d vs GC type %d",
			~itype(o), gcval(o)->gch.gct);
		// Copy of isdead check from core/gc.h to avoid circular include.
		lj_assertL(!(gcval(o)->gch.marked & (G(L)->gc.currentwhite ^ 3) & 3), msg);
	}
#else
	UNUSED(L);
	UNUSED(o);
	UNUSED(msg);
#endif
}

static LJ_AINLINE void setgcVraw(TValue *o, GCobj *v, uint32_t it) {
	o->u64 = u64ptr(v) | ((uint64_t)it << 47);
}

static LJ_AINLINE void setgcV(lua_State *L, TValue *o, GCobj *v, uint32_t it) {
	setgcVraw(o, v, it);
	checklivetv(L, o, "store to dead GC object");
}

GCOBJ_ACCESS(gco2str, strV, setstrV, GCstr, str, LJ_TSTR)
GCOBJ_ACCESS(gco2th, threadV, setthreadV, lua_State, th, LJ_TTHREAD)
GCOBJ_ACCESS(gco2pt, protoV, setprotoV, GCproto, pt, LJ_TPROTO)
GCOBJ_ACCESS(gco2func, funcV, setfuncV, GCfunc, fn, LJ_TFUNC)
GCOBJ_ACCESS(gco2cd, cdataV, setcdataV, GCcdata, cd, LJ_TCDATA)
GCOBJ_ACCESS(gco2tab, tabV, settabV, GCtab, tab, LJ_TTAB)
GCOBJ_ACCESS(gco2ud, udataV, setudataV, GCudata, ud, LJ_TUDATA)
#undef GCOBJ_ACCESS

static LJ_AINLINE GCupval *gco2uv(GCobj *o) {
	lj_assertX(o->gch.gct == ~LJ_TUPVAL, "GCupval expected");
	return &o->uv;
}

static LJ_AINLINE const char *strVdata(cTValue *o) { return strdata(strV(o)); }

static LJ_AINLINE void *lightudV(global_State *g, cTValue *o) {
	lj_assertG(tvislightud(o), "lightuserdata expected");
#if LJ_64
	uint64_t seg = (o->u64 >> LJ_LIGHTUD_BITS_LO) & ((1 << LJ_LIGHTUD_BITS_SEG) - 1);
	uint64_t lo = o->u64 & (((uint64_t)1 << LJ_LIGHTUD_BITS_LO) - 1);
	if (seg == (1 << LJ_LIGHTUD_BITS_SEG) - 1)
		return NULL;
	lj_assertG(seg <= g->gc.lightudnum, "bad lightuserdata segment %d", (int)seg);
	return (void *)(((uint64_t)mref(g->gc.lightudseg, uint32_t)[seg] << 32) | lo);
#else
	return (void *)(uintptr_t)o->u64;
#endif
}

static LJ_AINLINE void copyTV(lua_State *L, TValue *o1, cTValue *o2) {
	*o1 = *o2;
	checklivetv(L, o1, "copy of dead GC object");
}

static LJ_AINLINE GCstr *proto_chunkname(const GCproto *pt) { return strref(pt->chunkname); }

static LJ_AINLINE GCupval *uvprev(const GCupval *uv) { return &gcref(uv->prev)->uv; }

static LJ_AINLINE GCupval *uvnext(const GCupval *uv) { return &gcref(uv->next)->uv; }

// -- Threads and the current function -----------------------------------------

static LJ_AINLINE lua_State *mainthread(const global_State *g) { return &gcref(g->mainthref)->th; }

static LJ_AINLINE lua_State *vmthread(const global_State *g) { return &gcref(g->vmthref)->th; }

static LJ_AINLINE GCfunc *curr_func(const lua_State *L) { return &gcval(L->base - 2)->fn; }

static LJ_AINLINE bool curr_funcisL(const lua_State *L) { return isluafunc(curr_func(L)); }

static LJ_AINLINE GCproto *curr_proto(const lua_State *L) { return funcproto(curr_func(L)); }

static LJ_AINLINE TValue *curr_topL(const lua_State *L) {
	return L->base + curr_proto(L)->framesize;
}

static LJ_AINLINE TValue *curr_top(const lua_State *L) {
	return curr_funcisL(L) ? curr_topL(L) : L->top;
}

// -- Miscellaneous object handling --------------------------------------------

// Names and maps for internal and external object tags.
LJ_DATA const char *const lj_obj_typename[1 + LUA_TCDATA + 1];
LJ_DATA const char *const lj_obj_itypename[~LJ_TNUMX + 1];

static LJ_AINLINE const char *lj_typename(cTValue *o) { return lj_obj_itypename[itypemap(o)]; }

LJ_FUNC int lj_obj_equal(cTValue *o1, cTValue *o2);
LJ_FUNC const void *lj_obj_ptr(global_State *g, cTValue *o);
