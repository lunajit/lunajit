// lj — closure construction.

#include <string.h>

#include "gc.h"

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
