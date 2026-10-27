#include "cdata.h"
#include "error.h"
#include "gc.h"
#include "interp.h"
#include "meta.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

// Order must match MM_* in meta.h; MM_ADD..MM_POW line up with ADD..POW.
static const char *MM_NAMES[] = {
    "__index", "__newindex", "__call", "__eq", "__lt", "__le", "__len",
    "__concat", "__unm", "__tostring",
    "__add", "__sub", "__mul", "__div", "__idiv", "__mod", "__pow"
};
Value mmName[NMM + 1];

void initMeta(void) {
    // Each name is rooted as soon as it exists.  Rooting the array after the
    // loop would leave every earlier name reachable only from this static
    // array, which neither the mark roots nor the C stack scan cover: a
    // collection during the next str() would sweep it and its slot could be
    // reused (LJ_GC_STRESS collected on every allocation and found exactly
    // that: mmName[MM_INDEX] ended up holding "string").
    for (int i = 0; i < NMM; i++) {
        mmName[i] = str(MM_NAMES[i]);
        gcRoot(&mmName[i]);
    }
    mmName[NMM] = str("string");
    gcRoot(&mmName[NMM]);
}

Value getmeta(Value v, int mm) {
    if (isKind(v, O_TAB)) {
        Table *t = asObj(v);
        return t->meta ? tabGet(t->meta, mmName[mm]) : NIL;
    }
    if (isKind(v, O_STR) && mm == MM_INDEX)
        return tabGet(asObj(globals), mmName[NMM]);
    if (isKind(v, O_CT) && mm == MM_CALL && !isNil(ctypeMetaTab))
        return tabGet(asObj(ctypeMetaTab), mmName[MM_CALL]);
    return NIL;
}

Value call1(Value fn, Value a, Value b) {
    Value args[2] = { a, b }, r = NIL;
    call(fn, args, 2, &r, 1);
    return r;
}

Value tableIndex(Value t, Value k) {
    if (profEnabled) profSlow(SLOW_INDEX);
    for (int depth = 0; depth < 64; depth++) {
        if (isKind(t, O_TAB)) {
            Value v = tabGet(asObj(t), k);
            if (!isNil(v)) return v;
        } else if (isKind(t, O_CD) || isKind(t, O_CDV)) {
            Value v;
            if (!cdataGet(asObj(t), k, &v)) fail("cdata has no such field");
            return v;
        } else if (!isKind(t, O_STR)) {
            fail("attempt to index a non-table value");
        }
        Value h = getmeta(t, MM_INDEX);
        if (isNil(h)) return NIL;
        if (isKind(h, O_CLO) || isKind(h, O_NAT)) return call1(h, t, k);
        t = h;
    }
    fail("__index chain too long");
    return NIL;
}

void newindex(Value t, Value k, Value v) {
    if (profEnabled) profSlow(SLOW_NEWINDEX);
    for (int depth = 0; depth < 64; depth++) {
        if (!isKind(t, O_TAB)) {
            if (isKind(t, O_CD) || isKind(t, O_CDV)) {
                if (!cdataSet(asObj(t), k, v)) fail("cdata has no such field");
                return;
            }
            fail("attempt to index a non-table value");
        }
        Table *tt = asObj(t);
        if (!isNil(tabGet(tt, k)) || !tt->meta) { tabSet(tt, k, v); return; }
        Value h = tabGet(tt->meta, mmName[MM_NEWINDEX]);
        if (isNil(h)) { tabSet(tt, k, v); return; }
        if (isKind(h, O_CLO) || isKind(h, O_NAT)) {
            Value args[3] = { t, k, v }, r = NIL;
            call(h, args, 3, &r, 0);
            return;
        }
        t = h;
    }
    fail("__newindex chain too long");
}

// Binary metamethod fallback: whichever operand defines it wins.
Value metaBin(int mm, Value x, Value y, const char *what) {
    if (profEnabled) profSlow(SLOW_METABIN);
    Value h = getmeta(x, mm);
    if (isNil(h)) h = getmeta(y, mm);
    if (isNil(h)) fail(what);
    return call1(h, x, y);
}
