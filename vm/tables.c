#include <stdlib.h>

#include "error.h"
#include "gc.h"
#include "tables.h"

Table *newTable(void) {
    Table *t = gcAlloc(sizeof(Table), O_TAB);
    return t;   // gcAlloc zeroes n/cap/slots/meta
}

Value normKey(Value k) { return isNum(k) && asNum(k) == 0 ? num(0) : k; }

static uint32_t hashValue(Value k) {
    if (isKind(k, O_STR)) return ((Str *)asObj(k))->hash;
    uint64_t x = k;
    x ^= x >> 33; x *= 0xFF51AFD7ED558CCDULL; x ^= x >> 33;
    return (uint32_t)x;
}

// Returns the slot for `k`: either the one holding it or the first free one.
Slot *findSlot(Slot *slots, uint32_t cap, Value k) {
    uint32_t i = hashValue(k) & (cap - 1);
    while (!isNil(slots[i].key) && slots[i].key != k) i = (i + 1) & (cap - 1);
    return &slots[i];
}

Value tabGet(Table *t, Value k) {
    if (!t->cap || isNil(k)) return NIL;
    return findSlot(t->slots, t->cap, normKey(k))->val;
}

void tabSet(Table *t, Value key, Value v) {
    if (isNil(key)) fail("table index is nil");
    if (isNum(key) && asNum(key) != asNum(key)) fail("table index is NaN");
    Value k = normKey(key);
    if (t->n * 2 >= t->cap) {
        // Rehash into a bigger table.  Slots whose value went back to nil are
        // dropped here; that is the only time deleted keys are reclaimed.
        uint32_t cap = t->cap ? t->cap * 2 : 8;
        Slot *slots = malloc(cap * sizeof(Slot));
        if (!slots) fail("out of memory");
        for (uint32_t i = 0; i < cap; i++) slots[i].key = slots[i].val = NIL;
        uint32_t n = 0;
        for (uint32_t i = 0; i < t->cap; i++) {
            if (isNil(t->slots[i].key) || isNil(t->slots[i].val)) continue;
            *findSlot(slots, cap, t->slots[i].key) = t->slots[i];
            n++;
        }
        free(t->slots);
        t->slots = slots;
        t->cap = cap;
        t->n = n;
    }
    Slot *s = findSlot(t->slots, t->cap, k);
    if (isNil(s->key)) { gcSet(&s->key, k); t->n++; }
    gcSet(&s->val, v);   // gcSet is the write-barrier hook, not ref counting
}

double tabLen(Table *t) {
    double n = 0;
    while (!isNil(tabGet(t, num(n + 1)))) n++;
    return n;
}
