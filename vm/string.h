/*
 * string.h — Interned strings for lj VM.
 *
 * All strings are interned: equal byte sequences share the same pointer.
 * This means string equality is pointer comparison (fast).
 * Strings are immutable and bump-allocated (never freed).
 */
#ifndef LJ_STRING_H
#define LJ_STRING_H

#include <stddef.h>
#include <stdint.h>
#include <stdbool.h>

typedef struct LjString {
    uint32_t hash;     /* cached hash value */
    uint32_t len;      /* length in bytes (excludes null terminator) */
    char     data[];   /* null-terminated string data (flexible array member) */
} LjString;

/* Initialize the string intern table. Call once at startup. */
void lj_str_init(void);

/* Intern a string. Returns the canonical pointer for this byte sequence. */
LjString *lj_str_intern(const char *data, size_t len);

/* Convenience: intern a C string (null-terminated). */
LjString *lj_str_intern_cstr(const char *cstr);

/* String equality (pointer comparison due to interning). */
static inline bool lj_str_equal(LjString *a, LjString *b) {
    return a == b;
}

/* Access the string data. */
static inline const char *lj_str_data(LjString *s) {
    return s->data;
}

static inline uint32_t lj_str_len(LjString *s) {
    return s->len;
}

#endif /* LJ_STRING_H */
