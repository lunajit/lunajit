// Garbage collector.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

// Garbage collector states. Order matters.
enum { GCSpause, GCSpropagate, GCSatomic, GCSsweepstring, GCSsweep, GCSfinalize };

// Bitmasks for marked field of GCobj.
#define LJ_GC_WHITE0    0x01
#define LJ_GC_WHITE1    0x02
#define LJ_GC_BLACK     0x04
#define LJ_GC_FINALIZED 0x08
#define LJ_GC_WEAKKEY   0x08
#define LJ_GC_WEAKVAL   0x10
#define LJ_GC_CDATA_FIN 0x10
#define LJ_GC_FIXED     0x20
#define LJ_GC_SFIXED    0x40

#define LJ_GC_WHITES (LJ_GC_WHITE0 | LJ_GC_WHITE1)
#define LJ_GC_COLORS (LJ_GC_WHITES | LJ_GC_BLACK)
#define LJ_GC_WEAK   (LJ_GC_WEAKKEY | LJ_GC_WEAKVAL)

static LJ_AINLINE uint8_t curwhite(const global_State *g) {
	return g->gc.currentwhite & LJ_GC_WHITES;
}

static LJ_AINLINE uint8_t otherwhite(const global_State *g) {
	return g->gc.currentwhite ^ LJ_GC_WHITES;
}

static LJ_AINLINE bool iswhite(const GCobj *o) { return (o->gch.marked & LJ_GC_WHITES) != 0; }

static LJ_AINLINE bool isblack(const GCobj *o) { return (o->gch.marked & LJ_GC_BLACK) != 0; }

static LJ_AINLINE bool isgray(const GCobj *o) {
	return !(o->gch.marked & (LJ_GC_BLACK | LJ_GC_WHITES));
}

static LJ_AINLINE bool tviswhite(cTValue *o) { return tvisgcv(o) && iswhite(gcV(o)); }

static LJ_AINLINE bool isdead(const global_State *g, const GCobj *o) {
	return (o->gch.marked & otherwhite(g) & LJ_GC_WHITES) != 0;
}

#define newwhite(g, x) (obj2gco(x)->gch.marked = curwhite(g))

static LJ_AINLINE void makewhite(const global_State *g, GCobj *o) {
	o->gch.marked = (o->gch.marked & (uint8_t)~LJ_GC_COLORS) | curwhite(g);
}

static LJ_AINLINE void flipwhite(GCobj *o) { o->gch.marked ^= LJ_GC_WHITES; }

static LJ_AINLINE void black2gray(GCobj *o) { o->gch.marked &= (uint8_t)~LJ_GC_BLACK; }

static LJ_AINLINE void markfinalized(GCobj *o) { o->gch.marked |= LJ_GC_FINALIZED; }

// Never collect a string.
static LJ_AINLINE void fixstring(GCstr *s) { s->marked |= LJ_GC_FIXED; }

// Collector.
LJ_FUNC size_t lj_gc_separateudata(global_State *g, int all);
LJ_FUNC void lj_gc_finalize_udata(lua_State *L);
#if LJ_HASFFI
LJ_FUNC void lj_gc_finalize_cdata(lua_State *L);
#else
#define lj_gc_finalize_cdata(L) UNUSED(L)
#endif
LJ_FUNC void lj_gc_freeall(global_State *g);
LJ_FUNCA int lj_gc_step(lua_State *L);
LJ_FUNCA void lj_gc_step_fixtop(lua_State *L);
LJ_FUNC void lj_gc_fullgc(lua_State *L);

// GC check: drive collector forward if the GC threshold has been reached.
static LJ_AINLINE bool lj_gc_needstep(const global_State *g) {
#ifdef LUAJIT_GC_STRESS // Full collection at every check. Only for tests.
	return g->gc.threshold != LJ_MAX_MEM;
#else
	return g->gc.total >= g->gc.threshold;
#endif
}

static LJ_AINLINE void lj_gc_check(lua_State *L) {
	if (LJ_UNLIKELY(lj_gc_needstep(G(L))))
		lj_gc_step(L);
}

static LJ_AINLINE void lj_gc_check_fixtop(lua_State *L) {
	if (LJ_UNLIKELY(lj_gc_needstep(G(L))))
		lj_gc_step_fixtop(L);
}

// Write barriers.
LJ_FUNC void lj_gc_barrierf(global_State *g, GCobj *o, GCobj *v);
LJ_FUNCA void lj_gc_barrieruv(global_State *g, TValue *tv);
LJ_FUNC void lj_gc_closeuv(global_State *g, GCupval *uv);

// Move the GC propagation frontier back for tables (make it gray again).
static LJ_AINLINE void lj_gc_barrierback(global_State *g, GCtab *t) {
	GCobj *o = obj2gco(t);
	lj_assertG(isblack(o) && !isdead(g, o), "bad object states for backward barrier");
	lj_assertG(g->gc.state != GCSfinalize && g->gc.state != GCSpause, "bad GC state");
	black2gray(o);
	setgcrefr(t->gclist, g->gc.grayagain);
	setgcref(g->gc.grayagain, o);
}

// Barriers for stores to a table: of anything, of a TValue and of an object.
static LJ_AINLINE void lj_gc_anybarriert(lua_State *L, GCtab *t) {
	if (LJ_UNLIKELY(isblack(obj2gco(t))))
		lj_gc_barrierback(G(L), t);
}

static LJ_AINLINE void lj_gc_barriert(lua_State *L, GCtab *t, cTValue *tv) {
	if (tviswhite(tv) && isblack(obj2gco(t)))
		lj_gc_barrierback(G(L), t);
}

#define lj_gc_objbarriert(L, t, o) lj_gc_objbarriert_((L), (t), obj2gco(o))
static LJ_AINLINE void lj_gc_objbarriert_(lua_State *L, GCtab *t, const GCobj *o) {
	if (iswhite(o) && isblack(obj2gco(t)))
		lj_gc_barrierback(G(L), t);
}

// Barriers for stores to any other object: of a TValue and of an object.
#define lj_gc_barrier(L, p, tv)   lj_gc_barrier_((L), obj2gco(p), (tv))
#define lj_gc_objbarrier(L, p, o) lj_gc_objbarrier_((L), obj2gco(p), obj2gco(o))

static LJ_AINLINE void lj_gc_barrier_(lua_State *L, GCobj *p, cTValue *tv) {
	if (tviswhite(tv) && isblack(p))
		lj_gc_barrierf(G(L), p, gcV(tv));
}

static LJ_AINLINE void lj_gc_objbarrier_(lua_State *L, GCobj *p, GCobj *o) {
	if (iswhite(o) && isblack(p))
		lj_gc_barrierf(G(L), p, o);
}

// Allocator.
LJ_FUNC void *lj_mem_realloc(lua_State *L, void *p, GCSize osz, GCSize nsz);
LJ_FUNC void *lj_mem_newgco(lua_State *L, GCSize size);
#if LJ_HASFFI
LJ_FUNC void *lj_mem_grow(lua_State *L, void *p, MSize *szp, MSize lim, MSize esz);
#endif

#define lj_mem_new(L, s) lj_mem_realloc(L, NULL, 0, (s))

static LJ_AINLINE void lj_mem_free(global_State *g, void *p, size_t osize) {
	g->gc.total -= (GCSize)osize;
	g->allocf(g->allocd, p, osize, 0);
}

#define lj_mem_newvec(L, n, t) ((t *)lj_mem_new(L, (GCSize)((n) * sizeof(t))))
#define lj_mem_reallocvec(L, p, on, n, t) \
	((p) = (t *)lj_mem_realloc(L, p, (on) * sizeof(t), (GCSize)((n) * sizeof(t))))
#define lj_mem_growvec(L, p, n, m, t) ((p) = (t *)lj_mem_grow(L, (p), &(n), (m), (MSize)sizeof(t)))
#define lj_mem_freevec(g, p, n, t)    lj_mem_free(g, (p), (n) * sizeof(t))

#define lj_mem_newobj(L, t)  ((t *)lj_mem_newgco(L, sizeof(t)))
#define lj_mem_newt(L, s, t) ((t *)lj_mem_new(L, (s)))
#define lj_mem_freet(g, p)   lj_mem_free(g, (p), sizeof(*(p)))
