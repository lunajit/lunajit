// lj — helpers for the traced fast functions whose semantics are string or
// bit manipulation (PLAN "Fast functions").  The recorder emits CALLN/CALLS to
// these, so each one must reproduce the interpreter's own helper bit for bit.
// Nothing here can raise except on out-of-memory, and the recorder guards the
// operand types before the call.

#include <math.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"
#include "trace_str.h"

// The interpreter's number -> string formatting (vm/string.c: toStr).
Str *traceNumStr(double x) {
    char buf[32];
    uint32_t len;
    const char *s = toStr(num(x), buf, &len);
    return (Str *)asObj(newStr(s, len));
}

// An object without __tostring: the interpreter's toStr formats every GC kind
// (table, function, cdata, ctype, value struct) from its header.
Str *traceObjStr(void *objp) {
    char buf[32];
    uint32_t len;
    const char *s = toStr(obj(objp), buf, &len);
    return (Str *)asObj(newStr(s, len));
}

// Concatenate `n` string parts into one interned string.  The interpreter's
// plain path copies the bytes left to right in one allocation, which this
// reproduces exactly (for a pairwise fallback the resulting bytes are the
// same, so only the allocation pattern would differ).
static Str *concatParts(Str **parts, int n) {
    size_t total = 0;
    for (int i = 0; i < n; i++) total += parts[i]->len;
    if (total > 0xFFFFFFFEu) fail("out of memory");
    if (total == 0) return (Str *)asObj(newStr("", 0));
    char small[128];
    char *buf = total + 1 <= sizeof small ? small : malloc(total + 1);
    if (!buf) fail("out of memory");
    size_t at = 0;
    for (int i = 0; i < n; i++) {
        memcpy(buf + at, parts[i]->data, parts[i]->len);
        at += parts[i]->len;
    }
    Value v = newStr(buf, (uint32_t)at);
    if (buf != small) free(buf);
    return (Str *)asObj(v);
}

Str *traceConcat2(Str *a, Str *b) {
    Str *p[2] = { a, b };
    return concatParts(p, 2);
}
Str *traceConcat3(Str *a, Str *b, Str *c) {
    Str *p[3] = { a, b, c };
    return concatParts(p, 3);
}
Str *traceConcat4(Str *a, Str *b, Str *c, Str *d) {
    Str *p[4] = { a, b, c, d };
    return concatParts(p, 4);
}
Str *traceConcat5(Str *a, Str *b, Str *c, Str *d, Str *e) {
    Str *p[5] = { a, b, c, d, e };
    return concatParts(p, 5);
}
Str *traceConcat6(Str *a, Str *b, Str *c, Str *d, Str *e, Str *f) {
    Str *p[6] = { a, b, c, d, e, f };
    return concatParts(p, 6);
}

// vm/lib.c: nativeStringSub, step for step.
Str *traceStrSub(Str *s, double i, double j) {
    double len = s->len;
    if (i < 0) i = len + i + 1;
    if (j < 0) j = len + j + 1;
    if (i < 1) i = 1;
    if (j > len) j = len;
    if (j < i) return (Str *)asObj(newStr("", 0));
    return (Str *)asObj(newStr(s->data + (int)i - 1, (uint32_t)(j - i + 1)));
}

// string.char's body over integers the recorder has already converted (the
// native casts a double to int, which the CONV guard narrows to the integral
// subset; other values exit to the interpreter).
static Str *charParts(const int *bytes, int n) {
    char buf[4];
    for (int i = 0; i < n; i++) buf[i] = (char)bytes[i];
    return (Str *)asObj(newStr(buf, (uint32_t)n));
}

Str *traceStrChar1(int a) { return charParts(&a, 1); }
Str *traceStrChar2(int a, int b) {
    int v[2] = { a, b };
    return charParts(v, 2);
}
Str *traceStrChar3(int a, int b, int c) {
    int v[3] = { a, b, c };
    return charParts(v, 3);
}
Str *traceStrChar4(int a, int b, int c, int d) {
    int v[4] = { a, b, c, d };
    return charParts(v, 4);
}

// vm/lib.c: nativeFindPlain's fast path.  `init` is integral and finite (the
// recorder's guarded CONV guarantees it); a miss is -1 instead of nil so the
// caller can guard on the number.
double traceFindPlain(Str *s, Str *p, int init) {
    double d = init;
    if (!(d >= 1)) {
        if (d < 0) d = (double)s->len + d + 1;
        if (!(d >= 1)) d = 1;
    }
    if (!(d <= (double)s->len + 1)) return -1;
    uint32_t i = (uint32_t)d;
    if (!p->len) return (double)i;
    if (p->len > s->len - i + 1) return -1;
    const char *base = s->data + i - 1;
    uint32_t n = s->len - i + 1;
    for (uint32_t k = 0; k + p->len <= n; k++)
        if (base[k] == p->data[0] && memcmp(base + k, p->data, p->len) == 0)
            return (double)(i + k);
    return -1;
}

// The interpreter converts a number operand of a bitwise op with a C cast,
// which on x86-64 is cvttsd2si: NaN and out-of-range values become INT64_MIN.
// Spell that out instead of relying on undefined behaviour.
static int64_t toI64(double x) {
    if (x != x || x >= 9223372036854775808.0 || x < -9223372036854775808.0)
        return INT64_MIN;
    return (int64_t)x;
}

double traceBitOp(int op, double x, double y) {
    int64_t a = toI64(x), b = toI64(y), r;
    switch (op) {
    case BIT_BAND: r = a & b; break;
    case BIT_BOR: r = a | b; break;
    case BIT_BXOR: r = a ^ b; break;
    case BIT_SHL: r = (int64_t)((uint64_t)a << (b & 63)); break;
    case BIT_SHR: r = (int64_t)((uint64_t)a >> (b & 63)); break;
    default: r = a >> (b & 63); break;
    }
    return (double)r;
}

double traceBitNot(double x) { return (double)~toI64(x); }

// Floor modulo of int32 operands with b > 0 (guarded by the recorder), the
// exact result vm/rt.h's modDouble gives for both its integer and its float
// path.  C's remainder truncates, so a negative one is lifted by the divisor.
int32_t traceModInt(int32_t a, int32_t b) {
    int32_t r = a % b;
    return r < 0 ? r + b : r;
}

Table *traceGetMeta(Table *t) { return t->meta; }

// vm/lib.c: nativeSetmetatable.
void traceSetMeta(Table *t, Table *meta) {
    if (t->tflags & TB_FROZEN) fail("attempt to set a metatable on a frozen table");
    t->meta = meta;
    gcBarrier(&t->head, obj(meta));
}

void traceSetMetaNil(Table *t) {
    if (t->tflags & TB_FROZEN) fail("attempt to set a metatable on a frozen table");
    t->meta = NULL;
    gcBarrier(&t->head, NIL);
}
