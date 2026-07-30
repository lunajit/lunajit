#include <stdio.h>
#include <stdlib.h>

#include "cdata.h"
#include "convert.h"
#include "error.h"

bool coerce(Value v, double *out) {
    if (isNum(v)) { *out = asNum(v); return true; }
    if (isKind(v, O_STR)) {
        Str *s = asObj(v);
        char *end;
        double d = strtod(s->data, &end);
        if (end != s->data && *end == 0) { *out = d; return true; }
    }
    if (isKind(v, O_CD)) {
        CData *c = asObj(v);
        if (c->ct->ct == CT_STRUCT) return false;
        // Pointers coerce to their address, which gives pointer arithmetic.
        *out = scalarLoad(c->data, c->ct->ct);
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

const char *toStr(Value v, char *buf, uint32_t *len) {
    if (isKind(v, O_STR)) {
        Str *s = asObj(v);
        *len = s->len;
        return s->data;
    }
    int n;
    if (isNum(v)) n = snprintf(buf, 32, "%.14g", asNum(v));
    else if (v == NIL) n = snprintf(buf, 32, "nil");
    else if (v == TRUE) n = snprintf(buf, 32, "true");
    else if (v == FALSE) n = snprintf(buf, 32, "false");
    else if (kindOf(v) == O_CD) {
        // Numeric cdata is interchangeable with a Lua number, including how
        // it prints. Structs and pointers keep the cdata<...> form.
        CData *c = asObj(v);
        if (c->ct->ct != CT_STRUCT && c->ct->ct != CT_PTR) n = snprintf(buf, 32, "%.14g", scalarLoad(c->data, c->ct->ct));
        else n = snprintf(buf, 32, "cdata<%s>: %p", ctKindName(c->ct->ct), asObj(v));
    }
    else if (kindOf(v) == O_CT) n = snprintf(buf, 32, "ctype<%s>", ctKindName(((CType *)asObj(v))->ct));
    else n = snprintf(buf, 32, "%s: %p", kindOf(v) == O_TAB ? "table" : "function", asObj(v));
    *len = (uint32_t)n;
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
