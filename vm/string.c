/*
 * string.c — Interned string implementation.
 *
 * Uses an open-addressing hash table (linear probing) for the intern pool.
 * The table grows by doubling when load factor exceeds 75%.
 * All memory is bump-allocated.
 */
#include "string.h"
#include "alloc.h"

#include <string.h>

/* --- Hash function: FNV-1a --- */

static uint32_t fnv1a(const char *data, size_t len) {
    uint32_t h = 2166136261u;
    for (size_t i = 0; i < len; i++) {
        h ^= (uint8_t)data[i];
        h *= 16777619u;
    }
    return h;
}

/* --- Intern table --- */

#define INITIAL_CAP 4096

typedef struct {
    LjString **entries;
    uint32_t   cap;
    uint32_t   count;
} InternTable;

static InternTable intern_table;

void lj_str_init(void) {
    intern_table.cap = INITIAL_CAP;
    intern_table.count = 0;
    intern_table.entries = (LjString **)lj_alloc(INITIAL_CAP * sizeof(LjString *));
    memset(intern_table.entries, 0, INITIAL_CAP * sizeof(LjString *));
}

static void intern_grow(void) {
    uint32_t old_cap = intern_table.cap;
    LjString **old_entries = intern_table.entries;

    uint32_t new_cap = old_cap * 2;
    LjString **new_entries = (LjString **)lj_alloc(new_cap * sizeof(LjString *));
    memset(new_entries, 0, new_cap * sizeof(LjString *));

    /* Rehash all existing entries */
    for (uint32_t i = 0; i < old_cap; i++) {
        LjString *s = old_entries[i];
        if (s) {
            uint32_t idx = s->hash & (new_cap - 1);
            while (new_entries[idx]) {
                idx = (idx + 1) & (new_cap - 1);
            }
            new_entries[idx] = s;
        }
    }

    intern_table.entries = new_entries;
    intern_table.cap = new_cap;
    /* old_entries is leaked — bump allocator, no free needed */
}

LjString *lj_str_intern(const char *data, size_t len) {
    uint32_t hash = fnv1a(data, len);
    uint32_t mask = intern_table.cap - 1;
    uint32_t idx = hash & mask;

    /* Probe for existing entry */
    while (intern_table.entries[idx]) {
        LjString *s = intern_table.entries[idx];
        if (s->hash == hash && s->len == (uint32_t)len &&
            memcmp(s->data, data, len) == 0) {
            return s;  /* Already interned */
        }
        idx = (idx + 1) & mask;
    }

    /* Not found — allocate and insert */
    if (intern_table.count * 4 >= intern_table.cap * 3) {
        intern_grow();
        /* Re-probe after growth */
        mask = intern_table.cap - 1;
        idx = hash & mask;
        while (intern_table.entries[idx]) {
            idx = (idx + 1) & mask;
        }
    }

    LjString *s = (LjString *)lj_alloc(sizeof(LjString) + len + 1);
    s->hash = hash;
    s->len = (uint32_t)len;
    memcpy(s->data, data, len);
    s->data[len] = '\0';

    intern_table.entries[idx] = s;
    intern_table.count++;

    return s;
}

LjString *lj_str_intern_cstr(const char *cstr) {
    return lj_str_intern(cstr, strlen(cstr));
}
