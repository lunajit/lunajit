// lj — the C natives; openLibs builds the primitive table, the stdlib publishes what is public.
//
#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"

// Old fixed native result bound; now only a local buffer size (nativeRetCap is authoritative).
#define LJ_NRET 256

Value ljTypeStrs[7];
Value ljObjTypeName[O_VSTRUCT + 1];

static int nativeStringSub(Value *args, int nargs, Value *ret);
static int nativeStringByte(Value *args, int nargs, Value *ret);

NAT(nativeType) {
    RET(0, ljTypeName(ARG(0)));
    return 1;
}
NativeFn ljTypeNativeFn = nativeType;

NAT(nativeRawget) {
    Table *t = checkTab(ARG(0), "rawget expects a table");
    RET(0, tabGet(t, ARG(1)));
    return 1;
}
NAT(nativeRawset) {
    Table *t = checkTab(ARG(0), "rawset expects a table");
    tabSet(t, ARG(1), ARG(2));
    RET(0, obj(t));
    return 1;
}
NAT(nativeRawlen) {
    Value v = ARG(0);
    RET(0, num(isKind(v, O_STR) ? ((Str *)asObj(v))->len
                               : tabLen(checkTab(v, "rawlen expects a table or string"))));
    return 1;
}
NAT(nativeRawequal) {
    Value x = ARG(0), y = ARG(1);
    RET(0, boo(isNum(x) && isNum(y) ? asNum(x) == asNum(y) : x == y));
    return 1;
}

NAT(nativeTostring) {
    Value v = ARG(0);
    Value handler = getmeta(v, MM_TOSTRING);
    if (!isFalsy(handler)) {
        Value arg = v, res = NIL;
        call(handler, &arg, 1, &res, 1);
        RET(0, res);
        return 1;
    }
    if (isKind(v, O_STR)) { RET(0, v); return 1; }
    char buf[32];
    uint32_t len;
    const char *s = toStr(v, buf, &len);
    RET(0, newStr(s, len));
    return 1;
}

NAT(nativeTonumber) {
    Value v = ARG(0);
    double base = isNil(ARG(1)) ? 10 : toNum(ARG(1), "tonumber base must be a number");
    if (base != 10) {
        Str *s = checkStr(v, "tonumber with a base expects a string");
        char *end;
        long l = strtol(s->data, &end, (int)base);
        RET(0, (end != s->data && *end == 0) ? num((double)l) : NIL);
        return 1;
    }
    double d;
    RET(0, coerce(v, &d) ? num(d) : NIL);
    return 1;
}

// The next live hash node at or after `slot`; writes key/value to ret.
static int nextHashNode(Table *t, uint32_t slot, Value *ret) {
    for (; slot <= t->hmask; slot++) {
        Node *n = &t->node[slot];
        if (isNil(n->key) || isNil(n->val) || shadowedHashKey(t, n->key)) continue;
        ret[0] = n->key;
        ret[1] = n->val;
        return 2;
    }
    ret[0] = NIL;
    return 1;
}

// next(t, k): array part, then hash slots, skipping nil-valued entries.
NAT(nativeNext) {
    Table *t = checkTab(ARG(0), "next expects a table");
    Value k = ARG(1);
    uint32_t at = 0;
    if (!isNil(k)) {
        double d = isNum(k) ? asNum(k) : 0;
        uint32_t ai = (uint32_t)d;
        if (ai >= 1 && (double)ai == d && ai <= t->asize) {
            at = ai;
        } else {
            if (!t->node) { RET(0, NIL); return 1; }
            uint32_t slot = (uint32_t)(findNode(t->node, t->hmask, normKey(k)) - t->node);
            return nextHashNode(t, slot + 1, ret);
        }
    }
    for (; at < t->asize; at++) {
        if (isNil(t->arr[at])) continue;
        RET(0, num(at + 1));
        RET(1, t->arr[at]);
        return 2;
    }
    if (t->node) return nextHashNode(t, 0, ret);
    RET(0, NIL);
    return 1;
}

NAT(nativeSetmetatable) {
    Table *t = checkTab(ARG(0), "setmetatable expects a table");
    if (t->tflags & TB_FROZEN) fail("attempt to set a metatable on a frozen table");
    Value meta = ARG(1);
    t->meta = isNil(meta) ? NULL : checkTab(meta, "metatable must be a table or nil");
    gcBarrier(&t->head, meta);
    RET(0, obj(t));
    return 1;
}

NAT(nativeGetmetatable) {
    Value v = ARG(0);
    Table *meta = isKind(v, O_TAB) ? ((Table *)asObj(v))->meta : NULL;
    RET(0, meta ? obj(meta) : NIL);
    return 1;
}

// error(message, level): the thrown value is passed through unchanged, which is
// the VM's long-standing contract (pcall returns exactly what was raised).  The
// level argument is accepted for compatibility and ignored; source positions
// are carried by the traceback, not by rewriting caller-visible messages.
NAT(nativeError) {
    (void)ret;
    throwValue(ARG(0));
    return 0;
}

NAT(nativePcall) {
    if (nargs < 1) fail("pcall expects a function");
    Value fn = args[0];
    int callNargs = nargs - 1;

    int capacity = G.nativeRetCap;
    if (capacity < 2) fail("too many results");
    int innerCap = capacity - 1;

    jmp_buf jb, *prev = G.errJmp;
    Value *savedTop = G.top;
    int savedFrames = G.nframes;
    int savedDepth = G.callDepth;
    int savedRunBase = ljRunBase();
    size_t savedScratch = ljScratchDepth();
    G.errJmp = &jb;
    if (setjmp(jb)) {
        G.errJmp = prev;
        closeUpvals(savedTop);
        G.top = savedTop;
        G.nframes = savedFrames;
        G.frame = savedFrames ? &G.frames[savedFrames - 1] : NULL;
        G.callDepth = savedDepth;
        ljSetRunBase(savedRunBase);
        ljScratchRestore(savedScratch);
        RET(0, FALSE);
        RET(1, G.errValue);
        return 2;
    }
    callDepthEnter();
    int got = callBound(fn, args + 1, callNargs, ret + 1, -1, innerCap);
    callDepthLeave();
    G.errJmp = prev;
    ljScratchRestore(savedScratch);
    RET(0, TRUE);
    return got + 1;
}

NAT(nativeUnpack) {
    Table *t = checkTab(ARG(0), "unpack expects a table");
    double i = isNil(ARG(1)) ? 1 : toNum(ARG(1), "unpack index must be a number");
    double j = isNil(ARG(2)) ? tabLen(t) : toNum(ARG(2), "unpack index must be a number");
    int cap = G.nativeRetCap;
    if (cap < 0) cap = 0;
    int got = 0;
    for (; i <= j; i++) {
        if (got >= cap) fail("too many results");
        RET(got++, tabGet(t, num(i)));
    }
    return got;
}

NAT(nativeSelect) {
    if (nargs < 1) fail("select expects an index");
    Value iv = args[0];
    if (isKind(iv, O_STR) && ((Str *)asObj(iv))->len == 1 &&
        ((Str *)asObj(iv))->data[0] == '#') {
        RET(0, num((double)(nargs - 1)));
        return 1;
    }
    double d = toNum(iv, "select index must be a number");
    int n = nargs - 1;
    if (d < 0) d = (double)n + d + 1;
    if (d < 1 || d > (double)n + 1) fail("select index out of range");
    int first = (int)d;
    int count = n - first + 1;
    if (count < 0) count = 0;
    if (count > G.nativeRetCap) fail("too many results");
    for (int i = 0; i < count; i++) RET(i, args[first + i]);
    return count;
}

static inline double argNum(Value v, const char *what) {
    return isNum(v) ? asNum(v) : toNum(v, what);
}

NAT(nativeStringSub) {
    Str *s = checkStr(ARG(0), "string.sub expects a string");
    double len = s->len;
    double i = isNil(ARG(1)) ? 1 : argNum(ARG(1), "string.sub expects a number");
    double j = isNil(ARG(2)) ? -1 : argNum(ARG(2), "string.sub expects a number");
    if (i < 0) i = len + i + 1;
    if (j < 0) j = len + j + 1;
    if (i < 1) i = 1;
    if (j > len) j = len;
    RET(0, j < i ? newStr("", 0) : newStr(s->data + (int)i - 1, (uint32_t)(j - i + 1)));
    return 1;
}

NAT(nativeStringByte) {

    Str *s = checkStr(ARG(0), "string.byte expects a string");
    double i = isNil(ARG(1)) ? 1 : argNum(ARG(1), "string.byte expects a number");
    double j = isNil(ARG(2)) ? i : argNum(ARG(2), "string.byte expects a number");
    if (i < 0) i = s->len + i + 1;
    if (j < 0) j = s->len + j + 1;
    if (i < 1) i = 1;
    if (j > s->len) j = s->len;
    int cap = G.nativeRetCap;
    if (cap < 0) cap = 0;
    int got = 0;
    for (; i <= j; i++) {
        if (got >= cap) fail("too many results");
        RET(got++, num((uint8_t)s->data[(int)i - 1]));
    }
    return got;
}

NAT(nativeStringChar) {
    char buf[LJ_NRET];
    int len = nargs > LJ_NRET ? LJ_NRET : nargs;
    for (int i = 0; i < len; i++) buf[i] = (char)(int)toNum(args[i], "string.char expects numbers");
    RET(0, newStr(buf, (uint32_t)len));
    return 1;
}

static double floorMod(double a, double b) { return a - floor(a / b) * b; }

static double concatIndex(Value v) {
    double d;
    if (!coerce(v, &d)) fail("table.concat index expects a number");
    return floorMod(d - floorMod(d, 1), 4294967296);
}

static void concatAppend(char **buf, uint64_t *len, uint64_t *cap, const char *src, uint32_t n) {
    if (*len + n > *cap) {
        uint64_t next = *cap;
        while (next < *len + n) next *= 2;
        char *grown = realloc(*buf, (size_t)next);
        if (!grown) fail("out of memory");
        *buf = grown;
        *cap = next;
    }
    memcpy(*buf + *len, src, n);
    *len += n;
}

// Append one table.concat element; non-strings format into elemBuf (32 bytes).
static inline __attribute__((always_inline))
void concatElement(char **buf, uint64_t *len, uint64_t *cap, Value v, char *elemBuf) {
    const char *elem;
    uint32_t elemLength;
    if (isKind(v, O_STR)) {
        Str *s = (Str *)asObj(v);
        elem = s->data;
        elemLength = s->len;
    } else {
        elem = toStr(v, elemBuf, &elemLength);
        if (elemLength >= 32) elemLength = 31;
    }
    concatAppend(buf, len, cap, elem, elemLength);
}

// Pattern scans for the Lua matcher; class ranges arrive packed as byte pairs.
static int packedMatch(const uint8_t *r, uint32_t pairs, uint8_t b, int negated) {
    int hit = 0;
    for (uint32_t i = 0; i < pairs * 2; i += 2)
        if (b >= r[i] && b <= r[i + 1]) { hit = 1; break; }
    return negated ? !hit : hit;
}
static const char *findBytes(const char *h, size_t hn, const char *n, size_t nn) {
    if (!nn) return h;
    if (nn > hn) return NULL;
    const char *p = h, *end = h + hn;
    while ((size_t)(end - p) >= nn) {
        p = memchr(p, (unsigned char)n[0], (size_t)(end - p) - nn + 1);
        if (!p) return NULL;
        if (nn == 1 || memcmp(p + 1, n + 1, nn - 1) == 0) return p;
        p++;
    }
    return NULL;
}
static uint32_t runLength(const uint8_t *d, uint32_t len, uint32_t from,
                          int quant, int neg, const uint8_t *r, uint32_t pairs) {
    uint32_t i = from;
    while (i <= len && packedMatch(r, pairs, d[i - 1], neg)) i++;
    if (quant == 3 && i == from) return 0;
    return i - from;
}
// First match of one item at or after `from`; 0 when there is none.
static int scanItem(const uint8_t *d, uint32_t len, uint32_t from, int quant,
                    int neg, const uint8_t *r, uint32_t pairs, int anchored,
                    uint32_t *f, uint32_t *t) {
    uint32_t pos = from;
    for (;;) {
        if (quant == 2 || quant == 3) {
            uint32_t n = runLength(d, len, pos, quant, neg, r, pairs);
            if (quant == 3 && n == 0) {
                if (anchored) return 0;
                if (++pos > len) return 0;
                continue;
            }
            *f = pos; *t = pos + n - 1; return 1;
        }
        if (pos > len) return 0;
        if (packedMatch(r, pairs, d[pos - 1], neg)) { *f = *t = pos; return 1; }
        if (anchored) return 0;
        pos++;
    }
}
// The stdlib's one scanner entry.  Modes (a number, not a name: a mode string
// costs more than the scan of a short subject):
//   0 run at a position        1 find item (positions)   2 match item (text)
//   3 gmatch token             4 gsub one-byte item       5 gsub literal
// Modes 0..4 read their class/quantifier parameters from one packed string:
// { quantifier, negation, anchored, capture, first, last, ...more ranges },
// built once by the Lua compiler.
static uint32_t unpackScan(Str *scan, int *quant, int *neg, int *anchored,
                           int *capture) {
    if (scan->len < 4) fail("string._scan: bad scan parameters");
    const uint8_t *h = (const uint8_t *)scan->data;
    *quant = h[0];
    *neg = h[1];
    *anchored = h[2];
    *capture = h[3];
    return (scan->len - 4) / 2;
}
NAT(nativeStringScan) {
    if (!isNum(ARG(0))) fail("string._scan: a numeric mode expected");
    int mode = (int)asNum(ARG(0));
    if ((mode == 0 || mode == 1 || mode == 2 || mode == 3) && nargs == 4) {
        Str *s = checkStr(ARG(1), "string._scan expects a string");
        double init = 1;
        if (!isNil(ARG(2))) init = argNum(ARG(2), "string._scan expects a number");
        Str *scan = checkStr(ARG(3), "string._scan expects ranges");
        int quant, neg, anchored, capture;
        uint32_t pairs = unpackScan(scan, &quant, &neg, &anchored, &capture);
        const uint8_t *ranges = (const uint8_t *)scan->data + 4;
        // init normalization lives here: the Lua caller passes it verbatim, so
        // its hot path has no clamp to run.
        if (init < 0) init = (double)s->len + init + 1;
        if (!(init >= 1)) init = 1;
        uint32_t from = (uint32_t)init;
        if (mode == 0) {                                 // run at a position
            uint32_t n = 0;
            if (from <= s->len + 1)
                n = runLength((const uint8_t *)s->data, s->len, from, quant, neg,
                              ranges, pairs);
            if (quant == 3 && n == 0) { RET(0, NIL); return 1; }
            RET(0, num(from));
            RET(1, num((double)(from + n) - 1));
            return 2;
        }
        if (mode == 3 && from > s->len + 1) { RET(0, NIL); return 1; }
        uint32_t f, t;
        if (!scanItem((const uint8_t *)s->data, s->len, from, quant, neg, ranges,
                      pairs, mode == 3 ? 0 : anchored, &f, &t)) {
            // One nil, not no values: the callers tail-return this.
            RET(0, NIL);
            return 1;
        }
        if (mode == 1) {                                 // find positions
            RET(0, num(f));
            RET(1, num(t));
            if (capture) {                               // the capture is the match
                RET(2, newStr(s->data + f - 1, t >= f ? t - f + 1 : 0));
                return 3;
            }
            return 2;
        }
        RET(0, newStr(s->data + f - 1, t >= f ? t - f + 1 : 0));
        if (mode == 3) {                                 // next gmatch position
            RET(1, num(t >= f ? (double)t + 1 : (double)f + 1));
            return 2;
        }
        return 1;                                        // match text
    }
    if (mode == 4 && nargs == 5) {                       // gsub, one byte item
        Str *s = checkStr(ARG(1), "string.gsub expects a string");
        Str *rep = checkStr(ARG(2), "string.gsub expects a string");
        Str *scan = checkStr(ARG(3), "string._scan expects ranges");
        double limit = argNum(ARG(4), "string.gsub expects a number");
        int quant, neg, anchored, capture;
        uint32_t pairs = unpackScan(scan, &quant, &neg, &anchored, &capture);
        (void)quant;
        (void)capture;
        const uint8_t *r = (const uint8_t *)scan->data + 4;
        if (limit == 0) { RET(0, obj(s)); RET(1, num(0)); return 2; }
        const uint8_t *d = (const uint8_t *)s->data, *r0 = r;
        uint32_t len = s->len;
        uint64_t outLen = 0, cap = (uint64_t)len + 16;
        char *out = malloc((size_t)cap);
        if (!out) fail("out of memory");
        uint32_t count = 0, pos = 1;
        while (pos <= len) {
            if ((double)count == limit) break;
            if (packedMatch(r0, pairs, d[pos - 1], neg)) {
                if (rep->len) concatAppend(&out, &outLen, &cap, rep->data, rep->len);
                count++;
            } else if (anchored) break;
            else concatAppend(&out, &outLen, &cap, s->data + pos - 1, 1);
            pos++;
        }
        if (pos <= len) concatAppend(&out, &outLen, &cap, s->data + pos - 1, len - pos + 1);
        if (outLen > 0xFFFFFFFFu) fail("out of memory");
        Value result = newStr(out, (uint32_t)outLen);
        free(out);
        RET(0, result);
        RET(1, num((double)count));
        return 2;
    }
    if (mode == 5 && nargs == 5) {                       // gsub, literal
        Str *s = checkStr(ARG(1), "string.gsub expects a string");
        Str *lit = checkStr(ARG(2), "string.gsub expects a string");
        Str *rep = checkStr(ARG(3), "string.gsub expects a string");
        double limit = argNum(ARG(4), "string.gsub expects a number");
        if (!lit->len) fail("string._scan: empty literal");
        if (limit == 0) { RET(0, obj(s)); RET(1, num(0)); return 2; }
        uint64_t outLen = 0, cap = (uint64_t)s->len + 16;
        char *out = malloc((size_t)cap);
        if (!out) fail("out of memory");
        uint32_t count = 0, last = 1, scan1 = 1;
        while ((double)count != limit && scan1 <= s->len + 1 && lit->len <= s->len - scan1 + 1) {
            const char *base = s->data + scan1 - 1;
            const char *hit = findBytes(base, s->len - scan1 + 1, lit->data, lit->len);
            if (!hit) break;
            uint32_t from = scan1 + (uint32_t)(hit - base), to = from + lit->len - 1;
            if (from > last) concatAppend(&out, &outLen, &cap, s->data + last - 1, from - last);
            if (rep->len) concatAppend(&out, &outLen, &cap, rep->data, rep->len);
            count++; last = to + 1; scan1 = last;
        }
        if (last <= s->len) concatAppend(&out, &outLen, &cap, s->data + last - 1, s->len - last + 1);
        if (outLen > 0xFFFFFFFFu) fail("out of memory");
        Value result = newStr(out, (uint32_t)outLen);
        free(out);
        RET(0, result);
        RET(1, num((double)count));
        return 2;
    }
    fail("string._scan: bad mode or argument count");
    return 0;
}

// The Lua shape-fallback of string._find_plain: a non-string subject or
// pattern, or a fractional init, keeps the pointer route (and its errors).
static Value plainFallback = NIL;
static int plainFallbackRooted;
NAT(nativeSetPlainFallback) {
    (void)ret;
    if (!plainFallbackRooted) {
        gcRoot(&plainFallback);
        plainFallbackRooted = 1;
    }
    plainFallback = ARG(0);
    return 0;
}

// string._find_plain(s, p, init): the literal search of string.find/string.match
// when the pattern has no magic byte.  It is its own entry rather than an _scan
// mode so the hot path pays no mode string and no per-argument re-check; a
// short subject's memmem is cheaper than that dispatch.  Strings with an
// integral (or missing) init are answered here; any other shape goes to the Lua
// fallback, so those calls keep their old behavior.  A miss returns one nil,
// which lets the caller tail-return it.
NAT(nativeFindPlain) {
    Value subjectValue = ARG(0), patternValue = ARG(1), initValue = ARG(2);
    if (isKind(subjectValue, O_STR) && isKind(patternValue, O_STR)) {
        double init = 1;
        int fast = 1;
        if (!isNil(initValue)) {
            if (isNum(initValue)) {
                init = asNum(initValue);
                if (!isfinite(init) || init != floor(init)) fast = 0;
            } else {
                fast = 0;
            }
        }
        if (fast) {
            Str *s = asObj(subjectValue), *p = asObj(patternValue);
            if (!(init >= 1)) {
                if (init < 0) init = (double)s->len + init + 1;
                if (!(init >= 1)) init = 1;
            }
            // Past the subject's end memmem reports no match, while the engine
            // reports an empty match there; find leaves that call to the engine
            // before reaching here.
            if (!(init <= (double)s->len + 1)) { RET(0, NIL); return 1; }
            uint32_t i = (uint32_t)init;
            if (!p->len) { RET(0, num(i)); RET(1, num((double)i - 1)); return 2; }
            if (p->len > s->len - i + 1) { RET(0, NIL); return 1; }
            const char *base = s->data + i - 1;
            const char *hit = findBytes(base, s->len - i + 1, p->data, p->len);
            if (!hit) { RET(0, NIL); return 1; }
            double from = (double)i + (double)(hit - base);
            RET(0, num(from));
            RET(1, num(from + (double)p->len - 1));
            return 2;
        }
    }
    if (isNil(plainFallback)) fail("string.find: no plain fallback");
    return callBound(plainFallback, args, nargs, ret, -1, G.nativeRetCap);
}

NAT(nativeTableConcat) {
    Table *t = checkTab(ARG(0), "table.concat expects a table");
    char sepBuf[32];
    const char *separator = "";
    uint32_t separatorLength = 0;
    Value sep = ARG(1);
    if (isKind(sep, O_STR)) {
        Str *s = (Str *)asObj(sep);
        separator = s->data;
        separatorLength = s->len;
    } else if (!isNil(sep)) {
        separator = toStr(sep, sepBuf, &separatorLength);
    }

    double first = isNil(ARG(2)) ? 1 : concatIndex(ARG(2));
    double last = isNil(ARG(3)) ? tabLen(t) : concatIndex(ARG(3));

    uint64_t length = 0, capacity = 64;
    char *out = malloc((size_t)capacity);
    if (!out) fail("out of memory");
    char elemBuf[32];
    if (first >= 1 && last >= first && last <= (double)t->asize &&
        first == floor(first) && last == floor(last)) {
        uint32_t i = (uint32_t)first, end = (uint32_t)last;
        for (; i <= end; i++) {
            if (i != (uint32_t)first && separatorLength)
                concatAppend(&out, &length, &capacity, separator, separatorLength);
            concatElement(&out, &length, &capacity, t->arr[i - 1], elemBuf);
        }
    } else {
        double index = first;
        if (!(first > last)) {
            for (;;) {
                if (index != first && separatorLength)
                    concatAppend(&out, &length, &capacity, separator, separatorLength);
                concatElement(&out, &length, &capacity, tabGet(t, num(index)), elemBuf);
                index += 1;
                if (!(index <= last)) break;
            }
        }
    }
    if (length > 0xFFFFFFFFu) fail("out of memory");
    Value result = newStr(out, (uint32_t)length);
    free(out);
    RET(0, result);
    return 1;
}

NAT(nativeTableNew) {
    double arrayHint = isNil(ARG(0)) ? 0 : toNum(ARG(0), "table.new expects a number");
    double hashHint = isNil(ARG(1)) ? 0 : toNum(ARG(1), "table.new expects a number");
    RET(0, obj(newTablePrealloc(arrayHint > 0 ? (uint32_t)arrayHint : 0,
                                hashHint > 0 ? (uint32_t)hashHint : 0)));
    return 1;
}

NAT(nativeTableClone) {
    Table *t = checkTab(ARG(0), "table.clone expects a table");
    Table *copy = newTablePrealloc(t->asize, 0);
    if (t->asize) {
        memcpy(copy->arr, t->arr, t->asize * sizeof(Value));
        copy->asize = t->asize;
    }
    if (t->node) {
        for (uint32_t i = 0; i <= t->hmask; i++) {
            if (isNil(t->node[i].key) || isNil(t->node[i].val)) continue;
            if (shadowedHashKey(t, t->node[i].key)) continue;
            tabSet(copy, t->node[i].key, t->node[i].val);
        }
    }
    copy->meta = t->meta;
    RET(0, obj(copy));
    return 1;
}

NAT(nativeTableSeal) {
    Table *t = checkTab(ARG(0), "table.seal expects a table");
    t->tflags |= TB_SEALED;
    RET(0, obj(t));
    return 1;
}

NAT(nativeTableFreeze) {
    Table *t = checkTab(ARG(0), "table.freeze expects a table");
    t->tflags |= TB_FROZEN;
    RET(0, obj(t));
    return 1;
}

NAT(nativeCollectGarbage) {
    Value opt = ARG(0);
    const char *what = "collect";
    if (!isNil(opt)) what = checkStr(opt, "collectgarbage expects a string")->data;
    if (strcmp(what, "collect") == 0) { gcCollect(); RET(0, num(0)); return 1; }
    if (strcmp(what, "count") == 0) {
        RET(0, num((double)gcTotalBytes() / 1024.0));
        return 1;
    }
    if (strcmp(what, "step") == 0) { gcCollect(); RET(0, TRUE); return 1; }
    fail("collectgarbage: invalid option");
}

// setIntrinsic(name, fn): the VM's recognition hooks for ISNEXT/ITERI.
NAT(nativeSetIntrinsic) {
    (void)ret;
    Str *name = checkStr(ARG(0), "setIntrinsic expects a string");
    if (strcmp(name->data, "ipairsAux") == 0) {
        G.ipairsAux = ARG(1);
        return 0;
    }
    if (strcmp(name->data, "next") == 0) {
        G.nextFn = ARG(1);
        return 0;
    }
    fail("setIntrinsic: unknown name");
}

static const struct { const char *lib, *name; NativeFn fn; } NATIVES[] = {
    { NULL, "type", nativeType },
    { NULL, "rawget", nativeRawget },
    { NULL, "rawset", nativeRawset },
    { NULL, "rawlen", nativeRawlen },
    { NULL, "rawequal", nativeRawequal },
    { NULL, "rawtostring", nativeTostring },
    { NULL, "tonumber", nativeTonumber },
    { NULL, "next", nativeNext },
    { NULL, "setmetatable", nativeSetmetatable },
    { NULL, "getmetatable", nativeGetmetatable },
    { NULL, "error", nativeError },
    { NULL, "pcall", nativePcall },
    { NULL, "unpack", nativeUnpack },
    { NULL, "select", nativeSelect },
    { NULL, "setIntrinsic", nativeSetIntrinsic },
    { "string", "sub", nativeStringSub },
    { "string", "_find_plain", nativeFindPlain },
    { "string", "_set_plain", nativeSetPlainFallback },
    { NULL, "_scan", nativeStringScan },
    { "string", "byte", nativeStringByte },
    { "string", "char", nativeStringChar },
    { "table", "concat", nativeTableConcat },
    { "table", "new", nativeTableNew },
    { "table", "clone", nativeTableClone },
    { "table", "seal", nativeTableSeal },
    { "table", "freeze", nativeTableFreeze },
    { NULL, "collectgarbage", nativeCollectGarbage },
    { NULL, "load", nativeLoad },
    { NULL, "loadbc", nativeLoadBc },
    { "ffi", "lib", nativeFfiLib },
    { "ffi", "copy", nativeFfiCopy },
    { "ffi", "fill", nativeFfiFill },
    { "ffi", "fn", nativeFfiFn },
    { "ffi", "cstruct", nativeFfiCStruct },
    { "ffi", "struct", nativeFfiVStruct },
    { "ffi", "union", nativeFfiUnion },
    { "ffi", "array", nativeFfiArray },
    { "ffi", "cast", nativeFfiCast },
    { "ffi", "callback", nativeFfiCallback },
    { "ffi", "freecallback", nativeFfiFreeCallback },
    { "ffi", "gc", nativeFfiGc },
    { "ffi", "sizeof", nativeFfiSizeof },
    { "ffi", "alignof", nativeFfiAlignof },
    { "ffi", "offsetof", nativeFfiOffsetof },
    { "ffi", "typeof", nativeFfiTypeof },
    { "ffi", "string", nativeFfiString },
    { "ffi", "addr", nativeFfiAddr },
};

Value openLibs(void) {
    initMeta();
    strInternOOM();

    static const char *typeNames[7] = {
        "nil", "number", "boolean", "string", "table", "cdata", "function"
    };
    for (int i = 0; i < 7; i++) {
        ljTypeStrs[i] = str(typeNames[i]);
        gcRoot(&ljTypeStrs[i]);
    }
    for (int k = 0; k <= O_VSTRUCT; k++) ljObjTypeName[k] = ljTypeStrs[6];
    ljObjTypeName[O_STR] = ljTypeStrs[3];
    ljObjTypeName[O_TAB] = ljTypeStrs[4];
    ljObjTypeName[O_CD] = ljTypeStrs[5];
    ljObjTypeName[O_CDV] = ljTypeStrs[5];
    ljObjTypeName[O_CT] = ljTypeStrs[5];
    ljObjTypeName[O_VSTRUCT] = ljTypeStrs[5];

    Table *ctypeMeta = newTable();
    Native *constructor = newNative(nativeNewCdata);
    tabSet(ctypeMeta, str("__call"), obj(constructor));
    ctypeMetaTab = obj(ctypeMeta);
    gcRoot(&ctypeMetaTab);
    ctInitBuiltins();

    Table *prims = newTable();
    for (size_t i = 0; i < sizeof NATIVES / sizeof *NATIVES; i++) {
        Native *fn = newNative(NATIVES[i].fn);
        Table *dst = prims;
        Value key;
        if (NATIVES[i].lib) {
            key = str(NATIVES[i].lib);
            Value lib = tabGet(prims, key);
            if (!isKind(lib, O_TAB)) { lib = obj(newTable()); tabSet(prims, key, lib); }
            dst = (Table *)asObj(lib);
        }
        key = str(NATIVES[i].name);
        tabSet(dst, key, obj(fn));
        if (!NATIVES[i].lib && !strcmp(NATIVES[i].name, "next")) G.nextFn = obj(fn);
    }
    Value ffiLib = tabGet(prims, str("ffi"));
    for (int i = 0; i < ctBuiltinCount(); i++)
        tabSet((Table *)asObj(ffiLib), str(ctBuiltinName(i)), obj((void *)ctBuiltin(i)));

#if LJ_OS_WINDOWS
    Value osName = str("windows");
#elif LJ_OS_MACOS
    Value osName = str("macos");
#elif LJ_OS_ANDROID
    Value osName = str("android");
#elif LJ_OS_WASI
    Value osName = str("wasi");
#else
    Value osName = str("linux");
#endif
    tabSet((Table *)asObj(ffiLib), str("os"), osName);

#if LJ_ARCH_X86_64
    Value arch = str("x86_64");
#elif LJ_ARCH_AARCH64
    Value arch = str("aarch64");
#elif LJ_ARCH_RISCV64
    Value arch = str("riscv64");
#else
    Value arch = str("wasm32");
#endif
    tabSet((Table *)asObj(ffiLib), str("arch"), arch);
    return obj(prims);
}
