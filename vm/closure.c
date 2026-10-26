// lj — closure construction and open-upvalue closing for generated code.

#include <string.h>

#include "gc.h"
#include "interp.h"
#include "jitruntime.h"
#include "prof.h"

#define PROF_RT(kind) do { if (profEnabled) profRt(kind); } while (0)

Closure *newClosure(Proto *proto) {
    // A closure and its fixed-size upvalue pointer array have the same lifetime,
    // so keep them contiguous.  The header is written before this returns and
    // no allocation happens in between, so only the upvalue array needs
    // clearing: the next allocation (one per captured upvalue) can collect, and
    // the collector traces every entry the proto declares.
    size_t bytes = sizeof(Closure) + (size_t)proto->numUpvals * sizeof(Upval *);
    Closure *cl = gcAlloc(bytes, O_CLO);
    cl->proto = proto;
    cl->upvals = (Upval **)(cl + 1);
    if (proto->numUpvals)
        memset(cl->upvals, 0, (size_t)proto->numUpvals * sizeof(Upval *));
    return cl;
}

// Allocates and initializes an open upvalue over `slot`.  Everything the
// collector traces is stored before the next allocation (`gcAlloc` can only
// collect before the object exists), so no zeroing is needed.
static Upval *newUpval(Value *slot, Upval *next) {
    Upval *upval = gcAlloc(sizeof(Upval), O_UPV);
    upval->slot = slot;
    upval->closed = NIL;
    upval->next = next;
    return upval;
}

Value jitRtClosure(Value proto, Closure *parent, Value *slot0, Upval **open) {
    Proto *sub = asObj(proto);
    // Rooted across the allocation: generated code passes the proto in a
    // register, which the collector is not obliged to find.
    gcPushRoot(sub);
    Closure *cl = newClosure(sub);
    gcPopRoot();
    for (int j = 0; j < sub->numUpvals; j++) {
        int16_t d = sub->upvals[j];
        if (d < 0) { cl->upvals[j] = parent->upvals[-d - 1]; continue; }
        // Reuse the open upvalue for this slot, so closures over the same local
        // share it.
        Value *slot = &slot0[-d];
        Upval *upval = *open;
        while (upval && upval->slot != slot) upval = upval->next;
        if (!upval) {
            upval = newUpval(slot, *open);
            *open = upval;
        }
        cl->upvals[j] = upval;
    }
    return obj(cl);
}

void jitRtClose(Upval **open, Value *slotA) {
    PROF_RT(RT_CLOSE);
    Upval **link = open;
    while (*link) {
        Upval *upval = *link;
        if (slotA && upval->slot < slotA) { link = &upval->next; continue; }
        upval->closed = *upval->slot;
        upval->slot = &upval->closed;
        *link = upval->next;
    }
}
