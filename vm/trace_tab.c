// lj — table helpers for compiled traces.
//
// Every function here is called from machine code (or from the recorder
// through the private `vm` table) with the interpreter's exact table
// semantics; vm/trace.c registers them in the backend's ctx.helpers table and
// vm/trace_tab.h declares them.
//
// Calling convention: the backend passes GC objects as raw unboxed pointers
// (the trace register file holds no tags) and numbers in XMM.  A Lua Value
// key/value therefore has one helper variant per register class: `...Obj`
// rebuilds the boxed Value with obj(ptr), the numeric variant takes a double,
// and the plain variant takes an already-boxed priority Value (nil/false/true
// constants are materialized boxed by the backend).

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"
#include "trace_tab.h"

// A miss returns this node; HLOAD of its val reads nil.  It is never inserted
// into a table and never compares equal to a live key.
static Node nilNode = { NIL, NIL };

// --- allocation ------------------------------------------------------------

static Node *tabAllocNodes(uint32_t cap) {
    Node *nodes = malloc((size_t)cap * sizeof(Node));
    if (!nodes) fail("out of memory");
    gcSideAlloc((size_t)cap * sizeof(Node));
    for (uint32_t i = 0; i < cap; i++) {
        nodes[i].key = NIL;
        nodes[i].val = NIL;
    }
    return nodes;
}

static uint32_t round2cap(uint32_t n) {
    uint32_t cap = 1;
    while (cap < n) {
        if (cap > UINT32_MAX / 2) fail("table too large");
        cap *= 2;
    }
    return cap;
}

Table *traceTabNew(int ahint, int hhint) {
    uint32_t a = ahint > 0 ? (uint32_t)ahint : 0;
    uint32_t hb = hhint > 0 ? (uint32_t)hhint : 0;
    return newTablePrealloc(a, hb ? (1u << (hb < 31 ? hb : 30)) : 0);
}

// A constant-table template copy: the array border and every live hash node,
// values only (a template holds immutable constants, as LuaJIT's TDUP).
Table *traceTabDup(Table *tpl) {
    Table *t = newTable();
    if (tpl->asize) {
        uint32_t cap = round2cap(tpl->asize);
        Value *arr = malloc((size_t)cap * sizeof(Value));
        if (!arr) fail("out of memory");
        gcSideAlloc((size_t)cap * sizeof(Value));
        gcSideOwnerAdd(t);
        t->arr = arr;
        t->acap = cap;
        t->asize = tpl->asize;
        for (uint32_t i = 0; i < tpl->acap; i++)
            arr[i] = i < tpl->asize ? tpl->arr[i] : NIL;
        for (uint32_t i = 0; i < tpl->asize; i++)
            if (isObj(arr[i])) gcBarrier(&t->head, arr[i]);
    }
    if (tpl->node && tpl->hmask) {
        uint32_t cap = tpl->hmask + 1;
        t->node = tabAllocNodes(cap);
        gcSideOwnerAdd(t);
        t->hmask = tpl->hmask;
        for (uint32_t i = 0; i < cap; i++) {
            Node *n = &tpl->node[i];
            if (isNil(n->key) || isNil(n->val)) continue;
            Node *d = &t->node[i];
            d->key = n->key;
            d->val = n->val;
            t->hcount++;
            if (isObj(d->key)) gcBarrier(&t->head, d->key);
            if (isObj(d->val)) gcBarrier(&t->head, d->val);
        }
    }
    return t;
}

// --- hash lookups ----------------------------------------------------------

static Node *hashLookup(Table *t, Value k) {
    if (!t->node || isNil(k)) return &nilNode;
    Value nk = normKey(k);
    Node *n = findNode(t->node, t->hmask, nk);
    if (n->key == nk && !isNil(n->val)) return n;
    return &nilNode;
}

// Numeric keys arrive in XMM and priority keys boxed in a GPR; both helpers
// rebuild the Lua Value the hash keys on.
Node *traceTabGetRef(Table *t, double k) { return hashLookup(t, num(k)); }
Node *traceTabGetRefObj(Table *t, void *k) { return hashLookup(t, obj(k)); }
Node *traceTabGetRefVal(Table *t, Value k) { return hashLookup(t, k); }

// Insert `k` with a nil value (lj_tab_newkey): grow the node array when it is
// half full, then reserve the node.  The store of the value and its barrier
// are the trace's HSTORE/barrier.
static Node *newKey(Table *t, Value k) {
    Value nk = normKey(k);
    uint32_t cap = t->node ? t->hmask + 1 : 0;
    if (!cap || t->hcount >= cap / 2) {
        uint32_t ncap = cap ? cap * 2 : 8;
        if (ncap > UINT32_MAX / 2) fail("table too large");
        Node *nodes = tabAllocNodes(ncap);
        uint32_t live = 0;
        if (t->node) {
            if (t->asize == 0) {
                for (uint32_t i = 0; i <= t->hmask; i++) {
                    if (isNil(t->node[i].key) || isNil(t->node[i].val))
                        continue;
                    *findNode(nodes, ncap - 1, t->node[i].key) = t->node[i];
                    live++;
                }
            } else {
                for (uint32_t i = 0; i <= t->hmask; i++) {
                    if (isNil(t->node[i].key) || isNil(t->node[i].val))
                        continue;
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
    Node *s = findNode(t->node, t->hmask, nk);
    if (isNil(s->key)) {
        gcSet(&t->head, &s->key, nk);
        t->hcount++;
    }
    return s;
}

Node *traceTabNewKey(Table *t, double k) { return newKey(t, num(k)); }
Node *traceTabNewKeyObj(Table *t, void *k) { return newKey(t, obj(k)); }
Node *traceTabNewKeyVal(Table *t, Value k) { return newKey(t, k); }

// --- stores ----------------------------------------------------------------

// The full interpreter store for a numeric key: array append, border growth,
// holes and hash insert in one place.  The recorder picks this when the key
// is dynamic and may be asize+1 at run time.
static void tabSetValue(Table *t, Value k, Value v) { tabSet(t, k, v); }

void traceTabSetNum(Table *t, double k, double v) {
    tabSetValue(t, num(k), num(v));
}

void traceTabSetObj(Table *t, double k, void *v) {
    tabSetValue(t, num(k), obj(v));
}

void traceTabSetVal(Table *t, double k, Value v) {
    tabSetValue(t, num(k), v);
}

// Reproduce table.c's dropAbsentCache for a completed store: a "__"-prefixed
// string key invalidates the metatable-absence cache, and a "__index" store
// updates the cached value.  mmindex is handled by the recorder refusing the
// constant key, so the value is not needed here.
void traceTabCaches(Table *t, void *k) {
    Value kv = obj(k);
    if (!isKind(kv, O_STR)) return;
    Str *s = (Str *)asObj(kv);
    if (s->len >= 2 && s->data[0] == '_' && s->data[1] == '_') t->mmabsent = 0;
}

// SETLIST's tail after the trace's ASTORE batch: extend the array border and
// drop hash values the border now shadows.
void traceTabSetListDone(Table *t, int32_t last) {
    uint32_t n = (uint32_t)last;
    if (n > t->asize) {
        t->asize = n;
        if (t->node) {
            for (uint32_t i = 0; i <= t->hmask; i++) {
                Value k = t->node[i].key;
                if (isNil(k) || isNil(t->node[i].val)) continue;
                uint32_t ai;
                if (arrayKey(k, &ai) && ai <= n) {
                    gcSet(&t->head, &t->node[i].val, NIL);
                }
            }
        }
    }
}

// --- iteration -------------------------------------------------------------

// The next pair after control `ctrl`, exactly as vm/rt.h's iterN: array part
// then hash nodes in slot order with the array border shadowing numeric hash
// keys.  The three Values are written to a static pair and the pointer is
// returned; the backend loads key/val/new-control from it.  No allocation
// happens here, so the values stay live through the table until the trace
// moves them into registers.
static Value iterPair[3];

Value *traceIterNext(Table *t, double ctrl) {
    uint32_t c = (uint32_t)ctrl;
    uint32_t i = c + 1;
    if (i < 1) i = 1;
    uint32_t nextctrl = c;
    Value key = NIL, val = NIL;
    int found = 0;
    for (; i <= t->asize; i++) {
        Value v = t->arr[i - 1];
        if (!isNil(v)) {
            key = num(i);
            val = v;
            nextctrl = i;
            found = 1;
            break;
        }
    }
    if (!found && t->node) {
        uint32_t j = i > t->asize ? (i - t->asize - 1) : 0;
        for (; j <= t->hmask; j++) {
            Node *n = &t->node[j];
            if (!isNil(n->key) && !isNil(n->val) && !shadowedHashKey(t, n->key)) {
                key = n->key;
                val = n->val;
                nextctrl = t->asize + 1 + j;
                found = 1;
                break;
            }
        }
    }
    iterPair[0] = key;
    iterPair[1] = val;
    iterPair[2] = num((double)(found ? nextctrl : c));
    return iterPair;
}

// vm.iterprobe(t, ctrl) -> key, val, newctrl: the record-time scan, so the
// recorder knows the types the guards must assert.  Not found -> nil, nil,
// ctrl (ITERL will then leave the loop and closeIterl aborts the trace).
int traceIterProbeNative(Value *args, int nargs, Value *ret) {
    Value tv = nargs > 0 ? args[0] : NIL;
    Value cv = nargs > 1 ? args[1] : NIL;
    if (!isKind(tv, O_TAB)) fail("trace: iterprobe wants a table");
    if (!isNil(cv) && !isNum(cv)) fail("trace: iterprobe wants a numeric control");
    double ctrl = isNil(cv) ? 0.0 : asNum(cv);
    Value *p = traceIterNext((Table *)asObj(tv), ctrl);
    ret[0] = p[0];
    ret[1] = p[1];
    ret[2] = p[2];
    return 3;
}
