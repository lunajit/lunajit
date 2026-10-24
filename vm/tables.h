// lj — hash tables.
//
// An array part for dense integer keys 1..alen and an open-addressing hash part
// for everything else.  Keys are compared bitwise, so -0.0 folds into 0.0
// before lookup.  The lookup pieces are static inline: the interpreter's GETTAB
// fast path and next() share them with tables.c.

#pragma once

#include "value.h"

Table *newTable(void);

// A table with room for arraySize array entries and hashSize hash entries, so a
// loop that fills them never reallocates.
Table *newTablePrealloc(uint32_t arraySize, uint32_t hashSize);

// Writes n values into t's array part from index 1.  tabSet is not usable here:
// it refuses to append a nil, so one nil among a literal's fields would push
// that field and every field after it into the hash part.  `src` points at
// R[1]'s value and `stride` reaches R[2], R[3], ...: +1 for the interpreter's
// ascending registers, -1 for the JIT's descending frame slots.
void tabSetListPrefix(Table *t, const Value *src, int n, int stride);

void tabSet(Table *t, Value key, Value v);

// Lua's `#` on a table: the length of the sequence starting at 1.
double tabLen(Table *t);

static inline Value normKey(Value k) { return isNum(k) && asNum(k) == 0 ? num(0) : k; }

// If `k` is a positive integer that fits the array part's indexing, store it
// (1-based) in `out` and return true.
static inline bool arrayKey(Value k, uint32_t *out) {
    if (!isNum(k)) return false;
    double d = asNum(k);
    // Outside the destination range the conversion to uint32_t is undefined.
    if (d < 1 || d > UINT32_MAX) return false;
    uint32_t i = (uint32_t)d;
    if ((double)i != d) return false;
    *out = i;
    return true;
}

static inline uint32_t hashValue(Value k) {
    if (isKind(k, O_STR)) return ((Str *)asObj(k))->hash;
    uint64_t x = k;
    x ^= x >> 33; x *= 0xFF51AFD7ED558CCDULL; x ^= x >> 33;
    return (uint32_t)x;
}

// Returns the slot for `k`: either the one holding it or the first free one.
static inline Slot *findSlot(Slot *slots, uint32_t cap, Value k) {
    uint32_t i = hashValue(k) & (cap - 1);
    while (!isNil(slots[i].key) && slots[i].key != k) i = (i + 1) & (cap - 1);
    return &slots[i];
}

static inline Value tabGet(Table *t, Value k) {
    uint32_t i;
    if (arrayKey(k, &i) && i <= t->alen) {
        Value v = t->arr[i - 1];
        if (!isNil(v)) return v;
    }
    if (!t->cap || isNil(k)) return NIL;
    return findSlot(t->slots, t->cap, normKey(k))->val;
}
