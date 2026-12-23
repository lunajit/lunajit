// Table handling.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

// Hash constants. Tuned using a brute force search.
#define HASH_BIAS (-0x04c11db7)
#define HASH_ROT1 14
#define HASH_ROT2 5
#define HASH_ROT3 13

// Scramble the bits of numbers and pointers. Must be the same for all targets:
// the order of template tables in bytecode dumps depends on it.
static LJ_AINLINE uint32_t hashrot(uint32_t lo, uint32_t hi) {
	lo ^= hi;
	hi = lj_rol(hi, HASH_ROT1);
	lo -= hi;
	hi = lj_rol(hi, HASH_ROT2);
	hi ^= lo;
	hi -= lj_rol(lo, HASH_ROT3);
	return hi;
}

// Hash values are masked with the table hash mask and used as an index.
static LJ_AINLINE Node *hashmask(const GCtab *t, uint32_t hash) {
	Node *n = noderef(t->node);
	return &n[hash & t->hmask];
}

// String IDs are generated when a string is interned.
static LJ_AINLINE Node *hashstr(const GCtab *t, const GCstr *s) { return hashmask(t, s->sid); }

// +0 and -0 have the same hash.
static LJ_AINLINE Node *hashnum(const GCtab *t, cTValue *o) {
	return hashmask(t, hashrot(o->u32.lo, o->u32.hi << 1));
}

static LJ_AINLINE Node *hashgcV(const GCtab *t, cTValue *o) {
	return hashmask(t, hashrot(o->u32.lo, o->u32.hi));
}

// Number of hash bits for a number of keys.
static LJ_AINLINE uint32_t hsize2hbits(uint32_t s) { return s <= 1 ? s : 1 + lj_fls(s - 1); }

LJ_FUNCA GCtab *lj_tab_new(lua_State *L, uint32_t asize, uint32_t hbits);
LJ_FUNCA GCtab *lj_tab_new_ah(lua_State *L, uint32_t a, uint32_t h);
LJ_FUNCA GCtab *lj_tab_dup(lua_State *L, const GCtab *kt);
LJ_FUNC void lj_tab_clear(GCtab *t);
LJ_FUNC void lj_tab_free(global_State *g, GCtab *t);
LJ_FUNC void lj_tab_resize(lua_State *L, GCtab *t, uint32_t asize, uint32_t hbits);
LJ_FUNCA void lj_tab_reasize(lua_State *L, GCtab *t, uint32_t nasize);

// Caveat: all getters except lj_tab_get() can return NULL!

LJ_FUNCA cTValue *lj_tab_getinth(GCtab *t, int32_t key);
LJ_FUNC cTValue *lj_tab_getstr(GCtab *t, const GCstr *key);
LJ_FUNCA cTValue *lj_tab_get(lua_State *L, GCtab *t, cTValue *key);

// Caveat: all setters require a write barrier for the stored value.

LJ_FUNCA TValue *lj_tab_newkey(lua_State *L, GCtab *t, cTValue *key);
LJ_FUNCA TValue *lj_tab_setinth(lua_State *L, GCtab *t, int32_t key);
LJ_FUNCA TValue *lj_tab_setstr(lua_State *L, GCtab *t, const GCstr *key);
LJ_FUNC TValue *lj_tab_set(lua_State *L, GCtab *t, cTValue *key);

static LJ_AINLINE bool inarray(const GCtab *t, int32_t key) { return (uint32_t)key < t->asize; }

static LJ_AINLINE TValue *arrayslot(const GCtab *t, uint32_t i) { return &tvref(t->array)[i]; }

static LJ_AINLINE cTValue *lj_tab_getint(GCtab *t, int32_t key) {
	return inarray(t, key) ? arrayslot(t, (uint32_t)key) : lj_tab_getinth(t, key);
}

static LJ_AINLINE TValue *lj_tab_setint(lua_State *L, GCtab *t, int32_t key) {
	return inarray(t, key) ? arrayslot(t, (uint32_t)key) : lj_tab_setinth(L, t, key);
}

LJ_FUNC uint32_t lj_tab_keyindex(GCtab *t, cTValue *key);
LJ_FUNCA int lj_tab_next(GCtab *t, cTValue *key, TValue *o);
#if LJ_HASFFI
LJ_FUNC int lj_tab_nextcdata(lua_State *L, GCtab *t, cTValue *key, TValue *o);
#endif
LJ_FUNCA MSize lj_tab_len(GCtab *t);
