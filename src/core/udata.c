// Userdata handling.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#include "core/udata.h"
#include "core/gc.h"
#include "core/obj.h"
#include "vm/err.h"

GCudata *lj_udata_new(lua_State *L, MSize sz, GCtab *env) {
	GCudata *ud = lj_mem_newt(L, sizeof(GCudata) + sz, GCudata);
	global_State *g = G(L);
	newwhite(g, ud); // Not finalized.
	ud->gct = ~LJ_TUDATA;
	ud->udtype = UDTYPE_USERDATA;
	ud->len = sz;
	// NOBARRIER: The GCudata is new (marked white).
	setgcrefnull(ud->metatable);
	setgcref(ud->env, obj2gco(env));
	// Chain to userdata list (after main thread).
	setgcrefr(ud->nextgc, mainthread(g)->nextgc);
	setgcref(mainthread(g)->nextgc, obj2gco(ud));
	return ud;
}

void lj_udata_free(global_State *g, GCudata *ud) { lj_mem_free(g, ud, sizeudata(ud)); }

#if LJ_64
void *lj_lightud_intern(lua_State *L, void *p) {
	global_State *g = G(L);
	uint64_t u = (uint64_t)p;
	uint32_t up = (uint32_t)((u >> LJ_LIGHTUD_BITS_LO) << (LJ_LIGHTUD_BITS_LO - 32));
	uint64_t lo = u & (((uint64_t)1 << LJ_LIGHTUD_BITS_LO) - 1);
	uint32_t *segmap = mref(g->gc.lightudseg, uint32_t);
	MSize segnum = g->gc.lightudnum;
	if (segmap) {
		for (MSize seg = 0; seg <= segnum; seg++)
			if (segmap[seg] == up) // Fast path.
				return (void *)(((uint64_t)seg << LJ_LIGHTUD_BITS_LO) | lo);
		segnum++;
		// Leave last segment unused to avoid clash with ITERN key.
		if (segnum >= (1 << LJ_LIGHTUD_BITS_SEG) - 1)
			lj_err_msg(L, LJ_ERR_BADLU);
	}
	if (!((segnum - 1) & segnum) && segnum != 1) {
		lj_mem_reallocvec(L, segmap, segnum, segnum ? 2 * segnum : 2u, uint32_t);
		setmref(g->gc.lightudseg, segmap);
	}
	g->gc.lightudnum = segnum;
	segmap[segnum] = up;
	return (void *)(((uint64_t)segnum << LJ_LIGHTUD_BITS_LO) | lo);
}
#endif
