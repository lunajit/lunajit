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

// Constant-key field inline cache for the interpreter's GETFIELD/SELF.
//
// One direct-mapped entry per bytecode pc, holding only the hash capacity and
// the slot index the key resolved to.  It stores no GC pointers and needs no
// clearing or write barrier: every lookup revalidates the entry against the
// table it is actually indexing, so a stale entry is a miss, never a wrong
// value.  Anything that can move a slot is caught by that validation:
//   - a rehash changes `cap` (the hash part only ever grows, and only by
//     rehashing), so the capacity check misses;
//   - a delete leaves the slot in place with a nil value, so the value check
//     misses and the lookup falls back to the full path (which may find an
//     __index entry, exactly as if there were no cache);
//   - a different table stored into the same entry fails the key compare
//     unless it really holds this key at that slot -- and then the answer is
//     the one a full lookup returns, because a table cannot hold a key twice.
// Array-part and numeric keys are never cached (the array part is probed first
// by tabGet, and a hash-resident integer key can be shadowed by a later array
// append through tabSetListPrefix).  Tables with a metatable do not use it
// either: __index can answer, and a negative result would have to name the
// table it was about, which is exactly the pointer this cache refuses to hold.
typedef struct {
    const uint8_t *code; // owning proto's bytecode; a pc alone collides across protos
    uint32_t cap;        // table hash capacity the entry was filled for; 0 = empty
    uint32_t slot;       // index into that capacity's slot array
} TabFieldIC;

// LJ_NOIC=1 disables the cache (no lookup, no fill): the bisection knob for
// A/Bing it against the plain getTabFast path.
#define TABFIELD_IC_BITS 12
#define TABFIELD_IC_SIZE ((uint32_t)1 << TABFIELD_IC_BITS)
#define TABFIELD_IC_MASK (TABFIELD_IC_SIZE - 1)

static inline TabFieldIC *tabFieldEntry(TabFieldIC *cache, uint32_t pc,
                                        const uint8_t *code) {
    uint32_t h = pc * 0x9E3779B1u ^ (uint32_t)((uintptr_t)code >> 2);
    return &cache[h & TABFIELD_IC_MASK];
}

// A validated hit: only when the table still has the capacity the entry was
// filled for, the slot is in bounds, it holds this exact key, and the value is
// not nil.  A nil value is a delete, which must fall back to the plain path, so
// it is a miss here.
static inline Slot *tabFieldHit(TabFieldIC *e, Table *t, Value k,
                                const uint8_t *code) {
    if (e->code != code || e->cap != t->cap || e->slot >= t->cap) return NULL;
    Slot *s = &t->slots[e->slot];
    if (s->key != k || isNil(s->val)) return NULL;
    return s;
}

// Records that `t->slots[slot]` answers `k`, the shape found by findSlot.
static inline void tabFieldSet(TabFieldIC *e, Table *t, Slot *s,
                               const uint8_t *code) {
    e->code = code;
    e->cap = t->cap;
    e->slot = (uint32_t)(s - t->slots);
}
