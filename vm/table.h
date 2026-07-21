/*
 * table.h — Lua table (array + hash map) for lj VM.
 *
 * Tables have two parts:
 *   - Array part: for integer keys 1..n (dense, fast)
 *   - Hash part: for all other keys (open-addressing, linear probe)
 *
 * Supports a metatable pointer for __index chain lookup.
 */
#ifndef LJ_TABLE_H
#define LJ_TABLE_H

#include "value.h"
#include <stdint.h>

/* A single key-value pair in the hash part */
typedef struct {
    LjValue key;    /* TAG_NIL means empty slot */
    LjValue value;
} LjTableEntry;

typedef struct LjTable {
    /* Array part */
    LjValue  *array;      /* array[0] = key 1, array[1] = key 2, etc. */
    uint32_t  array_cap;  /* allocated capacity */
    uint32_t  array_len;  /* highest set integer index (the # operator result) */

    /* Hash part */
    LjTableEntry *hash;
    uint32_t      hash_cap;   /* power of 2 */
    uint32_t      hash_count; /* number of occupied slots */

    /* Metatable (NULL if none) */
    struct LjTable *metatable;
} LjTable;

/* Create a new empty table. */
LjTable *lj_tab_new(void);

/* Get a value by LjValue key. Returns TAG_NIL if not found.
 * Does NOT follow __index — use lj_tab_get_meta for that. */
LjValue lj_tab_rawget(LjTable *t, LjValue key);

/* Get with __index metatable chain. */
LjValue lj_tab_get(LjTable *t, LjValue key);

/* Get by interned string key (common fast path). */
LjValue lj_tab_get_str(LjTable *t, LjString *key);

/* Raw get by string (no metatable). */
LjValue lj_tab_rawget_str(LjTable *t, LjString *key);

/* Set a value by LjValue key. Key must not be nil or NaN. */
void lj_tab_set(LjTable *t, LjValue key, LjValue value);

/* Set by interned string key (common fast path). */
void lj_tab_set_str(LjTable *t, LjString *key, LjValue value);

/* Get the "length" of the table (# operator): highest integer key n
 * such that t[n] ~= nil, using the array part. */
uint32_t lj_tab_len(LjTable *t);

/* Next key-value pair after `key` (for pairs() iteration).
 * If key is nil, returns the first pair.
 * Returns true if a pair was found, false if end of table.
 * On success, *out_key and *out_val are set. */
bool lj_tab_next(LjTable *t, LjValue key, LjValue *out_key, LjValue *out_val);

#endif /* LJ_TABLE_H */
