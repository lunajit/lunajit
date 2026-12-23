/*
** lde symbol registry.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
**
** Built-in table of the public LuaJIT C API (see lde_api_list.h). The
** table is laid out in strict strcmp order at compile time, so lookups
** are a plain bsearch with no allocation or initialization.
*/

#include "lua.h"
#include "lauxlib.h"
#include "lualib.h"
#include "luajit.h"

#include "lde_api_list.h"
#include "lde_sym.h"

#include <string.h>

/* Sorted by strcmp(name) ascending -- enforced by LDE_SYM_DEBUG. */
static const lde_sym_entry lde_sym_builtin[] = {
#define LDE_SYM_ENTRY_XF(ret, name, params, args) { #name, (void *)(name) },
#define LDE_SYM_ENTRY_XV(ret, name, params, args) { #name, (void *)(name) },
#define LDE_SYM_ENTRY_XE(name) { #name, (void *)(name) },
  LDE_API_ALL(LDE_SYM_ENTRY_XF, LDE_SYM_ENTRY_XV, LDE_SYM_ENTRY_XE)
#undef LDE_SYM_ENTRY_XE
#undef LDE_SYM_ENTRY_XV
#undef LDE_SYM_ENTRY_XF
};

#define LDE_SYM_BUILTIN_COUNT \
  (sizeof(lde_sym_builtin) / sizeof(lde_sym_builtin[0]))

/* Most recently registered table first. */
static lde_sym_table *lde_sym_tables;

/* Binary search a sorted table. */
static void *lde_sym_find(const lde_sym_entry *entries, size_t count,
			  const char *name)
{
  size_t lo = 0, hi = count;
  while (lo < hi) {
    size_t mid = lo + (hi - lo) / 2;
    int cmp = strcmp(name, entries[mid].name);
    if (cmp == 0) return entries[mid].addr;
    if (cmp < 0) {
      hi = mid;
    } else {
      lo = mid + 1;
    }
  }
  return NULL;
}

void *lde_sym(const char *name)
{
  lde_sym_table *t;
  for (t = lde_sym_tables; t; t = t->next) {
    void *p = lde_sym_find(t->entries, t->count, name);
    if (p) return p;
  }
  return lde_sym_find(lde_sym_builtin, LDE_SYM_BUILTIN_COUNT, name);
}

void lde_sym_register(lde_sym_table *table)
{
  table->next = lde_sym_tables;
  lde_sym_tables = table;
}

#if defined(LDE_SYM_DEBUG)
#include <assert.h>

static void lde_sym_check(void) __attribute__((constructor));
static void lde_sym_check(void)
{
  size_t i;
  for (i = 1; i < LDE_SYM_BUILTIN_COUNT; i++)
    assert(strcmp(lde_sym_builtin[i-1].name, lde_sym_builtin[i].name) < 0);
  for (i = 0; i < LDE_SYM_BUILTIN_COUNT; i++)
    assert(lde_sym(lde_sym_builtin[i].name) == lde_sym_builtin[i].addr);
}
#endif
