// lj — the slow paths machine code calls, shared by the interpreter and by
// vm/rt.c (the vm.rt table).  One copy of each body: interp.c gets them as
// file-local inlines that GCC specializes for its one caller (which the
// tier-0/1 instruction counts depend on), and rt.c compiles the same bodies to
// publish their addresses.  Never make these external in interp.c's
// translation unit: that alone costs the interpreter instructions, because GCC
// then drops its .isra clones and reallocates the handlers (vm/jit.c section 4).

#pragma once

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"

// The dispatch helpers are inline fast paths around out-of-line slow ones.
#if defined(__GNUC__)
#define LJ_INLINE __attribute__((always_inline)) inline
#define LJ_NOINLINE __attribute__((noinline))
#else
#define LJ_INLINE inline
#define LJ_NOINLINE
#endif

// Proto.hint bit 31: this site has seen a non-number (src/ops.lua).
#define HNONNUM 0x80000000u

// Proto.hint type mask bits (high 8 bits), shared with src/ops.lua.
#define T_NIL 0x01u
#define T_BOOL 0x02u
#define T_NUM 0x04u
#define T_STR 0x08u
#define T_TAB 0x10u
#define T_FUN 0x20u
#define T_NAT 0x40u
#define T_CD 0x80u

static inline uint32_t typeBit(Value v) {
    if (isNum(v)) return T_NUM;
    if (v == NIL) return T_NIL;
    if (v == FALSE || v == TRUE) return T_BOOL;
    if (isObj(v)) {
        switch (((GCHead *)asObj(v))->kind) {
        case O_STR: return T_STR;
        case O_TAB: return T_TAB;
        case O_CLO: return T_FUN;
        case O_NAT: return T_NAT;
        case O_FFN: return T_FUN;
        case O_CT: case O_CD: case O_CDV: return T_CD;
        default: return 0;
        }
    }
    return 0;
}

static inline void recordTypeIndex(Proto *p, uint32_t i, Value v) {
    if (!G.feedback) return;
    if (p->pflags & PF_NOOPT) return;
    if (G.frame && G.frame->inrbo) return;  // feedback belongs to baseline pcs
    uint32_t bit = typeBit(v) << 24;
    if (!bit) return;
    uint32_t *hp = &p->hint[i], h = *hp;
    if (!(h & bit)) *hp = h | bit;
}


static const int MM_OF_ARITH[] = {
    MM_ADD, MM_SUB, MM_MUL, MM_DIV, MM_IDIV, MM_MOD, MM_POW
};

static inline double modDouble(double x, double y) {
    if (x >= 0.0 && y > 0.0 && x < 9223372036854775808.0 && y < 9223372036854775808.0) {
        int64_t ix = (int64_t)x, iy = (int64_t)y;
        if ((double)ix == x && (double)iy == y) {
            // A power-of-two divisor is a mask; otherwise prefer 32-bit
            // division, which is markedly cheaper than the 64-bit form.
            if ((iy & (iy - 1)) == 0) return (double)(ix & (iy - 1));
            if (ix <= 0xFFFFFFFFLL && iy <= 0xFFFFFFFFLL)
                return (double)((uint32_t)ix % (uint32_t)iy);
            return (double)(ix % iy);
        }
    }
    return x - floor(x / y) * y;
}

static inline double arith(double x, double y, int kind) {
    switch (kind) {
    case A_ADD: return x + y;
    case A_SUB: return x - y;
    case A_MUL: return x * y;
    case A_DIV: return x / y;
    case A_IDIV: return floor(x / y);
    case A_MOD: return modDouble(x, y);
    default: return pow(x, y);
    }
}

static inline Value arithSlow(Proto *p, uint32_t i, int kind, Value x, Value y) {
    if (!G.frame || !G.frame->inrbo) p->hint[i] |= HNONNUM;
    double a, b;
    if (coerce(x, &a) && coerce(y, &b))
        return arithResult(x, y, kind, arith(a, b, kind));
    return metaBin(MM_OF_ARITH[kind], x, y,
                   "attempt to perform arithmetic on a non-number");
}

static inline Value bitSlow(Proto *p, uint32_t i, int op, Value x, Value y) {
    if (!G.frame || !G.frame->inrbo) p->hint[i] |= HNONNUM;
    int64_t a = cdataToI64(x, "attempt to perform bitwise op on a non-number");
    int64_t b = cdataToI64(y, "attempt to perform bitwise op on a non-number");
    int64_t r;
    switch (op) {
    case 0: r = a & b; break;
    case 1: r = a | b; break;
    case 2: r = a ^ b; break;
    case 3: r = (int64_t)((uint64_t)a << (b & 63)); break;
    case 4: r = (int64_t)((uint64_t)a >> (b & 63)); break;
    default: r = a >> (b & 63); break;
    }
    return bitResult(x, y, r);
}

// `x == y` with Lua semantics: IEEE numbers, identity, cdata coercion, then
// __eq.  Cold paths only; the caller keeps pc saved.
static LJ_NOINLINE bool valueEqSlow(Value x, Value y) {
    if (isCdata(x) || isCdata(y)) {
        int r = cdataCompare(x, y, CDATA_CMP_EQ);
        if (r >= 0) return r != 0;
        double a, b;
        if (coerce(x, &a) && coerce(y, &b)) return a == b;
    }
    if (isKind(x, O_TAB) && isKind(y, O_TAB)) {
        Value h = getmeta(x, MM_EQ);
        if (!isNil(h)) return !isFalsy(call1(h, x, y));
    }
    return false;
}

static LJ_INLINE bool valueEq(Value x, Value y) {
    if (isNum(x) && isNum(y)) return asNum(x) == asNum(y);
    if (x == y) return true;
    return valueEqSlow(x, y);
}

static inline bool valueLt(Value x, Value y) {
    if (isNum(x) && isNum(y)) return asNum(x) < asNum(y);
    if (isKind(x, O_STR) && isKind(y, O_STR)) {
        Str *a = (Str *)asObj(x), *b = (Str *)asObj(y);
        int d = memcmp(a->data, b->data, a->len < b->len ? a->len : b->len);
        return d ? d < 0 : a->len < b->len;
    }
    if (isCdata(x) || isCdata(y)) {
        int r = cdataCompare(x, y, CDATA_CMP_LT);
        if (r >= 0) return r != 0;
    }
    double a, b;
    if (coerce(x, &a) && coerce(y, &b)) return a < b;
    return !isFalsy(metaBin(MM_LT, x, y, "attempt to compare incompatible values"));
}

// A native <=, and __le falls back to not (y < x) only when no __le exists.
static inline bool valueLe(Value x, Value y) {
    if (isNum(x) && isNum(y)) return asNum(x) <= asNum(y);
    if (isKind(x, O_STR) && isKind(y, O_STR)) {
        Str *a = (Str *)asObj(x), *b = (Str *)asObj(y);
        int d = memcmp(a->data, b->data, a->len < b->len ? a->len : b->len);
        return d ? d < 0 : a->len <= b->len;
    }
    if (isCdata(x) || isCdata(y)) {
        int r = cdataCompare(x, y, CDATA_CMP_LE);
        if (r >= 0) return r != 0;
    }
    double a, b;
    if (coerce(x, &a) && coerce(y, &b)) return a <= b;
    Value h = getmeta(x, MM_LE);
    if (isNil(h)) h = getmeta(y, MM_LE);
    if (isNil(h))
        return !isFalsy(metaBin(MM_LT, y, x, "attempt to compare incompatible values"));
    return !isFalsy(call1(h, x, y));
}

static inline int cmpSlow(int op, Value x, Value y) {
    switch (op) {
    case 0: return valueLt(x, y);       // <
    case 1: return !valueLt(x, y);      // >= is not <
    case 2: return valueLe(x, y);       // <=
    case 3: return !valueLe(x, y);      // > is not <=
    case 4: return valueEq(x, y);       // ==
    default: return !valueEq(x, y);     // ~=
    }
}

static Value concatValues(Value x, Value y) {
    char xbuf[32], ybuf[32];
    uint32_t xlen, ylen;
    if ((!isNum(x) && !isKind(x, O_STR) && !isKind(x, O_CD)) ||
        (!isNum(y) && !isKind(y, O_STR) && !isKind(y, O_CD)))
        return metaBin(MM_CONCAT, x, y, "attempt to concatenate a non-string value");
    const char *xs = toStr(x, xbuf, &xlen), *ys = toStr(y, ybuf, &ylen);
    char small[64];
    char *buf = xlen + ylen + 1 <= sizeof small ? small : malloc((size_t)xlen + ylen + 1);
    if (!buf) fail("out of memory");
    memcpy(buf, xs, xlen);
    memcpy(buf + xlen, ys, ylen);
    Value v = newStr(buf, xlen + ylen);
    if (buf != small) free(buf);
    return v;
}

// R[a] = R[b] .. ... .. R[c]; plain values make one allocation, otherwise the
// operands fold right-to-left so metamethods see Lua's order.
static Value concatRange(Proto *p, uint32_t hint, Value *base, uint32_t b, uint32_t c) {
    int n = (int)c - (int)b + 1;
    if (n <= 0) return newStr("", 0);
    if (n == 2 && isKind(base[b], O_STR) && isKind(base[c], O_STR)) {
        Str *x = (Str *)asObj(base[b]), *y = (Str *)asObj(base[c]);
        uint32_t lx = x->len, ly = y->len;
        if ((uint64_t)lx + ly < 128) {
            char buf[128];
            for (uint32_t i = 0; i < lx; i++) buf[i] = x->data[i];
            for (uint32_t i = 0; i < ly; i++) buf[lx + i] = y->data[i];
            return newStr(buf, lx + ly);
        }
    }
    int plain = 1;
    size_t total = 0;
    for (int i = 0; i < n; i++) {
        Value v = base[b + i];
        if (isKind(v, O_STR)) total += ((Str *)asObj(v))->len;
        else if (isNum(v)) total += 24;
        else { plain = 0; break; }
        if (total > (1u << 26)) { plain = 0; break; }
    }
    if (plain) {
        char small[128];
        char *buf = total + 1 <= sizeof small ? small : malloc(total + 1);
        if (!buf) fail("out of memory");
        size_t at = 0;
        for (int i = 0; i < n; i++) {
            Value v = base[b + i];
            if (isKind(v, O_STR)) {
                Str *s = (Str *)asObj(v);
                memcpy(buf + at, s->data, s->len);
                at += s->len;
            } else {
                char nb[32];
                uint32_t len;
                const char *txt = toStr(v, nb, &len);
                memcpy(buf + at, txt, len);
                at += len;
            }
        }
        Value out = newStr(buf, (uint32_t)at);
        if (buf != small) free(buf);
        return out;
    }
    (void)p; (void)hint;
    Value acc = base[c];
    for (int i = n - 2; i >= 0; i--) acc = concatValues(base[b + i], acc);
    return acc;
}

static Value lenValue(Value x) {
    if (isKind(x, O_STR)) return num(((Str *)asObj(x))->len);
    Value h = getmeta(x, MM_LEN);
    if (!isNil(h)) return call1(h, x, x);
    if (isKind(x, O_TAB)) return num(tabLen((Table *)asObj(x)));
    fail("attempt to get length of a non-string/table value");
    return NIL;
}

// A `ffi.ptr(ffi.u8)` indexed by an integer reads one byte with no CDataRef allocation.
static inline bool getByteCdata(Value t, Value k, Value *out) {
    if (!isKind(t, O_CD) || !isNum(k)) return false;
    CData *cdata = (CData *)asObj(t);
    const CType *ct = cdata->ct;
    if (!ct || ct->ct != CT_PTR || !ct->base || ct->base->ct != CT_U8) return false;
    double d = asNum(k);
    if (!(d >= 0 && d < 9007199254740992.0)) return false;
    int64_t i = (int64_t)d;
    if ((double)i != d) return false;
    void *p;
    memcpy(&p, cdata->data, sizeof p);
    *out = num((double)((const uint8_t *)p)[i]);
    return true;
}

static LJ_INLINE Value getIndex(Value t, Value k) {
    if (isKind(t, O_TAB)) {
        Table *tab = (Table *)asObj(t);
        Value v = tabGetRaw(tab, k);
        if (!isNil(v) || !tab->meta) return v;
        // One-level __index chain (old getTabFast's instance -> class shape).
        Value h = getmeta(t, MM_INDEX);
        if (isNil(h)) return NIL;
        if (isKind(h, O_TAB)) {
            Table *it = (Table *)asObj(h);
            v = tabGetRaw(it, k);
            if (!isNil(v) || !it->meta) return v;
        }
        if (isKind(h, O_CLO) || isKind(h, O_NAT) || isKind(h, O_FFN))
            return call1(h, t, k);
    } else if (isCdata(t)) {
        Value v;
        if (getByteCdata(t, k, &v)) return v;
    }
    return tableIndex(t, k);
}

static LJ_INLINE bool setIndexFast(Value t, Value k, Value v) {
    if (!isKind(t, O_TAB)) return false;
    Table *tab = (Table *)asObj(t);
    if (tab->meta || tab->tflags) return false;
    uint32_t ai;
    if (!arrayKey(k, &ai)) return false;
    if (ai <= tab->asize) { tableStore(tab, &tab->arr[ai - 1], v); return true; }
    // Append inside the current array capacity: no tabSet, no rehash.
    if (ai == tab->asize + 1 && !isNil(v) && ai <= tab->acap) {
        tableStore(tab, &tab->arr[ai - 1], v);
        tab->asize = ai;
        return true;
    }
    return false;
}

static LJ_INLINE void setIndex(Value t, Value k, Value v) {
    if (isKind(t, O_TAB)) {
        Table *tab = (Table *)asObj(t);
        if (!tab->meta && !tab->tflags) {
            tabSet(tab, k, v);
            return;
        }
    }
    newindex(t, k, v);
}

// Constant-string get/set with the per-pc slot cache; hits are revalidated.
// The _H forms let an RBO frame use its ownership hint array.
// One specialized ITERN/ITERI step, shared by the interpreter's handlers and
// by machine code (vm/rt.c).  Returns 0 when this is not the specialized shape
// and the caller must run the generic ITERC path - no register is written in
// that case - 1 when it stepped and found a pair, 2 when the iteration ended.
// R[a-3..a-1] are f, state and control; the step writes R[a], R[a+1] and the
// new control in R[a-1] exactly like L_ITERN/L_ITERI.
static LJ_INLINE int iterN(Value *base, uint32_t a) {
    Value tv = base[a - 2];
    if (!isKind(tv, O_TAB)) return 0;
    Table *t = (Table *)asObj(tv);
    Value cv = base[a - 1];
    if (!isNil(cv) && !isNum(cv)) return 0;
    uint32_t ctrl = isNil(cv) ? 0 : (uint32_t)asNum(cv);
    uint32_t i = ctrl + 1;
    if (i < 1) i = 1;
    uint32_t nextctrl = ctrl;
    Value key = NIL, val = NIL;
    int found = 0;
    for (; i <= t->asize; i++) {
        Value v = t->arr[i - 1];
        if (!isNil(v)) { key = num(i); val = v; nextctrl = i; found = 1; break; }
    }
    if (!found && t->node) {
        uint32_t j = i > t->asize ? (i - t->asize - 1) : 0;
        for (; j <= t->hmask; j++) {
            Node *n = &t->node[j];
            if (!isNil(n->key) && !isNil(n->val) && !shadowedHashKey(t, n->key)) {
                key = n->key;
                val = n->val;
                nextctrl = t->asize + 1 + j;
                found = 1;
                break;
            }
        }
    }
    if (!found) {
        base[a] = NIL;
        base[a + 1] = NIL;
        return 2;
    }
    base[a] = key;
    base[a + 1] = val;
    base[a - 1] = num((double)nextctrl);
    return 1;
}

// ITERI's step.  getIndex may raise; the caller has already stored Frame.pc.
static LJ_INLINE int iterI(Value *base, uint32_t a) {
    Value tv = base[a - 2];
    Value cv = base[a - 1];
    if (!isKind(tv, O_TAB)) return 0;
    if (!isNil(cv) && !isNum(cv)) return 0;
    double i = (isNil(cv) ? 0 : asNum(cv)) + 1;
    Value v = getIndex(tv, num(i));
    if (isNil(v)) {
        base[a] = NIL;
        base[a + 1] = NIL;
        return 2;
    }
    base[a] = num(i);
    base[a + 1] = v;
    base[a - 1] = num(i);
    return 1;
}

static LJ_NOINLINE Value getStrHintSlow(Proto *p, uint32_t *hint, uint32_t i, Value t, Value key) {
    uint32_t h = hint[i];
    if (isKind(t, O_TAB)) {
        Table *tab = (Table *)asObj(t);
        Value v = tabGetRaw(tab, key);
        if (!isNil(v) || !tab->meta) {
            if (!isNil(v) && tab->node) {
                Node *n = findNode(tab->node, tab->hmask, key);
                if (n->key == key && !isNil(n->val))
                    hint[i] = (h & 0xFF000000u) | (uint32_t)(n - tab->node + 1);
            }
            recordTypeIndex(p, i, v);
            return v;
        }
        // One-level __index table, the instance -> class shape.
        Value mm = getmeta(t, MM_INDEX);
        if (isNil(mm)) { recordTypeIndex(p, i, NIL); return NIL; }
        if (isKind(mm, O_TAB)) {
            Table *it = (Table *)asObj(mm);
            v = tabGetRaw(it, key);
            if (!isNil(v) || !it->meta) { recordTypeIndex(p, i, v); return v; }
        }
        if (isKind(mm, O_CLO) || isKind(mm, O_NAT) || isKind(mm, O_FFN)) {
            v = call1(mm, t, key);
            recordTypeIndex(p, i, v);
            return v;
        }
    }
    Value v = tableIndex(t, key);
    if (isKind(t, O_TAB)) {
        Table *tab = (Table *)asObj(t);
        if (tab->node) {
            Node *n = findNode(tab->node, tab->hmask, key);
            if (n->key == key && !isNil(n->val))
                hint[i] = (h & 0xFF000000u) | (uint32_t)(n - tab->node + 1);
        }
    }
    recordTypeIndex(p, i, v);
    return v;
}

static LJ_INLINE Value getStrHint(Proto *p, uint32_t *hint, uint32_t i, Value t, Value key) {
    uint32_t h = hint[i];
    if (isKind(t, O_TAB)) {
        Table *tab = (Table *)asObj(t);
        uint32_t slot = h & 0xFFFFFFu;
        if (slot && tab->node && slot - 1 <= tab->hmask) {
            Node *n = &tab->node[slot - 1];
            if (n->key == key && !isNil(n->val)) {
                recordTypeIndex(p, i, n->val);
                return n->val;
            }
        }
    }
    return getStrHintSlow(p, hint, i, t, key);
}

static LJ_NOINLINE void setStrHintSlow(Proto *p, uint32_t *hint, uint32_t i, Value t, Value key, Value v) {
    (void)p;
    uint32_t h = hint[i];
    if (isKind(t, O_TAB)) {
        Table *tab = (Table *)asObj(t);
        uint32_t slot = h & 0xFFFFFFu;
        if ((tab->tflags & (TB_SEALED | TB_FROZEN)) == 0) {
            if (slot && tab->node && slot - 1 <= tab->hmask) {
                Node *n = &tab->node[slot - 1];
                if (n->key == key && !isNil(n->val)) {
                    tableStore(tab, &n->val, v);
                    if (key == mmName[MM_INDEX]) tab->mmindex = v;
                    return;
                }
            }
            if (!tab->meta) {
                tabSet(tab, key, v);
                if (tab->node) {
                    Node *n = findNode(tab->node, tab->hmask, key);
                    if (n->key == key && !isNil(n->val))
                        hint[i] = (h & 0xFF000000u) | (uint32_t)(n - tab->node + 1);
                }
                return;
            }
        }
    }
    newindex(t, key, v);
}

static LJ_INLINE void setStrHint(Proto *p, uint32_t *hint, uint32_t i, Value t, Value key, Value v) {
    uint32_t h = hint[i];
    if (isKind(t, O_TAB)) {
        Table *tab = (Table *)asObj(t);
        if ((tab->tflags & (TB_SEALED | TB_FROZEN)) == 0) {
            uint32_t slot = h & 0xFFFFFFu;
            if (slot && tab->node && slot - 1 <= tab->hmask) {
                Node *n = &tab->node[slot - 1];
                if (n->key == key && !isNil(n->val)) {
                    tableStore(tab, &n->val, v);
                    if (key == mmName[MM_INDEX]) tab->mmindex = v;
                    return;
                }
            }
            if (!tab->meta) {
                tabSet(tab, key, v);
                if (tab->node) {
                    Node *n = findNode(tab->node, tab->hmask, key);
                    if (n->key == key && !isNil(n->val))
                        hint[i] = (h & 0xFF000000u) | (uint32_t)(n - tab->node + 1);
                }
                return;
            }
        }
    }
    setStrHintSlow(p, hint, i, t, key, v);
}

