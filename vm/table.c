/*
 * table.c — Lua table implementation.
 *
 * Array part: stores integer keys [1..n] in a flat array. Grows by doubling.
 * Hash part: open-addressing with linear probing. Grows at 75% load.
 *
 * All memory is bump-allocated (never freed).
 */
#include "table.h"
#include "string.h"
#include "alloc.h"

#include <string.h>
#include <math.h>

#define INITIAL_ARRAY_CAP 8
#define INITIAL_HASH_CAP  8

/* --- Helpers --- */

/* Check if a number value is a positive integer in array range */
static inline bool is_array_key(LjValue key, uint32_t *out_idx) {
    if (!lj_is_number(key)) return false;
    double n = lj_as_number(key);
    if (n < 1.0 || n > (double)0x7FFFFFFF) return false;
    uint32_t i = (uint32_t)n;
    if ((double)i != n) return false;  /* not an integer */
    *out_idx = i;
    return true;
}

/* Hash a value for the hash part */
static uint32_t hash_value(LjValue v) {
    if (lj_is_string(v)) {
        return lj_as_string(v)->hash;
    }
    /* For other types, use the bits directly */
    uint32_t h = (uint32_t)(v ^ (v >> 32));
    h ^= h >> 16;
    h *= 0x45d9f3b;
    h ^= h >> 16;
    return h;
}

/* --- Creation --- */

LjTable *lj_tab_new(void) {
    LjTable *t = (LjTable *)lj_alloc(sizeof(LjTable));
    t->array = NULL;
    t->array_cap = 0;
    t->array_len = 0;
    t->hash = NULL;
    t->hash_cap = 0;
    t->hash_count = 0;
    t->metatable = NULL;
    return t;
}

/* --- Array part --- */

static void array_grow(LjTable *t, uint32_t needed) {
    uint32_t new_cap = t->array_cap ? t->array_cap : INITIAL_ARRAY_CAP;
    while (new_cap < needed) new_cap *= 2;

    LjValue *new_arr = (LjValue *)lj_alloc(new_cap * sizeof(LjValue));
    /* Copy existing */
    if (t->array) {
        memcpy(new_arr, t->array, t->array_cap * sizeof(LjValue));
    }
    /* Initialize new slots to nil */
    for (uint32_t i = t->array_cap; i < new_cap; i++) {
        new_arr[i] = lj_nil();
    }
    t->array = new_arr;
    t->array_cap = new_cap;
    /* old array is leaked — bump allocator */
}

static LjValue array_get(LjTable *t, uint32_t idx) {
    /* idx is 1-based */
    if (idx < 1 || idx > t->array_cap) return lj_nil();
    return t->array[idx - 1];
}

static void array_set(LjTable *t, uint32_t idx, LjValue val) {
    if (idx > t->array_cap) {
        array_grow(t, idx);
    }
    t->array[idx - 1] = val;
    /* Update array_len: track highest non-nil consecutive index */
    if (!lj_is_nil(val)) {
        if (idx > t->array_len) t->array_len = idx;
    } else if (idx == t->array_len) {
        /* Shrink array_len to the highest non-nil */
        while (t->array_len > 0 && lj_is_nil(t->array[t->array_len - 1])) {
            t->array_len--;
        }
    }
}

/* --- Hash part --- */

static void hash_grow(LjTable *t) {
    uint32_t old_cap = t->hash_cap;
    LjTableEntry *old_hash = t->hash;

    uint32_t new_cap = old_cap ? old_cap * 2 : INITIAL_HASH_CAP;
    LjTableEntry *new_hash = (LjTableEntry *)lj_alloc(new_cap * sizeof(LjTableEntry));
    for (uint32_t i = 0; i < new_cap; i++) {
        new_hash[i].key = lj_nil();
        new_hash[i].value = lj_nil();
    }

    /* Rehash */
    if (old_hash) {
        uint32_t mask = new_cap - 1;
        for (uint32_t i = 0; i < old_cap; i++) {
            if (!lj_is_nil(old_hash[i].key)) {
                uint32_t idx = hash_value(old_hash[i].key) & mask;
                while (!lj_is_nil(new_hash[idx].key)) {
                    idx = (idx + 1) & mask;
                }
                new_hash[idx] = old_hash[i];
            }
        }
    }

    t->hash = new_hash;
    t->hash_cap = new_cap;
    /* old_hash leaked — bump allocator */
}

static LjValue hash_get(LjTable *t, LjValue key) {
    if (!t->hash || t->hash_cap == 0) return lj_nil();

    uint32_t mask = t->hash_cap - 1;
    uint32_t idx = hash_value(key) & mask;

    for (;;) {
        LjTableEntry *e = &t->hash[idx];
        if (lj_is_nil(e->key)) return lj_nil();
        if (lj_equal(e->key, key)) return e->value;
        idx = (idx + 1) & mask;
    }
}

static void hash_set(LjTable *t, LjValue key, LjValue val) {
    /* Grow if needed */
    if (t->hash_count * 4 >= t->hash_cap * 3) {
        hash_grow(t);
    }
    if (!t->hash) hash_grow(t);

    uint32_t mask = t->hash_cap - 1;
    uint32_t idx = hash_value(key) & mask;

    for (;;) {
        LjTableEntry *e = &t->hash[idx];
        if (lj_is_nil(e->key)) {
            /* Insert new entry */
            if (lj_is_nil(val)) return;  /* don't insert nil values */
            e->key = key;
            e->value = val;
            t->hash_count++;
            return;
        }
        if (lj_equal(e->key, key)) {
            /* Update existing */
            e->value = val;
            /* Note: we don't compact on nil — it stays as a tombstone-like entry.
             * This is fine for the bootstrap VM. */
            return;
        }
        idx = (idx + 1) & mask;
    }
}

/* --- Public API --- */

LjValue lj_tab_rawget(LjTable *t, LjValue key) {
    uint32_t arr_idx;
    if (is_array_key(key, &arr_idx)) {
        LjValue v = array_get(t, arr_idx);
        if (!lj_is_nil(v)) return v;
    }
    return hash_get(t, key);
}

LjValue lj_tab_rawget_str(LjTable *t, LjString *key) {
    return hash_get(t, lj_string(key));
}

LjValue lj_tab_get(LjTable *t, LjValue key) {
    LjValue v = lj_tab_rawget(t, key);
    if (!lj_is_nil(v)) return v;

    /* Follow __index chain */
    LjTable *mt = t->metatable;
    if (!mt) return lj_nil();

    static LjString *index_key = NULL;
    if (!index_key) index_key = lj_str_intern_cstr("__index");

    LjValue idx = lj_tab_rawget_str(mt, index_key);
    if (lj_is_nil(idx)) return lj_nil();

    if (lj_is_table(idx)) {
        /* __index is a table: look up recursively */
        return lj_tab_get(lj_as_table(idx), key);
    }
    /* __index could be a function — we handle that in the VM dispatch
     * since it needs to call a function. For our bootstrap compiler,
     * only table __index is used. */
    return lj_nil();
}

LjValue lj_tab_get_str(LjTable *t, LjString *key) {
    return lj_tab_get(t, lj_string(key));
}

void lj_tab_set(LjTable *t, LjValue key, LjValue value) {
    uint32_t arr_idx;
    if (is_array_key(key, &arr_idx)) {
        array_set(t, arr_idx, value);
        return;
    }
    hash_set(t, key, value);
}

void lj_tab_set_str(LjTable *t, LjString *key, LjValue value) {
    hash_set(t, lj_string(key), value);
}

uint32_t lj_tab_len(LjTable *t) {
    return t->array_len;
}

bool lj_tab_next(LjTable *t, LjValue key, LjValue *out_key, LjValue *out_val) {
    /* If key is nil, start from the beginning */
    if (lj_is_nil(key)) {
        /* First: check array part */
        for (uint32_t i = 0; i < t->array_cap; i++) {
            if (!lj_is_nil(t->array[i])) {
                *out_key = lj_number((double)(i + 1));
                *out_val = t->array[i];
                return true;
            }
        }
        /* Then: hash part */
        if (t->hash) {
            for (uint32_t i = 0; i < t->hash_cap; i++) {
                if (!lj_is_nil(t->hash[i].key)) {
                    *out_key = t->hash[i].key;
                    *out_val = t->hash[i].value;
                    return true;
                }
            }
        }
        return false;
    }

    /* Find current position and advance */
    uint32_t arr_idx;
    if (is_array_key(key, &arr_idx) && arr_idx <= t->array_cap) {
        /* Currently in array part — try next array slot */
        for (uint32_t i = arr_idx; i < t->array_cap; i++) {
            if (!lj_is_nil(t->array[i])) {
                *out_key = lj_number((double)(i + 1));
                *out_val = t->array[i];
                return true;
            }
        }
        /* Fall through to hash part */
        if (t->hash) {
            for (uint32_t i = 0; i < t->hash_cap; i++) {
                if (!lj_is_nil(t->hash[i].key)) {
                    *out_key = t->hash[i].key;
                    *out_val = t->hash[i].value;
                    return true;
                }
            }
        }
        return false;
    }

    /* Currently in hash part — find current slot and advance */
    if (t->hash) {
        uint32_t mask = t->hash_cap - 1;
        uint32_t idx = hash_value(key) & mask;

        /* Find the current entry */
        while (!lj_is_nil(t->hash[idx].key)) {
            if (lj_equal(t->hash[idx].key, key)) {
                /* Found current — advance to next non-nil */
                for (uint32_t i = idx + 1; i < t->hash_cap; i++) {
                    if (!lj_is_nil(t->hash[i].key)) {
                        *out_key = t->hash[i].key;
                        *out_val = t->hash[i].value;
                        return true;
                    }
                }
                return false;
            }
            idx = (idx + 1) & mask;
        }
    }

    return false;
}
