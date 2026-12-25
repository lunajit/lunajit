// C data management.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include "core/obj.h"

#if LJ_HASFFI

#include "core/gc.h"
#include "core/tab.h"
#include "ffi/cconv.h"
#include "ffi/cdata.h"
#include "ffi/clib.h"
#include "ffi/ctype.h"
#include "vm/err.h"
#include "vm/ff.h"

// -- C data allocation --------------------------------------------------------

// Allocate a new C data object holding a reference to another object.
GCcdata *lj_cdata_newref(CTState *cts, const void *p, CTypeID id) {
	CTypeID refid = lj_ctype_intern(cts, CTINFO_REF(id), CTSIZE_PTR);
	GCcdata *cd = lj_cdata_new(cts, refid, CTSIZE_PTR);
	*(const void **)cdataptr(cd) = p;
	return cd;
}

// Allocate variable-sized or specially aligned C data object.
GCcdata *lj_cdata_newv(lua_State *L, CTypeID id, CTSize sz, CTSize align) {
	MSize extra = sizeof(GCcdataVar) + sizeof(GCcdata) +
	              (align > CT_MEMALIGN ? (1u << align) - (1u << CT_MEMALIGN) : 0);
	char *p = lj_mem_newt(L, extra + sz, char);
	uintptr_t adata = (uintptr_t)p + sizeof(GCcdataVar) + sizeof(GCcdata);
	uintptr_t almask = (1u << align) - 1u;
	GCcdata *cd = (GCcdata *)(((adata + almask) & ~almask) - sizeof(GCcdata));
	lj_assertL((char *)cd - p < 65536, "excessive cdata alignment");
	cdatav(cd)->offset = (uint16_t)((char *)cd - p);
	cdatav(cd)->extra = extra;
	cdatav(cd)->len = sz;
	global_State *g = G(L);
	setgcrefr(cd->nextgc, g->gc.root);
	setgcref(g->gc.root, obj2gco(cd));
	newwhite(g, obj2gco(cd));
	cd->marked |= 0x80;
	cd->gct = ~LJ_TCDATA;
	cd->ctypeid = id;
	return cd;
}

// Allocate arbitrary C data object.
GCcdata *lj_cdata_newx(CTState *cts, CTypeID id, CTSize sz, CTInfo info) {
	if (!(info & CTF_VLA) && ctype_align(info) <= CT_MEMALIGN)
		return lj_cdata_new(cts, id, sz);
	else
		return lj_cdata_newv(cts->L, id, sz, ctype_align(info));
}

// Free a C data object.
void lj_cdata_free(global_State *g, GCcdata *cd) {
	if (LJ_UNLIKELY(cd->marked & LJ_GC_CDATA_FIN)) {
		GCobj *root;
		makewhite(g, obj2gco(cd));
		markfinalized(obj2gco(cd));
		if ((root = gcref(g->gc.mmudata)) != NULL) {
			setgcrefr(cd->nextgc, root->gch.nextgc);
			setgcref(root->gch.nextgc, obj2gco(cd));
			setgcref(g->gc.mmudata, obj2gco(cd));
		} else {
			setgcref(cd->nextgc, obj2gco(cd));
			setgcref(g->gc.mmudata, obj2gco(cd));
		}
	} else if (LJ_LIKELY(!cdataisv(cd))) {
		CType *ct = ctype_raw(ctype_ctsG(g), cd->ctypeid);
		CTSize sz = ctype_hassize(ct->info) ? ct->size : CTSIZE_PTR;
		lj_assertG(ctype_hassize(ct->info) || ctype_isfunc(ct->info) || ctype_isextern(ct->info),
			"free of ctype without a size");
		lj_mem_free(g, cd, sizeof(GCcdata) + sz);
	} else {
		lj_mem_free(g, memcdatav(cd), sizecdatav(cd));
	}
}

void lj_cdata_setfin(lua_State *L, GCcdata *cd, GCobj *obj, uint32_t it) {
	GCtab *t = tabref(G(L)->gcroot[GCROOT_FFI_FIN]);
	if (gcref(t->metatable)) {
		// Add cdata to finalizer table, if still enabled.
		TValue tmp;
		setcdataV(L, &tmp, cd);
		lj_gc_anybarriert(L, t);
		TValue *tv = lj_tab_set(L, t, &tmp);
		if (it == LJ_TNIL) {
			setnilV(tv);
			cd->marked &= ~LJ_GC_CDATA_FIN;
		} else {
			setgcV(L, tv, obj, it);
			cd->marked |= LJ_GC_CDATA_FIN;
		}
	}
}

// -- C data as a value --------------------------------------------------------

// Get the value of a C data object and return its kind. References to values
// are followed. Structs, arrays, complex numbers, booleans and ctype objects
// are not values.
int lj_cdata_value(global_State *g, GCcdata *cd, CDataValue *v) {
	CTState *cts = ctype_ctsG(g);
	CType *ct = ctype_raw(cts, cd->ctypeid);
	uint8_t *p = (uint8_t *)cdataptr(cd);
	int isref = 0;
	if (cd->ctypeid == CTID_CTYPEID)
		return CDV_OBJ;
	if (ctype_isref(ct->info)) {
		p = *(uint8_t **)p;
		ct = ctype_rawchild(cts, ct);
		isref = 1;
	}
	if (ctype_isenum(ct->info))
		ct = ctype_child(cts, ct);
	if (ctype_isnum(ct->info)) {
		if (ct->size > 8 || (ct->info & CTF_BOOL))
			return CDV_OBJ;
		if (ct->size == 8 && !(ct->info & CTF_FP)) {
			uint64_t u;
			memcpy(&u, p, 8);
			v->tv.u64 = u;
			int neg = !(ct->info & CTF_UNSIGNED) && (int64_t)u < 0;
			if (neg)
				u = ~u + 1u;
			if (u && ((u >> lj_ffs64(u)) >> 53)) {
				v->id = neg ? CTID_INT64 : CTID_UINT64;
				return CDV_INT;
			}
			setnumV(&v->tv, neg ? -(lua_Number)u : (lua_Number)u);
		} else {
			lj_cconv_ct_ct(cts, ctype_get(cts, CTID_DOUBLE), ct, (uint8_t *)&v->tv.n, p, 0);
			if (tvisnan(&v->tv))
				setnanV(&v->tv);
		}
		return CDV_NUM;
	} else if (ctype_isptr(ct->info)) {
		v->tv.u64 = (uint64_t)(uintptr_t)cdata_getptr(p, ct->size);
		v->id = CTID_P_VOID;
		return CDV_PTR;
	} else if (ctype_isfunc(ct->info)) {
		v->tv.u64 = (uint64_t)(uintptr_t)(isref ? (void *)p : *(void **)p);
		v->id = CTID_P_VOID;
		return CDV_PTR;
	} else if (ctype_isvector(ct->info)) {
		CTSize i, sz = ct->size;
		uint64_t h = 0;
		v->p = p;
		v->size = sz;
		v->id = ctype_typeid(cts, ct);
		for (i = 0; i < sz; i += 8) {
			uint64_t x = 0;
			memcpy(&x, p + i, sz - i < 8 ? sz - i : 8);
			h = (h ^ x) * U64x(9e3779b9, 7f4a7c15);
			h ^= h >> 32;
		}
		v->tv.u64 = h;
		return CDV_VEC;
	}
	return CDV_OBJ;
}

// Normalize a table key: get the number, if there is one. The value of a
// reference is copied to a new object, since it may change.
cTValue *lj_cdata_key(lua_State *L, cTValue *key, TValue *tmp) {
	CTState *cts = ctype_cts(L);
	CType *ct = ctype_raw(cts, cdataV(key)->ctypeid);
	CDataValue v;
	int kind = lj_cdata_value(G(L), cdataV(key), &v);
	if (kind == CDV_NUM) {
		copyTV(L, tmp, &v.tv);
		return tmp;
	} else if (kind != CDV_OBJ && ctype_isref(ct->info)) {
		CTypeID id = ctype_cid(ct->info);
		void *p = *(void **)cdataptr(cdataV(key));
		GCcdata *cd;
		ct = ctype_raw(cts, id);
		if (ctype_isfunc(ct->info)) {
			cd = lj_cdata_new(cts, id, CTSIZE_PTR);
			*(void **)cdataptr(cd) = p;
		} else {
			cd = lj_cdata_newx(cts, id, ct->size, ct->info);
			memcpy(cdataptr(cd), p, ct->size);
		}
		setcdataV(L, tmp, cd);
		return tmp;
	}
	return key;
}

// -- C data indexing ----------------------------------------------------------

// Index C data by a TValue. Return CType and pointer.
CType *lj_cdata_index(CTState *cts, GCcdata *cd, cTValue *key, uint8_t **pp, CTInfo *qual) {
	uint8_t *p = (uint8_t *)cdataptr(cd);
	CType *ct = ctype_get(cts, cd->ctypeid);
	ptrdiff_t idx;

	// Resolve reference for cdata object.
	if (ctype_isref(ct->info)) {
		lj_assertCTS(ct->size == CTSIZE_PTR, "ref is not pointer-sized");
		p = *(uint8_t **)p;
		ct = ctype_child(cts, ct);
	}

collect_attrib:
	// Skip attributes and collect qualifiers.
	while (ctype_isattrib(ct->info)) {
		if (ctype_attrib(ct->info) == CTA_QUAL)
			*qual |= ct->size;
		ct = ctype_child(cts, ct);
	}
	// Interning rejects refs to refs.
	lj_assertCTS(!ctype_isref(ct->info), "bad ref of ref");

	if (tvisnum(key)) { // Numeric key.
		idx = (ptrdiff_t)lj_num2i64(numV(key));
	integer_key:
		if (ctype_ispointer(ct->info)) {
			CTSize sz = lj_ctype_size(cts, ctype_cid(ct->info)); // Element size.
			if (sz == CTSIZE_INVALID)
				lj_err_caller(cts->L, LJ_ERR_FFI_INVSIZE);
			if (ctype_isptr(ct->info)) {
				p = (uint8_t *)cdata_getptr(p, ct->size);
			} else if ((ct->info & (CTF_VECTOR | CTF_COMPLEX))) {
				if ((ct->info & CTF_COMPLEX))
					idx &= 1;
				*qual |= CTF_CONST; // Valarray elements are constant.
			}
			*pp = p + idx * (int32_t)sz;
			return ct;
		}
	} else if (tviscdata(key)) { // Integer cdata key.
		GCcdata *cdk = cdataV(key);
		CType *ctk = ctype_raw(cts, cdk->ctypeid);
		if (ctype_isenum(ctk->info))
			ctk = ctype_child(cts, ctk);
		if (ctype_isinteger(ctk->info)) {
			lj_cconv_ct_ct(
				cts, ctype_get(cts, CTID_INT_PSZ), ctk, (uint8_t *)&idx, cdataptr(cdk), 0);
			goto integer_key;
		}
	} else if (tvisstr(key)) { // String key.
		GCstr *name = strV(key);
		if (ctype_isstruct(ct->info)) {
			CTSize ofs;
			CType *fct = lj_ctype_getfieldq(cts, ct, name, &ofs, qual);
			if (fct) {
				*pp = p + ofs;
				return fct;
			}
		} else if (ctype_iscomplex(ct->info)) {
			if (name->len == 2) {
				*qual |= CTF_CONST; // Complex fields are constant.
				if (strdata(name)[0] == 'r' && strdata(name)[1] == 'e') {
					*pp = p;
					return ct;
				} else if (strdata(name)[0] == 'i' && strdata(name)[1] == 'm') {
					*pp = p + (ct->size >> 1);
					return ct;
				}
			}
		} else if (cd->ctypeid == CTID_CTYPEID) {
			// Allow indexing a (pointer to) struct constructor to get constants.
			CType *sct = ctype_raw(cts, *(CTypeID *)p);
			if (ctype_isptr(sct->info))
				sct = ctype_rawchild(cts, sct);
			if (ctype_isstruct(sct->info)) {
				CTSize ofs;
				CType *fct = lj_ctype_getfield(cts, sct, name, &ofs);
				if (fct && ctype_isconstval(fct->info))
					return fct;
			}
			ct = sct; // Allow resolving metamethods for constructors, too.
		}
	}
	if (ctype_isptr(ct->info)) { // Automatically perform '->'.
		if (ctype_isstruct(ctype_rawchild(cts, ct)->info)) {
			p = (uint8_t *)cdata_getptr(p, ct->size);
			ct = ctype_child(cts, ct);
			goto collect_attrib;
		}
	}
	*qual |= 1; // Lookup failed.
	return ct;  // But return the resolved raw type.
}

// -- C data getters -----------------------------------------------------------

// Get constant value and convert to TValue.
static void cdata_getconst(CTState *cts, TValue *o, CType *ct) {
	CType *ctt = ctype_child(cts, ct);
	lj_assertCTS(ctype_isinteger(ctt->info) && ctt->size <= 4,
		"only 32 bit const supported"); // NYI
	// Constants are already zero-extended/sign-extended to 32 bits.
	if ((ctt->info & CTF_UNSIGNED) && (int32_t)ct->size < 0)
		setnumV(o, (lua_Number)(uint32_t)ct->size);
	else
		setintV(o, (int32_t)ct->size);
}

// Get C data value and convert to TValue.
int lj_cdata_get(CTState *cts, CType *s, TValue *o, uint8_t *sp) {

	if (ctype_isconstval(s->info)) {
		cdata_getconst(cts, o, s);
		return 0; // No GC step needed.
	} else if (ctype_isbitfield(s->info)) {
		return lj_cconv_tv_bf(cts, s, o, sp);
	}

	// Get child type of pointer/array/field.
	lj_assertCTS(ctype_ispointer(s->info) || ctype_isfield(s->info), "pointer or field expected");
	CTypeID sid = ctype_cid(s->info);
	s = ctype_get(cts, sid);

	// Resolve reference for field.
	if (ctype_isref(s->info)) {
		lj_assertCTS(s->size == CTSIZE_PTR, "ref is not pointer-sized");
		sp = *(uint8_t **)sp;
		sid = ctype_cid(s->info);
		s = ctype_get(cts, sid);
	}

	// Skip attributes.
	while (ctype_isattrib(s->info))
		s = ctype_child(cts, s);

	return lj_cconv_tv_ct(cts, s, sid, o, sp);
}

// -- C data setters -----------------------------------------------------------

// Convert TValue and set C data value.
void lj_cdata_set(CTState *cts, CType *d, uint8_t *dp, TValue *o, CTInfo qual) {
	if (ctype_isconstval(d->info)) {
		goto err_const;
	} else if (ctype_isbitfield(d->info)) {
		if (((d->info | qual) & CTF_CONST))
			goto err_const;
		lj_cconv_bf_tv(cts, d, dp, o);
		return;
	}

	// Get child type of pointer/array/field.
	lj_assertCTS(ctype_ispointer(d->info) || ctype_isfield(d->info), "pointer or field expected");
	d = ctype_child(cts, d);

	// Resolve reference for field.
	if (ctype_isref(d->info)) {
		lj_assertCTS(d->size == CTSIZE_PTR, "ref is not pointer-sized");
		dp = *(uint8_t **)dp;
		d = ctype_child(cts, d);
	}

	// Skip attributes and collect qualifiers.
	for (;;) {
		if (ctype_isattrib(d->info)) {
			if (ctype_attrib(d->info) == CTA_QUAL)
				qual |= d->size;
		} else {
			break;
		}
		d = ctype_child(cts, d);
	}

	lj_assertCTS(ctype_hassize(d->info), "store to ctype without size");
	lj_assertCTS(!ctype_isvoid(d->info), "store to void type");

	if (((d->info | qual) & CTF_CONST)) {
	err_const:
		lj_err_caller(cts->L, LJ_ERR_FFI_WRCONST);
	}

	lj_cconv_ct_tv(cts, d, dp, o, 0);
}

// -- C data access from the interpreter ---------------------------------------

// The builtin metamethod for __index or __newindex is C code, which can be
// run without a call. This must not be noticeable: active hooks, metamethods
// of the C type and everything which may throw an error need a real call.
static cTValue *cdata_isbuiltin(global_State *g, GCtab *mt, MMS mm, int ffid) {
	cTValue *mo = lj_tab_getstr(mt, mmname_str(g, mm));
	return mo && tvisfunc(mo) && funcV(mo)->c.ffid == ffid ? mo : NULL;
}

// Check whether accesses and calls of cdata may use the caches from now on.
int lj_cdata_checkfast(global_State *g) {
	GCtab *mt = tabref(*basemt_it(g, LJ_TCDATA));
	if (LJ_UNLIKELY(g->dispatchmode & DISPMODE_SEESCALLS) || !mt)
		return 0;
	if ((mt->nomm & NOMM_CDATA))
		return 1;
	if (!cdata_isbuiltin(g, mt, MM_index, FF_ffi_meta___index) ||
		!cdata_isbuiltin(g, mt, MM_newindex, FF_ffi_meta___newindex))
		return 0;
	cTValue *mo = cdata_isbuiltin(g, mt, MM_call, FF_ffi_meta___call);
	if (!mo)
		return 0;
	ctype_ctsG(g)->callfn = *mo;
	mt->nomm |= NOMM_CDATA;
	return 1;
}

// Follows lj_cdata_index() and lj_cdata_get(), but only looks at the types.
static int cdata_findaccess(CTState *cts, CTAccess *a, GCcdata *cd, GCstr *name) {
	CType *ct = ctype_get(cts, cd->ctypeid), *s;
	CTInfo qual = 0;
	CTSize ofs;
	a->deref = 0;
	if (cd->ctypeid == CTID_CTYPEID)
		return 0;
	if (ctype_isref(ct->info)) {
		a->deref = 1;
		ct = ctype_child(cts, ct);
	}
	for (;;) {
		while (ctype_isattrib(ct->info)) {
			if (ctype_attrib(ct->info) == CTA_QUAL)
				qual |= ct->size;
			ct = ctype_child(cts, ct);
		}
		if (ctype_isptr(ct->info)) {
			if (ct->size != CTSIZE_PTR)
				return 0;
			a->deref++;
		}
		if (!name) {
			if (!ctype_ispointer(ct->info) || (ct->info & (CTF_VECTOR | CTF_COMPLEX)))
				return 0;
			ofs = lj_ctype_size(cts, ctype_cid(ct->info));
			if (ofs > 0x7fffffff)
				return 0;
			break;
		}
		if (ctype_isstruct(ct->info)) {
			CType *fct;
			if (!ctype_hassize(ct->info) || ct->size == CTSIZE_INVALID)
				return 0;
			fct = lj_ctype_getfieldq(cts, ct, name, &ofs, &qual);
			if (!fct) {
				a->id = (CTypeID1)ctype_typeid(cts, ct);
				a->ofs = 0;
				a->kind = CDA_META;
				return 1;
			}
			ct = fct;
			if (!ctype_isfield(ct->info) || ofs > 0x7fffffff)
				return 0;
			break;
		}
		if (!ctype_isptr(ct->info) || !ctype_isstruct(ctype_rawchild(cts, ct)->info))
			return 0;
		ct = ctype_child(cts, ct);
	}
	a->ofs = (int32_t)ofs;
	CTypeID sid = ctype_cid(ct->info);
	s = ctype_get(cts, sid);
	while (ctype_isattrib(s->info)) {
		if (ctype_attrib(s->info) == CTA_QUAL)
			qual |= s->size;
		s = ctype_child(cts, s);
	}
	qual |= s->info;
	a->id = (CTypeID1)ctype_typeid(cts, s);
	if (ctype_isnum(s->info)) {
		a->kind = (uint8_t)cdata_numkind(s);
		if (a->kind == CDA_META) {
			if (ctype_isbool(s->info) && s->size == 1)
				a->kind = CDA_BOOL;
			else if (ctype_isinteger(s->info) && s->size == 8)
				a->kind = CDA_COPY8;
			else
				return 0;
		}
	} else if (ctype_isrefarray(s->info) || ctype_isstruct(s->info)) {
		a->kind = CDA_REF;
		a->id = (CTypeID1)lj_ctype_intern(cts, CTINFO_REF(sid), CTSIZE_PTR);
	} else if (ctype_isptr(s->info) && !ctype_isref(s->info) && s->size == 8) {
		a->kind = CDA_COPY8;
	} else if ((ctype_isenum(s->info) || (ctype_isptr(s->info) && !ctype_isref(s->info))) &&
			   s->size == 4) {
		a->kind = CDA_COPY4;
	} else {
		return 0;
	}
	if ((qual & CTF_CONST))
		a->kind |= CDA_CONST;
	return 1;
}

// Get the cached access. Returns NULL if a call is needed.
static CTAccess *cdata_getaccess(lua_State *L, GCcdata *cd, GCstr *name) {
	CTState *cts = ctype_cts(L);
	CTAccess *a = cdata_access(cts, cd, name);
	uint64_t tag = cdata_accesstag(cd, name);
	if (LJ_UNLIKELY(a->tag != tag)) {
		CTAccess na;
		if (!cdata_findaccess(cts, &na, cd, name))
			return NULL;
		na.tag = tag;
		*a = na;
	}
	return a;
}

// Index a C library. Only for functions and constants already in the cache.
static int cdata_clib_tget(lua_State *L, TValue *res, GCudata *ud, cTValue *key) {
	global_State *g = G(L);
	GCtab *mt = tabref(ud->metatable);
	if (ud->udtype != UDTYPE_FFI_CLIB || !tvisstr(key) || LJ_UNLIKELY(g->dispatchmode & DISPMODE_SEESCALLS) || !mt)
		return 0;
	if (LJ_UNLIKELY(!(mt->nomm & NOMM_CLIB))) {
		if (!cdata_isbuiltin(g, mt, MM_index, FF_ffi_clib___index))
			return 0;
		mt->nomm |= NOMM_CLIB;
	}
	cTValue *tv = lj_tab_getstr(((CLibrary *)uddata(ud))->cache, strV(key));
	if (!tv || tvisnil(tv) ||
		(tviscdata(tv) && ctype_isextern(ctype_get(ctype_cts(L), cdataV(tv)->ctypeid)->info)))
		return 0;
	copyTV(L, res, tv);
	return 1;
}

// Index C data. Returns 0 if a call is needed, 2 if a GC step is needed.
int lj_cdata_tget(lua_State *L, TValue *res, cTValue *o, cTValue *key) {
	if (tvisudata(o))
		return cdata_clib_tget(L, res, udataV(o), key);
	if (!lj_cdata_checkfast(G(L)) || !(tvisstr(key) || tvisnum(key)))
		return 0;
	GCcdata *cd = cdataV(o), *cdr;
	const CTAccess *a = cdata_getaccess(L, cd, tvisstr(key) ? strV(key) : NULL);
	if (!a)
		return 0;
	uint32_t kind = a->kind & ~(uint32_t)CDA_CONST;
	uint8_t *p = cdata_accessbase(a, cd);
	p += tvisstr(key) ? a->ofs : (ptrdiff_t)lj_num2i64(numV(key)) * a->ofs;
	if (cdata_loadnum(res, kind, p))
		return 1;
	switch (kind) {
	case CDA_BOOL: setboolV(res, *p != 0); return 1;
	case CDA_REF:
		cdr = lj_cdata_new_(L, a->id, CTSIZE_PTR);
		*(void **)cdataptr(cdr) = p;
		break;
	case CDA_COPY4:
		cdr = lj_cdata_new_(L, a->id, 4);
		memcpy(cdataptr(cdr), p, 4);
		break;
	case CDA_COPY8:
		cdr = lj_cdata_new_(L, a->id, 8);
		memcpy(cdataptr(cdr), p, 8);
		break;
	default: {
		cTValue *tv = lj_ctype_meta(ctype_cts(L), a->id, MM_index);
		if (!tv || !tvistab(tv) || !(tv = lj_tab_getstr(tabV(tv), strV(key))) || tvisnil(tv))
			return 0;
		copyTV(L, res, tv);
		return 1;
	}
	}
	setcdataV(L, res, cdr);
	return 2;
}

// Store a number to C data. Returns 0 if a call is needed.
int lj_cdata_tset(lua_State *L, cTValue *o, cTValue *key, cTValue *val) {
	if (!lj_cdata_checkfast(G(L)) || !tvisnum(val) || !(tvisstr(key) || tvisnum(key)))
		return 0;
	GCcdata *cd = cdataV(o);
	const CTAccess *a = cdata_getaccess(L, cd, tvisstr(key) ? strV(key) : NULL);
	if (!a)
		return 0;
	uint8_t *p = cdata_accessbase(a, cd);
	p += tvisstr(key) ? a->ofs : (ptrdiff_t)lj_num2i64(numV(key)) * a->ofs;
	if (cdata_storenum(a->kind, p, val->n))
		return 1;
	if (a->kind == CDA_COPY8) {
		CType *d = ctype_get(ctype_cts(L), a->id);
		if (ctype_isnum(d->info)) {
			*(uint64_t *)p =
				(d->info & CTF_UNSIGNED) ? lj_num2u64(val->n) : (uint64_t)lj_num2i64(val->n);
			return 1;
		}
	}
	return 0;
}

#endif
