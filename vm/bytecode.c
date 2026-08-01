#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "error.h"
#include "gc.h"
#include "strings.h"

void tagProto(Proto *p, const char *name) {
    p->srcName = name;
    for (int i = 1; i <= p->numConsts; i++)
        if (isKind(p->consts[i], O_PRO)) tagProto(asObj(p->consts[i]), name);
}

static uint8_t r8(Reader *r) {
    if (r->p >= r->end) fail("truncated bytecode");
    return *r->p++;
}
static uint16_t r16(Reader *r) { uint16_t a = r8(r); return a | ((uint16_t)r8(r) << 8); }

Proto *readProto(Reader *r) {
    // A plain local: setjmp in the conservative scan spills every register,
    // so `p` is found on the C stack if gcAlloc collects mid-read.
    Proto *p = gcAlloc(sizeof(Proto), O_PRO);
    p->numParams = r8(r);
    p->hasVararg = r8(r);
    p->numRegs = r8(r);
    p->numUpvals = r16(r);
    p->numConsts = r16(r);
    p->numOps = r16(r);

    p->upvals = malloc(p->numUpvals * sizeof(int16_t) + 1);
    if (!p->upvals) fail("out of memory");
    for (int i = 0; i < p->numUpvals; i++) p->upvals[i] = (int16_t)r16(r);

    // Hot-compilation state (see interp.c): every closure of the proto
    // shares it, so it starts empty here, at the only place a proto is born.
    p->calls = 0;
    p->jit = NIL;
    p->region = NIL;
    p->regionPc = -1;

    // Constant 0 is always nil, so LOADK dst,0 is the nil load.  calloc:
    // the GC can run mid-loop and treats the unfilled tail as nil.
    p->consts = calloc(p->numConsts + 1, sizeof(Value));
    if (!p->consts) fail("out of memory");
    p->consts[0] = NIL;
    for (int i = 1; i <= p->numConsts; i++) {
        switch (r8(r)) {
        case 0: p->consts[i] = NIL; break;
        case 1: p->consts[i] = FALSE; break;
        case 2: p->consts[i] = TRUE; break;
        case 3: {
            uint64_t b = 0;
            for (int j = 0; j < 8; j++) b |= (uint64_t)r8(r) << (j * 8);
            union { uint64_t u; double d; } c = { b };
            p->consts[i] = num(c.d);
            break;
        }
        case 4: {
            uint16_t len = r16(r);
            if (r->p + len > r->end) fail("truncated bytecode");
            p->consts[i] = newStr((const char *)r->p, len);
            r->p += len;
            break;
        }
        case 5: p->consts[i] = obj(readProto(r)); break;
        default: fail("bad constant tag");
        }
    }

    size_t len = (size_t)p->numOps * 4;
    if (r->p + len > r->end) fail("truncated bytecode");
    p->code = malloc(len + 1);
    if (!p->code) fail("out of memory");
    memcpy(p->code, r->p, len);
    r->p += len;

    // Debug info: the source position of each op, for error tracebacks.
    size_t dlen = (size_t)p->numOps * 8;
    if (r->p + dlen > r->end) fail("truncated bytecode");
    p->lines = malloc(p->numOps * sizeof(uint32_t) + 1);
    p->cols = malloc(p->numOps * sizeof(uint32_t) + 1);
    if (!p->lines || !p->cols) fail("out of memory");
    for (int i = 0; i < p->numOps; i++) {
        uint32_t ln = 0, cl = 0;
        for (int j = 0; j < 4; j++) ln |= (uint32_t)r8(r) << (j * 8);
        for (int j = 0; j < 4; j++) cl |= (uint32_t)r8(r) << (j * 8);
        p->lines[i] = ln;
        p->cols[i] = cl;
    }
    return p;
}
