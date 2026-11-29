// lj — tables and metamethods; every store goes through tableStore for the barrier.

#include <stdlib.h>
#include <string.h>

#include "lj.h"

static uint32_t round2(uint32_t n) {
    uint32_t cap = 1;
    while (cap < n) {
        if (cap > UINT32_MAX / 2) fail("table too large");
        cap *= 2;
    }
    return cap;
}

static Node *allocNodes(uint32_t cap) {
    Node *nodes = malloc((size_t)cap * sizeof(Node));
    if (!nodes) fail("out of memory");
    gcSideAlloc((size_t)cap * sizeof(Node));
    for (uint32_t i = 0; i < cap; i++) { nodes[i].key = NIL; nodes[i].val = NIL; }
    return nodes;
}

static Value *allocArray(uint32_t cap) {
    Value *arr = malloc((size_t)cap * sizeof(Value));
    if (!arr) fail("out of memory");
    gcSideAlloc((size_t)cap * sizeof(Value));
    return arr;
}

static void dropCoveredHashValues(Table *t, uint32_t upTo);

// Grow the array part to hold `need` (the callers check need > t->acap),
// doubling from the current capacity.
static inline __attribute__((always_inline)) void arrayReserve(Table *t, uint32_t need) {
    uint32_t cap = t->acap ? t->acap : 1;
    while (cap < need) {
        if (cap > UINT32_MAX / 2) fail("table too large");
        cap *= 2;
    }
    Value *arr = realloc(t->arr, (size_t)cap * sizeof(Value));
    if (!arr) fail("out of memory");
    gcSideRealloc((size_t)t->acap * sizeof(Value), (size_t)cap * sizeof(Value));
    if (!t->acap) gcSideOwnerAdd(t);
    t->arr = arr;
    t->acap = cap;
    if (t->node) dropCoveredHashValues(t, t->asize);
}

Table *newTable(void) {
    Table *t = gcAlloc(sizeof(Table), O_TAB);
    t->tflags = t->mmabsent = 0;
    t->asize = t->acap = t->hmask = t->hcount = 0;
    t->arr = NULL;
    t->node = NULL;
    t->meta = NULL;
    t->mmindex = NIL;
    return t;
}

Table *newTablePrealloc(uint32_t arrayHint, uint32_t hashHint) {
    Table *t = newTable();
    if (arrayHint) {
        uint32_t cap = round2(arrayHint);
        t->arr = allocArray(cap);
        gcSideOwnerAdd(t);
        t->acap = cap;
    }
    if (hashHint) {
        uint32_t cap = round2(hashHint < 8 ? 8 : hashHint * 2);
        t->node = allocNodes(cap);
        gcSideOwnerAdd(t);
        t->hmask = cap - 1;
    }
    return t;
}

Value tabGet(Table *t, Value k) {
    uint32_t i;
    if (arrayKey(k, &i) && i <= t->asize) return t->arr[i - 1];
    if (!t->node || isNil(k)) return NIL;
    return findNode(t->node, t->hmask, normKey(k))->val;
}

static bool tabHas(Table *t, Value k) {
    uint32_t ai;
    // An in-range integer key counts as present even over a hole: sealed
    // tables reject only *new* fields, and the hole is still part of the key
    // space the array border reserves.
    if (arrayKey(k, &ai) && ai <= t->asize) return true;
    if (!t->node || isNil(k)) return false;
    return !isNil(findNode(t->node, t->hmask, normKey(k))->key);
}

static void dropAbsentCache(Table *t, Value key) {
    if (isKind(key, O_STR)) {
        Str *s = (Str *)asObj(key);
        if (s->len >= 2 && s->data[0] == '_' && s->data[1] == '_') t->mmabsent = 0;
    }
}

static void clearNodeValue(Table *t, Node *n) {
    if (!isNil(n->val)) tableStore(t, &n->val, NIL);
}

// Drop live values for numeric hash keys now inside the array border.  Only
// slow paths that extend the border or rebuild the hash call this; the node
// keys stay as tombstones so linear probing remains valid.
static void dropCoveredHashValues(Table *t, uint32_t upTo) {
    if (!t->node) return;
    for (uint32_t i = 0; i <= t->hmask; i++) {
        Value k = t->node[i].key;
        if (isNil(k) || isNil(t->node[i].val)) continue;
        uint32_t ai;
        if (arrayKey(k, &ai) && ai <= upTo) clearNodeValue(t, &t->node[i]);
    }
}

void tabSet(Table *t, Value key, Value v) {
    if (isNil(key)) fail("table index is nil");
    if (isNum(key) && asNum(key) != asNum(key)) fail("table index is NaN");
    if (t->tflags & TB_FROZEN) fail("attempt to modify a frozen table");
    if ((t->tflags & TB_SEALED) && !tabHas(t, key))
        fail("attempt to add a new field to a sealed table");
    dropAbsentCache(t, key);

    uint32_t ai;
    if (arrayKey(key, &ai)) {
        if (ai <= t->asize) {
            tableStore(t, &t->arr[ai - 1], v);
            return;
        }
        if (t->node) {
            Node *s = findNode(t->node, t->hmask, key);
            if (!isNil(s->key)) {
                // A non-nil append moves the key into the array part, which
                // then owns it; the hash node stays as an inert tombstone.
                if (ai == t->asize + 1 && !isNil(v)) clearNodeValue(t, s);
                else {
                    tableStore(t, &s->val, v);
                    if (key == mmName[MM_INDEX]) t->mmindex = v;
                    return;
                }
            }
        }
        if (ai == t->asize + 1 && !isNil(v)) {
            if (ai > t->acap) arrayReserve(t, ai);
            tableStore(t, &t->arr[ai - 1], v);
            t->asize = ai;
            if (t->node) dropCoveredHashValues(t, ai);
            return;
        }
    }

    Value k = normKey(key);
    uint32_t cap = t->node ? t->hmask + 1 : 0;
    if (!cap || t->hcount >= cap / 2) {
        uint32_t ncap = cap ? cap * 2 : 8;
        if (ncap > UINT32_MAX / 2) fail("table too large");
        Node *nodes = allocNodes(ncap);
        uint32_t live = 0;
        if (t->node) {
            // Copy live nodes.  With an array border, numeric keys inside it
            // are dead: the array slot is authoritative, so drop them here
            // instead of carrying the value forward.
            if (t->asize == 0) {
                for (uint32_t i = 0; i <= t->hmask; i++) {
                    if (isNil(t->node[i].key) || isNil(t->node[i].val)) continue;
                    *findNode(nodes, ncap - 1, t->node[i].key) = t->node[i];
                    live++;
                }
            } else {
                for (uint32_t i = 0; i <= t->hmask; i++) {
                    if (isNil(t->node[i].key) || isNil(t->node[i].val)) continue;
                    if (shadowedHashKey(t, t->node[i].key)) continue;
                    *findNode(nodes, ncap - 1, t->node[i].key) = t->node[i];
                    live++;
                }
            }
            gcSideFree((size_t)cap * sizeof(Node));
            free(t->node);
        } else {
            gcSideOwnerAdd(t);
        }
        t->node = nodes;
        t->hmask = ncap - 1;
        t->hcount = live;
    }
    Node *s = findNode(t->node, t->hmask, k);
    if (isNil(s->key)) { tableStore(t, &s->key, k); t->hcount++; }
    tableStore(t, &s->val, v);
    if (k == mmName[MM_INDEX]) t->mmindex = v;
}

void tabSetListPrefix(Table *t, const Value *src, int n, int stride) {
    if (n <= 0) return;
    if ((uint32_t)n > t->acap) {
        for (int j = 0; j < n; j++) tabSet(t, num(j + 1), src[j * stride]);
        return;
    }
    for (int j = 0; j < n; j++) tableStore(t, &t->arr[j], src[j * stride]);
    if ((uint32_t)n > t->asize) t->asize = (uint32_t)n;
    if (t->node) dropCoveredHashValues(t, t->asize);
}

// SETLIST writes a constructor batch; unlike tabSet, a nil in the middle
// belongs to the array part and extends its border.
void tabSetList(Table *t, uint32_t start, const Value *src, int n, int stride) {
    if (n <= 0) return;
    if (t->tflags & TB_FROZEN) fail("attempt to modify a frozen table");
    uint32_t count = (uint32_t)n;
    if (start < 1) fail("bad SETLIST start index");
    uint64_t lastIdx = (uint64_t)start + count - 1;
    if (lastIdx > UINT32_MAX) fail("table too large");
    if (lastIdx > t->acap) arrayReserve(t, (uint32_t)lastIdx);
    for (uint32_t i = 0; i < count; i++) {
        uint32_t idx = start + i;   // 1-based index
        tableStore(t, &t->arr[idx - 1], src[i * stride]);
    }
    if ((uint32_t)lastIdx > t->asize) t->asize = (uint32_t)lastIdx;
    if (t->node) dropCoveredHashValues(t, t->asize);
}

double tabLen(Table *t) {
    uint32_t n = 0;
    if (t->asize) {
        if (!isNil(t->arr[t->asize - 1])) n = t->asize;
        else {
            uint32_t i = 0, j = t->asize - 1;
            while (j - i > 0) {
                uint32_t m = (i + j + 1) / 2;
                if (isNil(t->arr[m - 1])) j = m - 1;
                else i = m;
            }
            return i;
        }
    }
    while (!isNil(tabGet(t, num(n + 1)))) n++;
    return n;
}

// --- metamethods -----------------------------------------------------------

static const char *MM_NAMES[] = {
    "__index", "__newindex", "__call", "__eq", "__lt", "__le", "__len",
    "__concat", "__unm", "__tostring",
    "__add", "__sub", "__mul", "__div", "__idiv", "__mod", "__pow"
};
Value mmName[NMM + 1];

void initMeta(void) {
    for (int i = 0; i < NMM; i++) {
        mmName[i] = str(MM_NAMES[i]);
        gcRoot(&mmName[i]);
    }
    mmName[NMM] = str("string");
    gcRoot(&mmName[NMM]);
}

static int mmBit(int mm) {
    switch (mm) {
    case MM_INDEX: return MMB_INDEX;
    case MM_NEWINDEX: return MMB_NEWINDEX;
    case MM_CALL: return MMB_CALL;
    case MM_EQ: return MMB_EQ;
    case MM_LEN: return MMB_LEN;
    case MM_CONCAT: return MMB_CONCAT;
    case MM_ADD: case MM_SUB: case MM_MUL: case MM_DIV:
    case MM_IDIV: case MM_MOD: case MM_POW: return MMB_ARITH;
    case MM_LT: case MM_LE: return MMB_CMP;
    default: return 0;   // __unm, __tostring: no absence bit
    }
}

Value getmeta(Value v, int mm) {
    if (isKind(v, O_TAB)) {
        Table *t = (Table *)asObj(v);
        Table *meta = t->meta;
        if (!meta) return NIL;
        // Every write to a "__index" key updates the cache, so this needs no
        // hash probe (the absence cache covers the other metamethods).
        if (mm == MM_INDEX) return meta->mmindex;
        int bit = mmBit(mm);
        if (bit && (meta->mmabsent & bit)) return NIL;
        Value h = tabGet(meta, mmName[mm]);
        if (isNil(h)) {
            if (bit) meta->mmabsent |= (uint8_t)bit;
            return NIL;
        }
        return h;
    }
    if (isKind(v, O_STR) && mm == MM_INDEX)
        return tabGet((Table *)asObj(G.globals), mmName[NMM]);
    if (isKind(v, O_CT) && mm == MM_CALL && !isNil(ctypeMetaTab))
        return tabGet((Table *)asObj(ctypeMetaTab), mmName[MM_CALL]);
    if (isKind(v, O_VSTRUCT)) return vstructMeta(mm);
    return NIL;
}

Value tableIndex(Value t, Value k) {
    for (int depth = 0; depth < 64; depth++) {
        if (isKind(t, O_TAB)) {
            Value v = tabGet((Table *)asObj(t), k);
            if (!isNil(v)) return v;
        } else if (isKind(t, O_CD) || isKind(t, O_CDV)) {
            Value v;
            if (!cdataGet((CData *)asObj(t), k, &v)) fail("cdata has no such field");
            return v;
        } else if (isKind(t, O_VSTRUCT)) {
            Value v;
            if (!vstructGet((VStruct *)asObj(t), k, &v)) fail("value struct has no such field");
            return v;
        } else if (!isKind(t, O_STR)) {
            fail("attempt to index a non-table value");
        }
        Value h = getmeta(t, MM_INDEX);
        if (isNil(h)) return NIL;
        if (isKind(h, O_CLO) || isKind(h, O_NAT) || isKind(h, O_FFN)) return call1(h, t, k);
        t = h;
    }
    fail("__index chain too long");
    return NIL;
}

void newindex(Value t, Value k, Value v) {
    for (int depth = 0; depth < 64; depth++) {
        if (!isKind(t, O_TAB)) {
            if (isKind(t, O_CD) || isKind(t, O_CDV)) {
                if (!cdataSet((CData *)asObj(t), k, v)) fail("cdata has no such field");
                return;
            }
            if (isKind(t, O_VSTRUCT)) {
                if (!vstructSet((VStruct *)asObj(t), k, v)) fail("value struct has no such field");
                return;
            }
            fail("attempt to index a non-table value");
        }
        Table *tt = (Table *)asObj(t);
        if (!isNil(tabGet(tt, k)) || !tt->meta) { tabSet(tt, k, v); return; }
        Value h = tabGet(tt->meta, mmName[MM_NEWINDEX]);
        if (isNil(h)) { tabSet(tt, k, v); return; }
        if (isKind(h, O_CLO) || isKind(h, O_NAT) || isKind(h, O_FFN)) {
            Value args[3] = { t, k, v }, r = NIL;
            call(h, args, 3, &r, 0);
            return;
        }
        t = h;
    }
    fail("__newindex chain too long");
}

Value metaBin(int mm, Value x, Value y, const char *what) {
    Value h = getmeta(x, mm);
    if (isNil(h)) h = getmeta(y, mm);
    if (isNil(h)) fail(what);
    return call1(h, x, y);
}
