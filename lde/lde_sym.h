/*
** lde symbol registry.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
**
** The lde-built executable exports exactly one symbol, lde_sym. Modules
** (native C or FFI) use it to find lde's statically linked LuaJIT API and
** other statically linked libraries without the executable exporting
** lua_* symbols (which would interpose on a host liblua on ELF).
*/

#ifndef LDE_SYM_H
#define LDE_SYM_H

#include <stddef.h>

#if defined(_WIN32)
#define LDE_SYM_EXPORT __declspec(dllexport)
#else
#define LDE_SYM_EXPORT __attribute__((visibility("default")))
#endif

typedef struct lde_sym_entry { const char *name; void *addr; } lde_sym_entry;

typedef struct lde_sym_table {
  const lde_sym_entry *entries;	/* Sorted by strcmp(name) ascending. */
  size_t count;
  struct lde_sym_table *next;	/* Owned by registry; caller provides storage. */
} lde_sym_table;

/* Look up a symbol: registered tables first (newest first), then the
** built-in LuaJIT API table. Returns NULL if unknown.
*/
LDE_SYM_EXPORT void *lde_sym(const char *name);

/* Set by the launcher to lde_sym before creating the first lua_State. */
extern void *(*lj_clib_resolver)(const char *name);

/* Register a static table. Call before any lua_State is created.
** Not thread-safe.
*/
LDE_SYM_EXPORT void lde_sym_register(lde_sym_table *table);

#endif
