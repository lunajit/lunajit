/*
 * value.h — NaN-boxed value representation for lj VM.
 *
 * All values are 64-bit. Doubles that are NOT NaN are plain numbers.
 * NaN values encode type tags and pointers in the lower 48 bits:
 *
 *   Number:   any f64 that is not a signaling NaN with our tag bits
 *   Nil:      0x7FFC000000000000
 *   Bool:     0x7FFC000000000002 | (value in bit 0... actually separate tags)
 *   String:   0xFFFC000000000000 | pointer
 *   Table:    0xFFFC000100000000 | pointer  (tag bit 32 set)
 *   Closure:  0xFFFC000200000000 | pointer  (tag bits 33 set)
 *   CFunc:    0xFFFC000300000000 | pointer  (tag bits 32+33 set)
 *
 * We use the "quiet NaN" space. IEEE 754 doubles have NaN when:
 *   exponent bits (52..62) are all 1, and fraction bits (0..51) are non-zero.
 *
 * Our scheme: if bits 50..62 are all 1 (0x7FFC prefix), it's a tagged value.
 * This leaves bits 0..49 (50 bits) for payload, which is enough for 48-bit
 * pointers on x86-64 plus 2 tag bits.
 *
 * Simpler approach used here: tag in upper 16 bits of the NaN payload.
 */
#ifndef LJ_VALUE_H
#define LJ_VALUE_H

#include <stdint.h>
#include <stdbool.h>
#include <string.h>

/* Forward declarations */
typedef struct LjString LjString;
typedef struct LjTable  LjTable;
typedef struct LjClosure LjClosure;
typedef struct LjProto  LjProto;

/*
 * NaN-boxing layout:
 *
 * A double is NaN when exponent = 0x7FF and mantissa != 0.
 * We use the sign bit to distinguish pointer types from nil/bool.
 *
 * QNAN = 0x7FFC000000000000 (quiet NaN with our signal bit)
 *
 * Non-pointer values (sign bit = 0):
 *   TAG_NIL   = 0x7FFC000000000000 (QNAN + 0)
 *   TAG_FALSE = 0x7FFC000000000001
 *   TAG_TRUE  = 0x7FFC000000000002
 *
 * Pointer values (sign bit = 1, making it a negative NaN):
 *   SIGN_BIT = 0x8000000000000000
 *   TAG_STR = SIGN_BIT | QNAN | (1 << 47)
 *   TAG_TAB = SIGN_BIT | QNAN | (2 << 47)
 *   TAG_CLS = SIGN_BIT | QNAN | (3 << 47)
 *   TAG_CFN = SIGN_BIT | QNAN | (4 << 47)
 *
 * Pointer stored in bits 0-46 (enough for 47-bit pointers on x86-64,
 * which only uses 48-bit virtual addresses with bit 47 typically 0
 * for userspace).
 */

/* The quiet NaN base: exponent all 1s + quiet bit + signal bit */
#define QNAN      ((uint64_t)0x7FFC000000000000ULL)
#define SIGN_BIT  ((uint64_t)0x8000000000000000ULL)

/* Non-pointer singletons */
#define TAG_NIL     (QNAN)
#define TAG_FALSE   (QNAN | 1)
#define TAG_TRUE    (QNAN | 2)

/* Pointer types (sign bit set + tag in bits 47-49) */
#define TAG_STR     (SIGN_BIT | QNAN | ((uint64_t)1 << 47))
#define TAG_TAB     (SIGN_BIT | QNAN | ((uint64_t)2 << 47))
#define TAG_CLS     (SIGN_BIT | QNAN | ((uint64_t)3 << 47))
#define TAG_CFN     (SIGN_BIT | QNAN | ((uint64_t)4 << 47))

/* Pointer mask: lower 47 bits */
#define PTR_MASK    ((uint64_t)0x00007FFFFFFFFFFFULL)

/* The value type: just a uint64_t */
typedef uint64_t LjValue;

/* A C function callable from Lua */
typedef LjValue (*LjCFunc)(int nargs, LjValue *args);

/* --- Construction --- */

static inline LjValue lj_nil(void) {
    return TAG_NIL;
}

static inline LjValue lj_bool(bool b) {
    return b ? TAG_TRUE : TAG_FALSE;
}

static inline LjValue lj_number(double n) {
    LjValue v;
    memcpy(&v, &n, sizeof(double));
    return v;
}

static inline LjValue lj_string(LjString *s) {
    return TAG_STR | ((uint64_t)(uintptr_t)s & PTR_MASK);
}

static inline LjValue lj_table(LjTable *t) {
    return TAG_TAB | ((uint64_t)(uintptr_t)t & PTR_MASK);
}

static inline LjValue lj_closure(LjClosure *c) {
    return TAG_CLS | ((uint64_t)(uintptr_t)c & PTR_MASK);
}

static inline LjValue lj_cfunc(LjCFunc f) {
    return TAG_CFN | ((uint64_t)(uintptr_t)f & PTR_MASK);
}

/* --- Type checking --- */

static inline bool lj_is_number(LjValue v) {
    return (v & QNAN) != QNAN;
}

static inline bool lj_is_nil(LjValue v) {
    return v == TAG_NIL;
}

static inline bool lj_is_bool(LjValue v) {
    return v == TAG_TRUE || v == TAG_FALSE;
}

static inline bool lj_is_string(LjValue v) {
    return (v & (SIGN_BIT | QNAN | ((uint64_t)7 << 47))) == TAG_STR;
}

static inline bool lj_is_table(LjValue v) {
    return (v & (SIGN_BIT | QNAN | ((uint64_t)7 << 47))) == TAG_TAB;
}

static inline bool lj_is_closure(LjValue v) {
    return (v & (SIGN_BIT | QNAN | ((uint64_t)7 << 47))) == TAG_CLS;
}

static inline bool lj_is_cfunc(LjValue v) {
    return (v & (SIGN_BIT | QNAN | ((uint64_t)7 << 47))) == TAG_CFN;
}

static inline bool lj_is_callable(LjValue v) {
    return lj_is_closure(v) || lj_is_cfunc(v);
}

/* --- Extraction --- */

static inline double lj_as_number(LjValue v) {
    double n;
    memcpy(&n, &v, sizeof(double));
    return n;
}

static inline bool lj_as_bool(LjValue v) {
    return v == TAG_TRUE;
}

static inline LjString *lj_as_string(LjValue v) {
    return (LjString *)(uintptr_t)(v & PTR_MASK);
}

static inline LjTable *lj_as_table(LjValue v) {
    return (LjTable *)(uintptr_t)(v & PTR_MASK);
}

static inline LjClosure *lj_as_closure(LjValue v) {
    return (LjClosure *)(uintptr_t)(v & PTR_MASK);
}

static inline LjCFunc lj_as_cfunc(LjValue v) {
    return (LjCFunc)(uintptr_t)(v & PTR_MASK);
}

/* --- Truthiness (Lua semantics: false and nil are falsy, everything else truthy) --- */

static inline bool lj_truthy(LjValue v) {
    return v != TAG_NIL && v != TAG_FALSE;
}

/* --- Equality (Lua semantics: same type and same value) --- */

static inline bool lj_equal(LjValue a, LjValue b) {
    /* Numbers need special handling for NaN != NaN */
    if (lj_is_number(a) && lj_is_number(b)) {
        return lj_as_number(a) == lj_as_number(b);
    }
    /* For all tagged types, bit equality works (interned strings, same pointer) */
    return a == b;
}

/* --- Type name --- */

static inline const char *lj_typename(LjValue v) {
    if (lj_is_number(v))  return "number";
    if (lj_is_nil(v))     return "nil";
    if (lj_is_bool(v))    return "boolean";
    if (lj_is_string(v))  return "string";
    if (lj_is_table(v))   return "table";
    if (lj_is_closure(v)) return "function";
    if (lj_is_cfunc(v))   return "function";
    return "unknown";
}

#endif /* LJ_VALUE_H */
