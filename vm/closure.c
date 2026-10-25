// lj — closure construction and open-upvalue closing for generated code.

#include "gc.h"
#include "interp.h"
#include "jitruntime.h"
#include "prof.h"

#define PROF_RT(kind) do { if (profEnabled) profRt(kind); } while (0)

Closure *newClosure(Proto *proto) {
    // A closure and its fixed-size upvalue pointer array have the same lifetime,
    // so keep them contiguous.
    size_t bytes = sizeof(Closure) + (size_t)proto->numUpvals * sizeof(Upval *);
    Closure *cl = gcAllocZeroed(bytes, O_CLO);
    // The proto goes in first: gcAllocZeroed can collect, and a collection in
    // between would mark a closure whose proto field is still nil, while the
    // proto is reachable only through the caller's local.
    cl->proto = proto;
    cl->upvals = (Upval **)(cl + 1);
    return cl;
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
            upval = gcAllocZeroed(sizeof(Upval), O_UPV);
            upval->slot = slot;
            upval->closed = NIL;
            upval->next = *open;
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
