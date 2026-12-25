// C data management.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/gc.h"
#include "core/obj.h"
#include "ffi/ctype.h"
#include "vm/dispatch.h"

#if LJ_HASFFI

// Get C data pointer.
static LJ_AINLINE void *cdata_getptr(void *p, CTSize sz) {
	if (LJ_64 && sz == 4) { // Support 32 bit pointers on 64 bit targets.
		return ((void *)(uintptr_t)*(uint32_t *)p);
	} else {
		lj_assertX(sz == CTSIZE_PTR, "bad pointer size %d", sz);
		return *(void **)p;
	}
}

// Set C data pointer.
static LJ_AINLINE void cdata_setptr(void *p, CTSize sz, const void *v) {
	if (LJ_64 && sz == 4) { // Support 32 bit pointers on 64 bit targets.
		*(uint32_t *)p = (uint32_t)(uintptr_t)v;
	} else {
		lj_assertX(sz == CTSIZE_PTR, "bad pointer size %d", sz);
		*(void **)p = (void *)v;
	}
}

// Allocate fixed-size C data object.
static LJ_AINLINE GCcdata *lj_cdata_new(CTState *cts, CTypeID id, CTSize sz) {
	GCcdata *cd;
#ifdef LUA_USE_ASSERT
	CType *ct = ctype_raw(cts, id);
	lj_assertCTS((ctype_hassize(ct->info) ? ct->size : CTSIZE_PTR) == sz,
		"inconsistent size of fixed-size cdata alloc");
#endif
	cd = (GCcdata *)lj_mem_newgco(cts->L, sizeof(GCcdata) + sz);
	cd->gct = ~LJ_TCDATA;
	cd->ctypeid = ctype_check(cts, id);
	return cd;
}

// Variant which works without a valid CTState.
static LJ_AINLINE GCcdata *lj_cdata_new_(lua_State *L, CTypeID id, CTSize sz) {
	GCcdata *cd = (GCcdata *)lj_mem_newgco(L, sizeof(GCcdata) + sz);
	cd->gct = ~LJ_TCDATA;
	cd->ctypeid = id;
	return cd;
}

LJ_FUNC GCcdata *lj_cdata_newref(CTState *cts, const void *pp, CTypeID id);
LJ_FUNC GCcdata *lj_cdata_newv(lua_State *L, CTypeID id, CTSize sz, CTSize align);
LJ_FUNC GCcdata *lj_cdata_newx(CTState *cts, CTypeID id, CTSize sz, CTInfo info);

LJ_FUNC void lj_cdata_free(global_State *g, GCcdata *cd);
LJ_FUNC void lj_cdata_setfin(lua_State *L, GCcdata *cd, GCobj *obj, uint32_t it);

// Kinds of cdata, seen as a value.
enum {
	CDV_OBJ, // Not a value: compared by identity.
	CDV_NUM, // Number, exactly represented by a double.
	CDV_INT, // 64 bit integer without an exact double.
	CDV_PTR, // Pointer or function.
	CDV_VEC  // Vector.
};

// Value of a cdata object.
typedef struct CDataValue {
	TValue tv;        // Number, bits, address or hash of the contents.
	CTypeID id;       // Raw type of vector. Otherwise the same for equals.
	CTSize size;      // Size of vector.
	const uint8_t *p; // Contents of vector.
} CDataValue;

// Kinds of cached accesses. The numbers can be stored, too, if they are not
// constant. ORDER CDA
enum {
	CDA_F64,
	CDA_F32,
	CDA_I8,
	CDA_U8,
	CDA_I16,
	CDA_U16,
	CDA_I32,
	CDA_U32,
	CDA_BOOL,
	CDA_REF,   // Create a reference to a struct or an array.
	CDA_COPY4, // Copy enums.
	CDA_COPY8, // Copy pointers and 64 bit integers.
	CDA_META,  // No field: look at the metatable of the C type.
	CDA_CONST = 0x10
};

// Kind of a number, or CDA_META if it has none.
static LJ_AINLINE uint32_t cdata_numkind(const CType *ct) {
	if (!ctype_isnum(ct->info) || (ct->info & CTF_BOOL))
		return CDA_META;
	if ((ct->info & CTF_FP))
		return ct->size == 8 ? CDA_F64 : ct->size == 4 ? CDA_F32 : CDA_META;
	return ct->size <= 4 ? CDA_I8 + 2 * lj_fls(ct->size) + ((ct->info & CTF_UNSIGNED) != 0)
	                     : CDA_META;
}

static LJ_AINLINE uint64_t cdata_accesstag(GCcdata *cd, const GCstr *name) {
	return ((uint64_t)(uintptr_t)name << 16) | cd->ctypeid;
}

static LJ_AINLINE CTAccess *cdata_access(CTState *cts, GCcdata *cd, const GCstr *name) {
	uint32_t h = cd->ctypeid * 7 + (name ? name->sid : 0);
	return &cts->access[h & (CTACCESS_SIZE - 1)];
}

// Only valid if access to cdata has not been changed and no hook sees calls.
static LJ_AINLINE int cdata_isfast(global_State *g) {
	GCtab *mt = tabref(*basemt_it(g, LJ_TCDATA));
	return mt && (mt->nomm & NOMM_CDATA) && !(g->dispatchmode & DISPMODE_SEESCALLS);
}

// Address which the offset of an access is relative to.
static LJ_AINLINE uint8_t *cdata_accessbase(const CTAccess *a, GCcdata *cd) {
	uint8_t *p = (uint8_t *)cdataptr(cd);
	if (a->deref) {
		p = *(uint8_t **)p;
		if (LJ_UNLIKELY(a->deref > 1))
			p = *(uint8_t **)p;
	}
	return p;
}

// Load a number. Returns 0 for all other kinds.
static LJ_AINLINE int cdata_loadnum(TValue *o, uint32_t kind, const uint8_t *p) {
	switch (kind & ~(uint32_t)CDA_CONST) {
	case CDA_F64: o->n = *(const double *)p; return 1;
	case CDA_F32: o->n = (double)*(const float *)p; return 1;
	case CDA_I8: o->n = (double)*(const int8_t *)p; return 1;
	case CDA_U8: o->n = (double)*p; return 1;
	case CDA_I16: o->n = (double)*(const int16_t *)p; return 1;
	case CDA_U16: o->n = (double)*(const uint16_t *)p; return 1;
	case CDA_I32: o->n = (double)*(const int32_t *)p; return 1;
	case CDA_U32: o->n = (double)*(const uint32_t *)p; return 1;
	default: return 0;
	}
}

// Store a number. Returns 0 for constants and all other kinds.
static LJ_AINLINE int cdata_storenum(uint32_t kind, uint8_t *p, double n) {
	switch (kind) {
	case CDA_F64: *(double *)p = n; return 1;
	case CDA_F32: *(float *)p = (float)n; return 1;
	case CDA_I8:
	case CDA_U8: *p = (uint8_t)lj_num2i64(n); return 1;
	case CDA_I16:
	case CDA_U16: *(uint16_t *)p = (uint16_t)lj_num2i64(n); return 1;
	case CDA_I32:
	case CDA_U32: *(uint32_t *)p = (uint32_t)lj_num2i64(n); return 1;
	default: return 0;
	}
}

LJ_FUNC int lj_cdata_value(global_State *g, GCcdata *cd, CDataValue *v);
LJ_FUNC cTValue *lj_cdata_key(lua_State *L, cTValue *key, TValue *tmp);

LJ_FUNC CType *lj_cdata_index(CTState *cts, GCcdata *cd, cTValue *key, uint8_t **pp, CTInfo *qual);
LJ_FUNC int lj_cdata_get(CTState *cts, CType *s, TValue *o, uint8_t *sp);
LJ_FUNC void lj_cdata_set(CTState *cts, CType *d, uint8_t *dp, TValue *o, CTInfo qual);
LJ_FUNCA int lj_cdata_checkfast(global_State *g);
LJ_FUNCA int lj_cdata_tget(lua_State *L, TValue *res, cTValue *o, cTValue *key);
LJ_FUNCA int lj_cdata_tset(lua_State *L, cTValue *o, cTValue *key, cTValue *val);

#endif
