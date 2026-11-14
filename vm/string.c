// lj — interned strings and value conversions.
//
// Bytes are inline in the Str object (data[]), so a short string costs one
// allocation and a long one costs one arena object with no side buffer.  The
// intern table is weak: marking reaches live strings through Values, and the
// sweep hook purges the entries marking did not reach before the collector
// frees them.

#include <math.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "cdata.h"
#include "lj.h"

// --- intern table ----------------------------------------------------------

static Str **interned;
static uint32_t internCap, internCount;

// Dense list of occupied slots, so the per-collection pass walks live entries
// instead of the table's capacity.
static Str **internList;
static uint32_t internListLen, internListCap;

static bool internListReserve(void) {
    if (internListLen < internListCap) return true;
    uint32_t cap = internListCap ? internListCap * 2 : 1024;
    Str **nl = realloc(internList, cap * sizeof(Str *));
    if (!nl) return false;
    internList = nl;
    internListCap = cap;
    return true;
}

static void freeInternTable(void) {
    free(interned); interned = NULL; internCap = internCount = 0;
    free(internList); internList = NULL; internListLen = internListCap = 0;
}

static inline uint32_t probeEmpty(Str **tbl, uint32_t cap, uint32_t h) {
    uint32_t mask = cap - 1;
    uint32_t j = h & mask;
    while (tbl[j]) j = (j + 1) & mask;
    return j;
}

static inline bool bytesEq(const char *a, const char *b, uint32_t len) {
    if (len > 16) return memcmp(a, b, len) == 0;
    uint32_t i = 0;
    if (len >= 8) {
        uint64_t x, y;
        memcpy(&x, a, 8);
        memcpy(&y, b, 8);
        if (x != y) return false;
        i = 8;
    }
    if (len - i >= 4) {
        uint32_t x, y;
        memcpy(&x, a + i, 4);
        memcpy(&y, b + i, 4);
        if (x != y) return false;
        i += 4;
    }
    for (; i < len; i++)
        if (a[i] != b[i]) return false;
    return true;
}

static Str *findInterned(Str **tbl, uint32_t cap, uint32_t h, const char *s, uint32_t len) {
    uint32_t mask = cap - 1;
    uint32_t j = h & mask;
    while (tbl[j]) {
        Str *e = tbl[j];
        if (e->hash == h && e->len == len && bytesEq(e->data, s, len)) return e;
        j = (j + 1) & mask;
    }
    return NULL;
}

static void dropDeadInPlace(void) {
    uint32_t w = 0, live = 0;
    for (uint32_t k = 0; k < internListLen; k++) {
        Str *e = internList[k];
        if (!e) continue;
        if (!e->mark) { interned[probeEmpty(interned, internCap, e->hash)] = NULL; continue; }
        internList[w++] = e;
        live++;
    }
    internListLen = w;
    if (live != internCount) {
        // Re-probe every live entry; clearing a slot can break another entry's
        // probe chain, so a plain in-place delete is not safe.
        Str **tbl = calloc(internCap ? internCap : 1, sizeof(Str *));
        if (!tbl) return;   // the stale entries are dead either way
        for (uint32_t k = 0; k < w; k++)
            tbl[probeEmpty(tbl, internCap, internList[k]->hash)] = internList[k];
        free(interned);
        interned = tbl;
        internCount = live;
    }
}

static void rehashInterned(void) {
    uint32_t live = 0;
    for (uint32_t k = 0; k < internListLen; k++)
        if (internList[k] && internList[k]->mark) live++;

    if (live * 2 >= internCap) {
        if (live != internListLen) dropDeadInPlace();
        return;
    }
    uint32_t cap = 256;
    while (cap < live * 4 && cap < internCap) cap *= 2;
    if (cap > internCap) cap = internCap;
    if (cap < 256) cap = 256;

    Str **tbl = calloc(cap, sizeof(Str *));
    if (!tbl) { dropDeadInPlace(); return; }
    uint32_t n = 0, w = 0;
    for (uint32_t k = 0; k < internListLen; k++) {
        Str *e = internList[k];
        if (!e) continue;
        if (!e->mark) { internCount--; continue; }
        tbl[probeEmpty(tbl, cap, e->hash)] = e;
        internList[w++] = e;
        n++;
    }
    internListLen = w;
    free(interned);
    interned = tbl;
    internCap = cap;
    internCount = n;
}

static void sweepInterned(void) {
    if (internCap) rehashInterned();
}

// 64-bit multiply-mix over 8-byte words and a tail, folded to 32 bits.
static uint32_t hashStr(const char *s, uint32_t len) {
    uint64_t h = 0xcbf29ce484222325ULL ^ ((uint64_t)len * 0x9E3779B97F4A7C15ULL);
    uint32_t i = 0;
    while (i + 8 <= len) {
        uint64_t w;
        memcpy(&w, s + i, 8);
        h = (h ^ w) * 0x9E3779B97F4A7C15ULL;
        h ^= h >> 29;
        i += 8;
    }
    if (i < len) {
        uint64_t w = 0;
        memcpy(&w, s + i, len - i);
        h = (h ^ w) * 0x9E3779B97F4A7C15ULL;
    }
    h ^= h >> 33;
    h *= 0xff51afd7ed558ccdULL;
    h ^= h >> 33;
    uint32_t r = (uint32_t)h;
    return r ? r : 1;
}

// An out-of-memory value that allocates nothing.  fail() itself interns its
// message, so newStr's own allocation failure must not go through fail().
static char oomText[] = "out of memory";
typedef struct {
    GCHead head;
    uint32_t len, hash;
    char data[sizeof(oomText)];
} OomStr;
__attribute__((aligned(16)))
static OomStr oomStorage = {
    { O_STR, 0, 0, 0, 0, NULL },
    sizeof(oomText) - 1, 0, "out of memory"
};

__attribute__((noreturn)) static void strOOM(void) {
    throwValue(obj(&oomStorage.head));
}

Value newStr(const char *s, uint32_t len) {
    if (!interned) {
        gcAtShutdown(freeInternTable);
        gcAtSweep(sweepInterned);
    }
    uint32_t h = hashStr(s, len);

    if (internCount * 2 >= internCap) {
        uint32_t cap = internCap ? internCap * 2 : 256;
        Str **tbl = calloc(cap, sizeof(Str *));
        if (!tbl) strOOM();
        for (uint32_t i = 0; i < internCap; i++) {
            if (!interned[i]) continue;
            tbl[probeEmpty(tbl, cap, interned[i]->hash)] = interned[i];
        }
        free(interned);
        interned = tbl;
        internCap = cap;
    }

    Str *found = findInterned(interned, internCap, h, s, len);
    if (found) return obj(found);
    if (!internListReserve()) strOOM();

    Str *s2 = gcAlloc(sizeof(Str) + (size_t)len + 1, O_STR);
    s2->len = len;
    s2->hash = h;
    memcpy(s2->data, s, len);
    s2->data[len] = 0;
    uint32_t i = probeEmpty(interned, internCap, h);
    interned[i] = s2;
    internCount++;
    internList[internListLen++] = s2;
    return obj(s2);
}

Value str(const char *s) { return newStr(s, (uint32_t)strlen(s)); }

static Value oomMessage = NIL;

void strInternOOM(void) {
    if (!isNil(oomMessage)) return;
    oomMessage = newStr(oomText, sizeof(oomText) - 1);
    gcRoot(&oomMessage);
}

// --- conversions -----------------------------------------------------------

static int fmtInt(char *buf, int64_t x) {
    char tmp[24];
    int n = 0;
    bool neg = x < 0;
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
        Str *s = (Str *)asObj(v);
        char *end;
        double d = strtod(s->data, &end);
        if (end != s->data && *end == 0) { *out = numCanonicalDouble(d); return true; }
    }
    if (isKind(v, O_CD)) {
        CData *c = (CData *)asObj(v);
        if (c->ct->ct == CT_STRUCT || c->ct->ct == CT_UNION ||
            c->ct->ct == CT_ARRAY || c->ct->ct == CT_VOID) return false;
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
        Str *s = (Str *)asObj(v);
        *len = s->len;
        return s->data;
    }
    int n;
    if (isNum(v)) {
        double d = asNum(v);
        if (d > -1e14 && d < 1e14) {
            int64_t x = (int64_t)d;
            if ((double)x == d && !(d == 0 && signbit(d))) n = fmtInt(buf, x);
            else n = snprintf(buf, 32, "%.14g", d);
        } else {
            n = snprintf(buf, 32, "%.14g", d);
        }
    } else if (v == NIL) n = snprintf(buf, 32, "nil");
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
    return (Str *)asObj(v);
}

Table *checkTab(Value v, const char *what) {
    if (!isKind(v, O_TAB)) fail(what);
    return (Table *)asObj(v);
}
