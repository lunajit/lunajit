#include <stdlib.h>

#include "error.h"
#include "gc.h"
#include "prof.h"
#include "tables.h"
#include "interp.h"

Table *newTable(void) {
    Table *t = gcAlloc(sizeof(Table), O_TAB);
    // The collector follows `arr`, `slots` and `meta`, so those must be valid
    // before the next allocation can collect — but they only have to be valid,
    // not zeroed, and clearing the whole struct was measurable on a
    // table-heavy workload.  Everything else is a scalar the collector ignores.
    t->arr = NULL;
    t->slots = t->small;
    t->meta = NULL;
    // Small object literals commonly receive a few named fields. Inline hash
    // storage avoids allocating a separate eight-slot hash array for them.
    t->cap = (uint32_t)(sizeof(t->small) / sizeof(t->small[0]));
    t->n = t->alen = t->acap = 0;
    t->flags = 0;
    for (uint32_t i = 0; i < t->cap; i++) t->small[i].key = t->small[i].val = NIL;
    return t;
}

Table *newTablePrealloc(uint32_t arraySize, uint32_t hashSize) {
    Table *t = newTable();
    if (arraySize) {
        uint32_t cap = 1;
        while (cap < arraySize) {
            if (cap > UINT32_MAX / 2) fail("table too large");
            cap *= 2;
        }
        Value *arr = malloc(cap * sizeof(Value));
        if (!arr) fail("out of memory");
        gcSideAlloc((size_t)cap * sizeof(Value));
        gcSideOwnerAdd(t);
        // No nil fill: only slots below `alen` are ever read (tabGet's array
        // fast path, tabLen, next, the collector's mark loop, and the JIT's
        // inline paths all stop at alen), and alen is 0 here.  Clearing the
        // capacity was a full memcpy-sized store per allocation for a
        // table-heavy workload to read back nothing.
        t->arr = arr;
        t->acap = cap;
    }
    if (hashSize) {
        // The hash part rehashes at a 1/2 load factor, so it needs 2*h slots.
        uint32_t cap = t->cap;   // the inline array, when it suffices
        while (cap < hashSize * 2) {
            if (cap > UINT32_MAX / 2) fail("table too large");
            cap *= 2;
        }
        if (cap != t->cap) {
            Slot *slots = malloc(cap * sizeof(Slot));
            if (!slots) fail("out of memory");
            gcSideAlloc((size_t)cap * sizeof(Slot));
            gcSideOwnerAdd(t);
            for (uint32_t i = 0; i < cap; i++) slots[i].key = slots[i].val = NIL;
            t->slots = slots;
            t->cap = cap;
        }
    }
    return t;
}

// Whether `k` is a key the table already has: inside the array border, or
// occupying a hash slot.  nil-valued hash slots still own their key (they
// are only reclaimed on rehash), so a sealed table may write them.
static bool tabHas(Table *t, Value k) {
    uint32_t ai;
    if (arrayKey(k, &ai)) {
        if (ai <= t->alen) return true;
        if (!t->n || isNil(k)) return false;
        return !isNil(findSlot(t->slots, t->cap, normKey(k))->key);
    }
    if (isNil(k) || !t->cap) return false;
    return !isNil(findSlot(t->slots, t->cap, normKey(k))->key);
}

void tabSet(Table *t, Value key, Value v) {
    if (profEnabled) profSlow(SLOW_TABSET);
    // Every write path funnels through here or setTabFast; this one also covers
    // rawset, __newindex handlers, insertions and rehashes, all of which can
    // rebind a global.
    if (globals == obj(t)) globalsVersion++;
    if (isNil(key)) fail("table index is nil");
    if (isNum(key) && asNum(key) != asNum(key)) fail("table index is NaN");
    // Immutable tables reject stores here, the single gate every write path
    // (settabFast, newindex, rawset, SETLIST, the JIT runtime helpers) goes
    // through.  A frozen table takes no writes at all; a sealed one takes
    // writes to existing keys only.
    if (t->flags & TB_FROZEN) fail("attempt to modify a frozen table");
    if ((t->flags & TB_SEALED) && !tabHas(t, key))
        fail("attempt to add a new field to a sealed table");
    uint32_t ai;
    if (arrayKey(key, &ai)) {
        if (ai <= t->alen) { gcSet(&t->arr[ai - 1], v); return; }
        // A key already in the hash part stays there.
        if (t->n) {
            Slot *s = findSlot(t->slots, t->cap, key);
            if (!isNil(s->key)) { gcSet(&s->val, v); return; }
        }
        // Appending at alen+1 keeps sequential integer keys dense in the
        // array part.  Anything sparser goes to the hash part.
        if (ai == t->alen + 1 && !isNil(v)) {
            if (ai > t->acap) {
                // Array capacities are powers of two; the next capacity above
                // 2^31 cannot be represented in uint32_t.
                if (ai > UINT32_MAX / 2) fail("table too large");
                uint32_t cap = t->acap ? t->acap : 1;
                while (cap < ai) cap *= 2;
                Value *arr = realloc(t->arr, cap * sizeof(Value));
                if (!arr) fail("out of memory");
                gcSideRealloc((size_t)t->acap * sizeof(Value), (size_t)cap * sizeof(Value));
                if (!t->acap) gcSideOwnerAdd(t);   // realloc grew a fresh buffer, not a live one
                // The tail past `alen` is unreachable (see newTablePrealloc),
                // and this branch only ever appends at alen+1, so the new slots
                // are written before anything can read them.
                t->arr = arr;
                t->acap = cap;
            }
            gcSet(&t->arr[ai - 1], v);
            t->alen = ai;
            return;
        }
    }
    Value k = normKey(key);
    if (t->n >= (t->cap + 1) / 2) {
        // Rehash into a bigger table.  Slots whose value went back to nil are
        // dropped here; that is the only time deleted keys are reclaimed.
        if (t->cap > UINT32_MAX / 2) fail("table too large");
        uint32_t cap = t->cap ? t->cap * 2 : 8;
        Slot *slots = malloc(cap * sizeof(Slot));
        if (!slots) fail("out of memory");
        gcSideAlloc((size_t)cap * sizeof(Slot));
        if (t->slots == t->small) gcSideOwnerAdd(t);   // replacing the inline slots, if any
        for (uint32_t i = 0; i < cap; i++) slots[i].key = slots[i].val = NIL;
        uint32_t n = 0;
        for (uint32_t i = 0; i < t->cap; i++) {
            if (isNil(t->slots[i].key) || isNil(t->slots[i].val)) continue;
            *findSlot(slots, cap, t->slots[i].key) = t->slots[i];
            n++;
        }
        if (t->slots != t->small) { gcSideFree((size_t)t->cap * sizeof(Slot)); free(t->slots); }
        t->slots = slots;
        t->cap = cap;
        t->n = n;
    }
    Slot *s = findSlot(t->slots, t->cap, k);
    if (isNil(s->key)) { gcSet(&s->key, k); t->n++; }
    gcSet(&s->val, v);   // gcSet is the write-barrier hook, not ref counting
}

void tabSetListPrefix(Table *t, const Value *src, int n, int stride) {
    if (n <= 0) return;
    if ((uint32_t)n > t->acap) {
        // No hint, or a hint the table outgrew: fall back to the ordinary
        // store, which takes whatever path the key needs.
        for (int j = 0; j < n; j++) tabSet(t, num(j + 1), src[j * stride]);
        return;
    }
    for (int j = 0; j < n; j++) gcSet(&t->arr[j], src[j * stride]);
    // The array is filled -- nils included -- up to n.  tabLen finds the real
    // border when the last one is nil, so reporting the filled extent is right.
    if ((uint32_t)n > t->alen) t->alen = (uint32_t)n;
}

double tabLen(Table *t) {
    uint32_t n = 0;
    if (t->alen) {
        if (!isNil(t->arr[t->alen - 1])) n = t->alen;
        else {
            // Binary search a border: i sits below a non-nil slot, j above a
            // nil one (arr[alen-1] is known nil, so j stays in bounds).
            uint32_t i = 0, j = t->alen - 1;
            while (j - i > 0) {
                uint32_t m = (i + j + 1) / 2;
                if (isNil(t->arr[m - 1])) j = m - 1;
                else i = m;
            }
            // i is the first nil index (or 0); anything above a non-border is
            // still a valid Lua border, so report it directly.
            return i;
        }
    }
    while (!isNil(tabGet(t, num(n + 1)))) n++;
    return n;
}
