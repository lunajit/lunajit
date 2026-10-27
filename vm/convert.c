#include <math.h>
#include <stdio.h>
#include <stdlib.h>

#include "cdata.h"
#include "convert.h"
#include "error.h"

// Writes x as decimal digits into buf (at least 24 bytes); returns the length.
// glibc's %g does slow bigint work even for plain integers, so the common
// integral case skips snprintf entirely.
static int fmtInt(char *buf, int64_t x) {
    char tmp[24];
    int n = 0;
    bool neg = x < 0;
    // -(INT64_MIN) overflows; negate through unsigned arithmetic instead.
    uint64_t u = neg ? (uint64_t)(-(x + 1)) + 1 : (uint64_t)x;
    do { tmp[n++] = (char)('0' + (int)(u % 10)); u /= 10; } while (u);
    int i = 0;
    if (neg) buf[i++] = '-';
    while (n) buf[i++] = tmp[--n];
    return i;
}

static int fmtUInt(char *buf, uint64_t u) {
    char tmp[24];
    int n = 0;
    do { tmp[n++] = (char)('0' + (int)(u % 10)); u /= 10; } while (u);
    int i = 0;
    while (n) buf[i++] = tmp[--n];
    return i;
}

// The CType/storage of a cdata value, including a reference.
static bool cdataParts(Value v, const CType **ct, uint8_t **p) {
    const CType *t = cdataType(v);
    if (!t) return false;
    *ct = t;
    *p = cdataPtr(v);
    return true;
}

bool coerce(Value v, double *out) {
    if (isNum(v)) { *out = numCanonicalDouble(asNum(v)); return true; }
    if (isKind(v, O_STR)) {
        Str *s = asObj(v);
        char *end;
        double d = strtod(s->data, &end);
        // strtod accepts nan(payload): the payload must not reach a Value.
        if (end != s->data && *end == 0) { *out = numCanonicalDouble(d); return true; }
    }
    if (isKind(v, O_CD)) {
        CData *c = asObj(v);
        if (c->ct->ct == CT_STRUCT || c->ct->ct == CT_UNION ||
            c->ct->ct == CT_ARRAY || c->ct->ct == CT_VOID) return false;
        // Pointers coerce to their address, which gives pointer arithmetic.
        *out = numCanonicalDouble(scalarLoad(c->data, c->ct->ct));
        return true;
    }
    const CType *t;
    uint8_t *p;
    if (cdataParts(v, &t, &p)) {
        if (t->ct == CT_STRUCT || t->ct == CT_UNION ||
            t->ct == CT_ARRAY || t->ct == CT_VOID) return false;
        *out = numCanonicalDouble(scalarLoad(p, t->ct));
        return true;
    }
    return false;
}

double toNum(Value v, const char *what) {
    double d;
    if (!coerce(v, &d)) fail(what);
    return d;
}

int64_t toInt(Value v, const char *what) { return (int64_t)toNum(v, what); }

// Renders one cdata value.  Every FFI numeric value prints as a normal number;
// i64/u64 print exact decimal digits with no LL/ULL suffix (the lj display
// policy).  Pointers and aggregates keep the cdata<...> display.
static int fmtCdata(Value v, char *buf) {
    const CType *t;
    uint8_t *p;
    if (!cdataParts(v, &t, &p))
        return snprintf(buf, 32, "cdata<?>: %p", asObj(v));
    switch (t->ct) {
    case CT_I8: case CT_I16: case CT_I32: case CT_I64:
        return fmtInt(buf, scalarLoadI64(p, t->ct));
    case CT_U8: case CT_U16: case CT_U32: case CT_U64:
        return fmtUInt(buf, scalarLoadU64(p, t->ct));
    case CT_F32: case CT_F64:
        return snprintf(buf, 32, "%.14g", scalarLoad(p, t->ct));
    case CT_PTR:
        return snprintf(buf, 32, "cdata<ptr>: %p", asObj(v));
    case CT_FN:
        return snprintf(buf, 32, "cdata<function>: %p", asObj(v));
    default:
        return snprintf(buf, 32, "cdata<%s>: %p", ctKindName(t->ct), asObj(v));
    }
}

const char *toStr(Value v, char *buf, uint32_t *len) {
    if (isKind(v, O_STR)) {
        Str *s = asObj(v);
        *len = s->len;
        return s->data;
    }
    int n;
    if (isNum(v)) {
        double d = asNum(v);
        // %.14g prints an integral double below 1e14 as plain digits; format
        // those directly and let the common integer case skip glibc's slow %g.
        // The range test also excludes NaN and infinities, whose int64 cast
        // would be undefined.
        if (d > -1e14 && d < 1e14) {
            int64_t x = (int64_t)d;
            if ((double)x == d && !(d == 0 && signbit(d))) n = fmtInt(buf, x);
            else n = snprintf(buf, 32, "%.14g", d);
        } else {
            n = snprintf(buf, 32, "%.14g", d);
        }
    }
    else if (v == NIL) n = snprintf(buf, 32, "nil");
    else if (v == TRUE) n = snprintf(buf, 32, "true");
    else if (v == FALSE) n = snprintf(buf, 32, "false");
    else if (isCdata(v)) n = fmtCdata(v, buf);
    else if (kindOf(v) == O_CT) n = snprintf(buf, 32, "ctype<%s>", ctKindName(((CType *)asObj(v))->ct));
    else n = snprintf(buf, 32, "%s: %p", kindOf(v) == O_TAB ? "table" : "function", asObj(v));
    *len = (uint32_t)(n > 31 ? 31 : n);
    return buf;
}

void writeValue(FILE *f, Value v) {
    char buf[32];
    uint32_t len;
    const char *s = toStr(v, buf, &len);
    fwrite(s, 1, len, f);
}

Str *checkStr(Value v, const char *what) {
    if (!isKind(v, O_STR)) fail(what);
    return asObj(v);
}
Table *checkTab(Value v, const char *what) {
    if (!isKind(v, O_TAB)) fail(what);
    return asObj(v);
}
