#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "error.h"
#include "gc.h"
#include "strings.h"

// readFail throws for readProto, which roots the object it is building (see
// gcPushRoot) and has to undo that on the way out: a malformed image throws
// part-way through and the caller may catch it.  A stale root pinpoints a dead
// object for the rest of the process, and enough of them exhaust the root
// stack.  `base` is the depth readProto found on entry.
static void readFail(size_t base, const char *msg) __attribute__((noreturn));
static void readFail(size_t base, const char *msg) {
    gcRootSetDepth(base);
    fail(msg);
}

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

// Unsigned LEB128, by way of readFail so a truncated or overlong encoding
// unwinds the temporary roots readProto pushed.  Five bytes is the most a
// 32-bit value can need; a sixth continuation byte is a malformed image.
static uint32_t rvar(Reader *r, size_t base) {
    uint32_t v = 0;
    for (int shift = 0; shift <= 28; shift += 7) {
        if (r->p >= r->end) readFail(base, "truncated bytecode");
        uint8_t b = *r->p++;
        v |= (uint32_t)(b & 0x7F) << shift;
        if (!(b & 0x80)) return v;
    }
    readFail(base, "bad debug info");
}

// Zigzag: even n is n/2, odd n is -(n+1)/2, so a delta either way stays small.
static int32_t unzig(uint32_t v) { return (int32_t)(v >> 1) ^ -(int32_t)(v & 1); }

// ljb3 string table lookup.  The table is kept as length-prefixed bytes; a
// linear scan is cheap here (a few thousand references, one image load) and
// avoids an allocation that could leak if the image is malformed and
// readProto unwinds a caught error.
static const uint8_t *poolStr(Reader *r, uint16_t index, uint16_t *outLen, size_t base) {
    if (!r->pool || index == 0 || index > r->poolCount)
        readFail(base, "bad string index");
    const uint8_t *p = r->pool;
    for (uint16_t i = 1; i <= r->poolCount; i++) {
        if (p + 2 > r->poolEnd) readFail(base, "truncated string table");
        uint16_t len = (uint16_t)p[0] | ((uint16_t)p[1] << 8);
        p += 2;
        if (p + len > r->poolEnd) readFail(base, "truncated string table");
        if (i == index) { *outLen = len; return p; }
        p += len;
    }
    readFail(base, "bad string index");
}

Proto *readImage(const uint8_t *data, size_t size) {
    Reader r = {0};
    r.end = data + size;
    if (size < 4) fail("truncated bytecode");
    if (!memcmp(data, "ljb3", 4)) {
        r.p = data + 4;
        uint8_t flags = r8(&r);
        r.hasDebug = (flags & 1) != 0;
        r.poolCount = r16(&r);
        r.pool = r.p;
        for (uint16_t i = 0; i < r.poolCount; i++) {
            if (r.p + 2 > r.end) fail("truncated string table");
            uint16_t len = (uint16_t)r.p[0] | ((uint16_t)r.p[1] << 8);
            r.p += 2;
            if (r.p + len > r.end) fail("truncated string table");
            r.p += len;
        }
        r.poolEnd = r.p;
    } else if (!memcmp(data, "ljb2", 4)) {
        r.p = data + 4;
        r.hasDebug = 1;
    } else {
        fail("not an ljbc image");
    }
    return readProto(&r);
}

Proto *readProto(Reader *r) {
    // The heap is left exactly as it was found, even though a malformed image
    // makes this function throw part-way through: the temporary roots below
    // are a stack and an unwinding caller would otherwise leave it dirty.
    size_t rootBase = gcRootDepth();

    // Zeroed: the fields below are filled in across several further
    // allocations (the upvalue array, then the constants, which may recurse
    // into nested protos, then the code and the debug arrays), and each of
    // those allocations may collect.  A collection must never follow the
    // previous occupant's pointers out of this object.
    Proto *p = gcAllocZeroed(sizeof(Proto), O_PRO);
    // Rooted until the caller has it.  gcAllocZeroed reserves, so no
    // collection can happen between the allocation and this push — but every
    // allocation after it can, and until the last field is assigned the only
    // reference to `p` is this local, which the conservative C stack scan is
    // not obliged to find.
    gcPushRoot(p);
    p->numParams = r8(r);
    p->hasVararg = r8(r);
    p->numRegs = r8(r);
    p->numUpvals = r16(r);
    p->numConsts = r16(r);
    p->numOps = r16(r);

    p->upvals = malloc(p->numUpvals * sizeof(int16_t) + 1);
    if (!p->upvals) readFail(rootBase, "out of memory");
    for (int i = 0; i < p->numUpvals; i++) p->upvals[i] = (int16_t)r16(r);

    // Hot-compilation state (see interp.c): every closure of the proto
    // shares it, so it starts empty here, at the only place a proto is born.
    // Two region slots: the two most common hot loops per function each get
    // their own machine-code region; further loops stay interpreted.
    p->calls = 0;
    p->jit = NIL;
    p->region = NIL;
    p->regionPc = -1;
    p->region2 = NIL;
    p->regionPc2 = -1;

    // Constant 0 is always nil, so LOADK dst,0 is the nil load.  calloc:
    // the GC can run mid-loop and treats the unfilled tail as nil.
    p->consts = calloc(p->numConsts + 1, sizeof(Value));
    if (!p->consts) readFail(rootBase, "out of memory");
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
            if (r->pool) {
                uint16_t index = r16(r);
                uint16_t len = 0;
                const uint8_t *s = poolStr(r, index, &len, rootBase);
                p->consts[i] = newStr((const char *)s, len);
            } else {
                uint16_t len = r16(r);
                if (r->p + len > r->end) readFail(rootBase, "truncated bytecode");
                p->consts[i] = newStr((const char *)r->p, len);
                r->p += len;
            }
            break;
        }
        case 5: p->consts[i] = obj(readProto(r)); break;
        default: readFail(rootBase, "bad constant tag");
        }
    }

    size_t len = (size_t)p->numOps * 4;
    if (r->p + len > r->end) readFail(rootBase, "truncated bytecode");
    p->code = malloc(len + 1);
    if (!p->code) readFail(rootBase, "out of memory");
    memcpy(p->code, r->p, len);
    r->p += len;

    // Validate every jump target once, here at load time, so the interpreter's
    // hot jump handlers (JMP/JF/FPREP/FLOOP/FFLOOP) need no per-jump bounds
    // check.  A jump's offset is pc-relative to the *next* instruction.
    for (uint32_t i = 0; i < p->numOps; i++) {
        const uint8_t *op = p->code + (size_t)i * 4;
        switch (op[0]) {
        case JMP: case JF: case FPREP: case FLOOP: case FFLOOP: case JNIL: case JT: {
            uint16_t bc = (uint16_t)op[2] | ((uint16_t)op[3] << 8);
            int32_t t = (int32_t)i + 1 + (int16_t)bc;
            if (t < 0 || t >= (int32_t)p->numOps) readFail(rootBase, "pc out of range");
            break;
        }
        // Constant indexes are validated here too, so the hot LOADK,
        // GETFIELD/SETFIELD, and CLOSURE handlers skip their bounds checks.
        // 0 is the nil constant (see readProto); CLOSURE additionally needs a
        // real proto there.  LOADK/CLOSURE carry a 16-bit index; the field
        // ops a single byte.
        case LOADK: case CLOSURE: {
            uint16_t bc = (uint16_t)op[2] | ((uint16_t)op[3] << 8);
            if (bc > p->numConsts) readFail(rootBase, "constant index out of range");
            if (op[0] == CLOSURE && (bc < 1 || !isKind(p->consts[bc], O_PRO)))
                readFail(rootBase, "closure constant out of range");
            break;
        }
        case GETFIELD: case SETFIELD: case SELF: case GETUPVSELF:
        case ADDK: case SUBK: case MULK: case MODK:
        case EQK: case LTK: case LEK: {
            if (op[3] > p->numConsts) readFail(rootBase, "constant index out of range");
            break;
        }
        case TFORCALL: {
            // a..a+2 hold the iterator, its state and the control value; the
            // handler writes results to b..b+c-1 and pads with nil, so both
            // spans must be inside the frame.  c >= 1 keeps the nil test in
            // the following JNIL meaningful.
            uint32_t base = op[2], vars = op[3], n = op[4];
            if (base + 2 >= REGS || n < 1 || vars + n > REGS)
                readFail(rootBase, "generic-for register span out of range");
            break;
        }
        // NEWREC's constant is the field-name list, so it has to be a string:
        // the handler splits it on NUL and has no length of its own to check.
        case NEWREC: {
            // The field names are `op[2]` consecutive string constants
            // starting at op[3]; the handler indexes them without bounds.
            uint32_t first = op[3], nf = op[2];
            if (first < 1 || nf < 1 || first + nf - 1 > p->numConsts)
                readFail(rootBase, "record field list out of range");
            for (uint32_t i = 0; i < nf; i++)
                if (!isKind(p->consts[first + i], O_STR))
                    readFail(rootBase, "record field name is not a string");
            break;
        }
        default: break;
        }
    }

    // Debug info: the source position of each op, for error tracebacks (see
    // Proto:serialize).  Run-length encoded -- one run per stretch of ops
    // sharing a position, each a count and the position as a delta from the
    // previous run's, both zigzag LEB128.  The runs are expanded here into the
    // per-op arrays the traceback and profiler paths index directly, so those
    // stay a plain array read and the encoding is confined to this function.
    size_t debugBytes = (size_t)p->numOps * sizeof(uint32_t);
    p->lines = malloc(debugBytes + 1);
    p->cols = malloc(debugBytes + 1);
    if (!p->lines || !p->cols) readFail(rootBase, "out of memory");
    if (!r->hasDebug) {
        memset(p->lines, 0, debugBytes);
        memset(p->cols, 0, debugBytes);
    } else {
        uint32_t line = 0, col = 0, at = 0;
        while (at < p->numOps) {
            uint32_t count = rvar(r, rootBase);
            // A run cannot be empty and cannot run past the op count; either
            // means the image is malformed, so stop rather than write out of
            // bounds.
            if (count == 0 || count > p->numOps - at) readFail(rootBase, "bad debug info");
            line = (uint32_t)((int32_t)line + unzig(rvar(r, rootBase)));
            col = (uint32_t)((int32_t)col + unzig(rvar(r, rootBase)));
            for (uint32_t i = 0; i < count; i++) {
                p->lines[at] = line;
                p->cols[at] = col;
                at++;
            }
        }
    }
    gcPopRoot();
    return p;
}
