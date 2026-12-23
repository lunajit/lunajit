/*
** C declaration parser.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
**
** The parser itself is written in Lua, see ../cparse/cparse.lua.
*/

#define lj_cparse_c
#define LUA_CORE

#include "lauxlib.h"

#include "lj_obj.h"

#if LJ_HASFFI

#include "lj_gc.h"
#include "lj_err.h"
#include "lj_tab.h"
#include "lj_state.h"
#include "lj_frame.h"
#include "lj_ctype.h"
#include "lj_cparse.h"
#include "lj_private.h"
#include "lj_vm.h"

/* -- Primitives for the parser ------------------------------------------- */

/* Info and size words are passed as signed 32 bit numbers. A missing element
** has the ID 0. The primitives run on the private thread, but must not leave it
** behind in cts->L. This is up to lj_cparse().
*/
#define ARGU(n)		((uint32_t)numberVint(L->base+(n)))
#define RESU(x)		setintV(L->top++, (int32_t)(x))

/* Changes of the C type table which matter for the cache. */
#define CPCHANGE_NEW	1	/* Parsing the same again gives another type. */
#define CPCHANGE_OLD	2	/* A name or a type got another meaning. */

/* get(id): get info, size and sibling. */
static int cparse_get(lua_State *L)
{
  CType *ct = ctype_get(ctype_cts(L), ARGU(0));
  RESU(ct->info);
  RESU(ct->size);
  RESU(ct->sib);
  return 3;
}

/* set(id, info, size): complete a type or lay out a field. */
static int cparse_set(lua_State *L)
{
  CTState *cts = ctype_cts(L);
  CType *ct = ctype_get(cts, ARGU(0));
  cts->change |= CPCHANGE_OLD;
  ct->info = ARGU(1);
  ct->size = ARGU(2);
  return 0;
}

/* setsib(id, sib): set the sibling. */
static int cparse_setsib(lua_State *L)
{
  CTState *cts = ctype_cts(L);
  cts->change |= CPCHANGE_NEW;
  ctype_get(cts, ARGU(0))->sib = (CTypeID1)ARGU(1);
  return 0;
}

/* name(id): get the name of an element which has one. */
static int cparse_name(lua_State *L)
{
  GCstr *s = gco2str(gcref(ctype_get(ctype_cts(L), ARGU(0))->name));
  if (isdead(G(L), obj2gco(s))) flipwhite(obj2gco(s));
  setstrV(L, L->top++, s);
  return 1;
}

/* new(info, size [, name]): create an element. */
static int cparse_new(lua_State *L)
{
  CTState *cts = ctype_cts(L);
  CType *ct;
  CTypeID id = lj_ctype_new(cts, &ct);
  cts->change |= CPCHANGE_NEW;
  ct->info = ARGU(0);
  ct->size = ARGU(1);
  if (L->base+2 < L->top && tvisstr(L->base+2))
    ctype_setname(ct, strV(L->base+2));
  RESU(id);
  return 1;
}

/* intern(info, size): find or create a type. */
static int cparse_intern(lua_State *L)
{
  RESU(lj_ctype_intern(ctype_cts(L), ARGU(0), ARGU(1)));
  return 1;
}

/* addname(id, name, hidden): name an element and make it visible. */
static int cparse_addname(lua_State *L)
{
  CTState *cts = ctype_cts(L);
  CTypeID id = ARGU(0);
  CType *ct = ctype_get(cts, id);
  cts->change |= CPCHANGE_OLD;
  cts->kwhidden = tvistrue(L->base+2);
  ctype_setname(ct, strV(L->base+1));
  lj_ctype_addname(cts, ct, id);
  return 0;
}

/* Namespaces for lookup(). */
#define CPNS_DEFAULT \
  ((1u<<CT_TYPEDEF)|(1u<<CT_FUNC)|(1u<<CT_EXTERN)|(1u<<CT_CONSTVAL))
#define CPNS_STRUCT	((1u<<CT_STRUCT)|(1u<<CT_ENUM))

/* lookup(name, tags): get ID and info for a name or a struct/union/enum tag. */
static int cparse_lookup(lua_State *L)
{
  CType *ct;
  RESU(lj_ctype_getname(ctype_cts(L), &ct, strV(L->base),
			tvistrue(L->base+1) ? CPNS_STRUCT : CPNS_DEFAULT));
  RESU(ct->info);
  return 2;
}

/* info(id): get info and size of a type with merged attributes. */
static int cparse_info(lua_State *L)
{
  CTSize sz;
  CTInfo info = lj_ctype_info(ctype_cts(L), ARGU(0), &sz);
  RESU(info);
  RESU(sz);
  return 2;
}

/* getfield(id, name): get the field of a struct or 0. */
static int cparse_getfield(lua_State *L)
{
  CTState *cts = ctype_cts(L);
  CTSize ofs;
  CType *ct = lj_ctype_getfield(cts, ctype_get(cts, ARGU(0)), strV(L->base+1),
				&ofs);
  RESU(ct ? ctype_typeid(cts, ct) : 0);
  return 1;
}

/* repr(id): get the type as a string. */
static int cparse_repr(lua_State *L)
{
  ctype_cts(L);
  setstrV(L, L->top++, lj_ctype_repr(L, ARGU(0), NULL));
  return 1;
}

/* typeparam(cd): get the type which a cdata parameter stands for. */
static int cparse_typeparam(lua_State *L)
{
  GCcdata *cd = cdataV(L->base);
  RESU(cd->ctypeid == CTID_CTYPEID ? *(CTypeID *)cdataptr(cd) : cd->ctypeid);
  return 1;
}

/* Push the arguments for the chunk of the parser. */
void lj_cparse_open(lua_State *L)
{
  static const lua_CFunction prim[] = {
    lj_private_throw, cparse_get, cparse_set, cparse_setsib, cparse_name,
    cparse_new, cparse_intern, cparse_addname, cparse_lookup, cparse_info,
    cparse_getfield, cparse_repr, cparse_typeparam
  };
  MSize i;
  lj_private_lib_base(L);
  lj_private_lib_string(L);
  lj_private_lib_bit(L);
  for (i = 0; i < sizeof(prim)/sizeof(prim[0]); i++)
    lua_pushcfunction(L, prim[i]);
  RESU(CTSIZE_PTR);
  RESU(sizeof(long));
  RESU(sizeof(long double));
  RESU(CTF_UCHAR);
}

/* -- Cache for single types ---------------------------------------------- */

/* Most programs use few different strings, but they use them all the time. The
** strings are weak, see lj_ctype_clearcache().
*/

/* Get the set of entries for a string. */
static LJ_AINLINE CTCache *cparse_cacheset(CTState *cts, GCstr *s)
{
  return &cts->cache[(s->sid & (CTCACHE_SETS-1)) * CTCACHE_WAYS];
}

/* Add a string at the front of its set. */
static void cparse_cacheadd(CTState *cts, GCstr *s, CTypeID id)
{
  CTCache *cc = cparse_cacheset(cts, s);
  memmove(cc+1, cc, (CTCACHE_WAYS-1)*sizeof(CTCache));
  /* NOBARRIER: The cache is weak. */
  setgcref(cc->str, obj2gco(s));
  cc->id = id;
}

/* -- Interface to the parser --------------------------------------------- */

/* State for one parse. */
typedef struct CPState {
  CTState *cts;		/* C type state. */
  GCstr *src;		/* Source of the declarations or the type. */
  TValue *param;	/* First C type parameter or NULL. */
  int multi;		/* Multiple declarations or a single type. */
  CTypeID id;		/* Resulting C type ID of a single type. */
  GCSize threshold;	/* Saved GC threshold. */
} CPState;

/* Create an array of the C type parameters. */
static GCtab *cparse_param(lua_State *L, TValue *o, MSize n)
{
  GCtab *t = lj_tab_new(L, n+1, 0);
  TValue *tv = tvref(t->array)+1;
  for ( ; o < L->top; o++, tv++) {
    /* NOBARRIER: The table is new (marked white). */
    if (tvisnumber(o)) setintV(tv, numberVint(o)); else copyTV(L, tv, o);
  }
  return t;
}

/* Protected callback for the parser. */
static TValue *cpcparse(lua_State *L, lua_CFunction dummy, void *ud)
{
  CPState *cp = (CPState *)ud;
  CTState *cts = cp->cts;
  MSize nparam = cp->param ? (MSize)(L->top - cp->param) : 0;
  lua_State *L1 = lj_private_start(L, PRIVATE_CPARSE);
  TValue *base = L1->top;
  int status;
  UNUSED(dummy);
  cframe_errfunc(L->cframe) = -1;  /* Inherit error function. */
  setstrV(L1, L1->top++, cp->src);
  setboolV(L1->top, cp->multi); L1->top++;
  setboolV(L1->top, cts->kwhidden); L1->top++;
  setintV(L1->top++, (int32_t)nparam);
  if (nparam) {
    GCtab *t = cparse_param(L, cp->param, nparam);
    settabV(L1, L1->top++, t);
  }
  status = lj_private_resume(L, L1, base);
  cts->L = L;
  G(L)->gc.threshold = cp->threshold;
  cp->threshold = LJ_MAX_MEM;
  if (status == LUA_OK) {
    if (!cp->multi) cp->id = (CTypeID)numberVint(L1->top-1);
    lj_private_finish(L1, PRIVATE_CPARSE);
  } else if (status == LUA_ERRSYNTAX) {
    copyTV(L, L->top, L1->top-1);
    incr_top(L);
    lj_private_finish(L1, PRIVATE_CPARSE);
    /* An error handler still sees the new types. */
    if (tvisstr(L->top-1))
      lj_err_callermsg(L, strVdata(L->top-1));
    L->top--;
    lj_err_argtype(L, numberVint(L->top), "type parameter");
  } else if (status == LUA_ERRRUN) {
    if (cts->top >= CTID_MAX)
      lj_err_msg(L, LJ_ERR_TABOV);
    lj_err_stkov(L);  /* Too many nested declarations. */
  } else {
    lj_err_mem(L);
  }
  return NULL;
}

/* Parse C declarations (multi) or a single abstract type. Returns its ID. */
CTypeID lj_cparse(lua_State *L, GCstr *src, TValue *param, int multi)
{
  global_State *g = G(L);
  CTState *cts = ctype_cts(L);
  GCobj *priv = lj_private_current(g);
  CTypeID top = cts->top;
  CTypeID1 hash[CTHASH_SIZE];
  CPState cp;
  int cached = !multi && !(param && param < L->top);
  int errcode;
  if (cached) {
    CTCache *cc = cparse_cacheset(cts, src), *cce = cc + CTCACHE_WAYS;
    for ( ; cc < cce; cc++)
      if (gcref(cc->str) == obj2gco(src))
	return cc->id;
  }
  cp.cts = cts;
  cp.src = src;
  cp.param = param;
  cp.multi = multi;
  cp.id = 0;
  memcpy(hash, cts->hash, sizeof(hash));
  cts->change = 0;
  /* Prevent GC steps. A finalizer must not see or add types meanwhile. */
  cp.threshold = g->gc.threshold;
  g->gc.threshold = LJ_MAX_MEM;
  errcode = lj_vm_cpcall(L, NULL, &cp, cpcparse);
  if (errcode) {
    if (cp.threshold != LJ_MAX_MEM) g->gc.threshold = cp.threshold;
    lj_private_unwind(g, priv);
    cts->L = L;
    cts->top = top;  /* Drop all new types. */
    memcpy(cts->hash, hash, sizeof(hash));
    lj_ctype_clearcache(cts, 1);
    lj_err_throw(L, errcode);  /* Propagate errors. */
  }
  if ((cts->change & CPCHANGE_OLD))
    lj_ctype_clearcache(cts, 1);
  else if (cached && !cts->change)
    cparse_cacheadd(cts, src, cp.id);
  return cp.id;
}

#endif
