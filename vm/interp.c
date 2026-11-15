// lj — the T0 interpreter: computed-goto dispatch; frames in G.stack; hint ICs in Proto.hint.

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

#define T_NIL 0x01u
#define T_BOOL 0x02u
#define T_NUM 0x04u
#define T_STR 0x08u
#define T_TAB 0x10u
#define T_FUN 0x20u
#define T_NAT 0x40u
#define T_CD 0x80u
#define HNONNUM 0x80000000u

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


// arithResult/bitResult index: ADD, SUB, MUL, DIV, IDIV, MOD, POW (A_* in lj.h).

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

static LJ_NOINLINE void recordTypeAt(Proto *p, const uint32_t *at, Value v) {
    if (p->pflags & PF_NOOPT) return;
    Frame *fr = G.frame;
    if (fr && fr->inrbo) return;
    uint32_t i = (uint32_t)(at - p->code);
    uint32_t bit = typeBit(v) << 24;
    if (!bit) return;
    uint32_t *hp = &p->hint[i], h = *hp;
    if (!(h & bit)) *hp = h | bit;
}
// The flag is global, so a declined proto must also be filtered here: it keeps
// executing at tier 1 and would otherwise enter the outlined collector on every
// table get / upvalue read.  recordTypeAt re-checks; this only saves the call.
#define recordType(p, at, v) do { \
    if (__builtin_expect(G.feedback, 0) && !((p)->pflags & PF_NOOPT)) \
        recordTypeAt((p), (at), (v)); \
} while (0)

static LJ_NOINLINE void callSiteAt(Proto *p, const uint32_t *at, Value fn) {
    if (p->pflags & PF_NOOPT || !p->cfb) return;
    Frame *fr = G.frame;
    if (fr && fr->inrbo) return;
    uint32_t ci = p->hint[(uint32_t)(at - p->code)] & 0xFFFFFFu;
    if (ci < p->ncallsites) {
        Value prev = p->cfb[ci];
        if (prev != fn) p->cfb[ci] = isNil(prev) ? fn : FALSE;
    }
}
#define callSite(p, at, fn) do { \
    if (__builtin_expect(G.feedback, 0) && !((p)->pflags & PF_NOOPT)) \
        callSiteAt((p), (at), (fn)); \
} while (0)

void interpMarkRoots(void) {
    // Scan every live frame's window: G.top can sit below a caller's end.
    Value *end = G.top;
    for (int i = 0; i < G.nframes; i++) {
        Frame *fr = &G.frames[i];
        uint32_t fsz = fr->inrbo && fr->rbo ? fr->rbo->framesize : fr->cl->p->framesize;
        Value *fend = fr->base + fsz;
        if (fend > end) end = fend;
    }
    if (end > G.stack + LJ_STACK) end = G.stack + LJ_STACK;
    for (Value *v = G.stack; v < end; v++) gcMarkValue(*v);
    for (int i = 0; i < G.nframes; i++) gcMarkObj(G.frames[i].cl);
    gcMarkValue(G.globals);
    gcMarkValue(G.nextFn);
    gcMarkValue(G.ipairsAux);
    gcMarkValue(G.compilerFn);
    gcMarkValue(G.errValue);
    gcMarkValue(G.vmTable);
    gcMarkValue(G.optHook);
    gcMarkValue(G.optLog);
    gcMarkValue(G.jitHook);
    for (int i = 0; i < 10; i++) gcMarkValue(G.intrFns[i]);
    for (Upval *u = G.openupval; u; u = u->next) gcMarkObj(u);
}

// The osr pair whose baseline body start is basePc, or -1.  Pairs are strictly
// ascending in both fields (vm.install), so the scan can stop early.
static int32_t osrIndex(Rbo *r, uint32_t basePc) {
    if (!r || !r->osr) return -1;
    for (uint32_t i = 0; i < r->nosr; i++) {
        uint32_t b = r->osr[i * 2];
        if (b == basePc) return (int32_t)i;
        if (b > basePc) break;
    }
    return -1;
}

// The RBO entry (the preheader) for a baseline body start, or NULL.
static const uint32_t *osrTarget(Proto *p, uint32_t basePc) {
    int32_t i = osrIndex(p->rbo, basePc);
    return i < 0 ? NULL : p->rbo->code + p->rbo->osr[i * 2 + 1];
}

// The machine entry for osr pair i, or NULL when that loop stays interpreted.
static void *osrMc(Rbo *r, int32_t i) {
    return i < 0 || !r->mosr ? NULL : r->mosr[i];
}

// Leave RBO at the map-linked baseline pc.  A guard miss keeps the program
// installed; the 33rd miss retires it and re-arms the hot counter, and the
// third retirement gives up on the proto.
static void rboDeopt(Frame *f, uint32_t rpc) {
    Proto *p = f->cl->p;
    Rbo *r = f->rbo;
    uint32_t bpc = r->map[rpc] & 0x7FFFFFFFu;
    f->pc = p->code + bpc;
    f->inrbo = 0;
    f->rbo = NULL;
    G.top = f->base + p->framesize;
    r->deopts++;
    if (G.jitLog) {
        unsigned line = p->lines && bpc < p->ncode ? p->lines[bpc] : 0;
        fprintf(stderr, "deopt %s:%u rbopc=%u\n", p->name ? p->name->data : "?", line, rpc);
    }
    if (r->deopts <= 32) return;
    if (p->rbo == r) {
        p->rbo = NULL;
        r->prev = p->rboOld;
        p->rboOld = r;
        p->pflags &= (uint8_t)~PF_NOLATCH;  // a fresh Rbo decides again
        if (p->recompiles < 255) p->recompiles++;
        if (p->recompiles >= 3) p->pflags |= PF_NOOPT;
        else {
            int32_t h = G.hot > 0 ? G.hot : 128;
            for (int i = 0; i < p->recompiles && h < (1 << 29); i++) h <<= 1;
            p->hot = h;
        }
    }
}

void tierUp(Proto *p, const uint32_t *pc) {
    // Feedback is armed by the hot countdown of the proto about to tier up.
    // The optimizer bundle and its hook are Lua and push frames of their own,
    // so they can re-arm it; a declined proto that left the flag set would pay
    // an outlined collector on every table get / upvalue read for the rest of
    // the process.  Every exit below either leaves this clear or follows a run
    // of Lua code with a fresh clear of its own.
    G.feedback = 0;
    if (G.tierPaused) return;
    if (p->pflags & PF_NOOPT) return;
    // The triggering pc is an RBO word when the Rbo is installed, a baseline
    // word otherwise; both are logged through the baseline line table.
    Rbo *r0 = p->rbo;
    uintptr_t ad = (uintptr_t)pc;
    uint32_t at = 0;
    if (r0 && ad - (uintptr_t)r0->code < (uintptr_t)r0->ncode * sizeof(uint32_t))
        at = r0->map[(uint32_t)(ad - (uintptr_t)r0->code) / sizeof(uint32_t)] & 0x7FFFFFFFu;
    else if (ad - (uintptr_t)p->code < (uintptr_t)p->ncode * sizeof(uint32_t))
        at = (uint32_t)(ad - (uintptr_t)p->code) / sizeof(uint32_t);
    if (r0) {
        // Tier 2: the second hot counter expired inside RBO code.  A hook
        // already running higher on this stack (G.tierBusy) is never
        // re-entered, exactly like the tier-1 path.
        if (G.tier >= 2 && !G.tierBusy) ljJitTierUp(p, at);
        return;
    }
    volatile unsigned line = p->lines && at < p->ncode ? p->lines[at] : 0;
    if (G.tier < 1) { p->pflags |= PF_NOOPT; G.feedback = 0; return; }
    if (G.tierBusy) return;  // hook is already running higher on this stack
    int ready = 1;
    const char *why = NULL;
    if (G.optState == 0) {
        // The bundle itself runs Lua; its frames must start above this frame's
        // live registers, not at a G.top left low by an earlier call.
        Value *ot = G.top;
        uint32_t fs = G.frame->inrbo && G.frame->rbo
                    ? G.frame->rbo->framesize : G.frame->cl->p->framesize;
        if (G.frame->base + fs > G.top) G.top = G.frame->base + fs;
        loadOptBundle();
        G.feedback = 0;  // the bundle's own frames ran Lua and may have set it
        G.top = ot;
    }
    if (G.optState != 1) { ready = 0; why = "opt bundle missing"; }
    else if (isNil(G.optHook)) { ready = 0; why = "no hook"; }
    if (!ready) {
        if (G.jitLog) fprintf(stderr, "rbo fail %s:%u %s\n", p->name ? p->name->data : "?", line, why);
        p->pflags |= PF_NOOPT;
        G.feedback = 0;
        return;
    }

    // The hook (and the bundle itself) must not leave the interpreter halfway
    // through a frame: save everything a Lua call can disturb.
    jmp_buf jb, *prev = G.errJmp;
    Value *savedTop = G.top;
    Frame *savedFrame = G.frame;
    // A hot back-edge may have G.top below the loop's live registers (the
    // result convention of an earlier call); the hook's frame must start
    // above them or it would overwrite loop state.
    uint32_t sfsz = savedFrame->inrbo && savedFrame->rbo
                  ? savedFrame->rbo->framesize : savedFrame->cl->p->framesize;
    if (savedFrame->base + sfsz > G.top) G.top = savedFrame->base + sfsz;
    int savedFrames = G.nframes, savedDepth = G.callDepth;
    size_t savedScratch = ljScratchDepth();
    Value savedErr = G.errValue;
    G.errValue = NIL;
    G.optLog = NIL;
    G.errJmp = &jb;
    G.tierBusy = 1;
    int ok = 0;
    Value args[2] = { obj(G.frame->cl), num((double)at) };
    Value hookRes = NIL;
    if (!setjmp(jb)) {
        callBound(G.optHook, args, 2, &hookRes, 1, 1);
        ok = 1;
    } else {
        G.errValue = NIL;
    }
    G.errJmp = prev;
    G.tierBusy = 0;
    G.feedback = 0;  // the hook ran Lua and may have re-armed collection
    G.top = savedTop;
    G.frame = savedFrame;
    G.nframes = savedFrames;
    G.callDepth = savedDepth;
    ljScratchRestore(savedScratch);
    G.errValue = savedErr;
    if (!ok) {
        if (G.jitLog) fprintf(stderr, "rbo fail %s:%u error\n", p->name ? p->name->data : "?", line);
        p->pflags |= PF_NOOPT;
        G.feedback = 0;
        return;
    }
    if (!p->rbo) {
        const char *reason = !isNil(G.optLog) && isKind(G.optLog, O_STR)
                           ? ((Str *)asObj(G.optLog))->data : "no install";
        if (G.jitLog) fprintf(stderr, "rbo fail %s:%u %s\n", p->name ? p->name->data : "?", line, reason);
        p->pflags |= PF_NOOPT;
        G.feedback = 0;
        return;
    }
    if (G.jitLog) fprintf(stderr, "rbo ok %s:%u\n", p->name ? p->name->data : "?", line);
    // Tier 2 arms the second counter; below it (or once the Rbo is compiled or
    // declined) a back-edge has nothing to do, so the LATCH is one test.
    p->hot = G.tier >= 2 ? G.hot2 : (1 << 30);
    if (G.tier >= 2) p->pflags &= (uint8_t)~PF_NOLATCH;
    else p->pflags |= PF_NOLATCH;
}

static LJ_NOINLINE void pushFrameTier(Proto *p, Frame *f, Value *base) {
    int32_t h = --p->hot;
    if (G.tier && h <= LJ_FEEDBACK_WINDOW) G.feedback = 1;
    if (h <= 0) tierUp(p, p->code);
    if (p->rbo) {
        Rbo *r = p->rbo;
        if (base + r->framesize > G.stack + LJ_STACK) fail("stack overflow");
        // 2 = "in RBO code with a machine entry pending": the dispatcher turns
        // it into 1 and enters r->mcode (vm/jit.c section 7).
        f->inrbo = r->mcode ? 2 : 1;
        f->rbo = r;
        f->pc = r->code;
        f->framesize = r->framesize;
        G.top = base + r->framesize;
    }
}


static LJ_INLINE void pushFrame(Closure *cl, Value *func, int nargs, int32_t nres) {
    Proto *p = cl->p;
    if (G.nframes >= LJ_MAXFRAMES) fail("stack overflow");
    int need = 1 + nargs + (int)p->framesize;
    if (func + need > G.stack + LJ_STACK) fail("stack overflow");

    Value *base;
    if (p->isvararg) {
        // PUC 5.1 vararg layout: actuals stay put, fixed params are copied
        // above them, and registers start after that.
        int actual = nargs;
        if (actual < p->numparams) {
            for (int i = actual; i < p->numparams; i++) func[1 + i] = NIL;
            actual = p->numparams;
        }
        base = func + 1 + actual;
        if (base + p->framesize > G.stack + LJ_STACK) fail("stack overflow");
        for (int i = 0; i < p->numparams; i++) base[i] = func[1 + i];
    } else {
        base = func + 1;
        for (int i = nargs; i < p->numparams; i++) base[i] = NIL;
    }
    if (base + p->framesize > G.stack + LJ_STACK) fail("stack overflow");

    Frame *f = &G.frames[G.nframes++];
    f->cl = cl;
    f->pc = p->code;
    f->base = base;
    f->func = func;
    f->nres = nres;
    f->inrbo = 0;
    f->framesize = p->framesize;
    G.frame = f;
    G.top = base + p->framesize;

    if (!(p->pflags & PF_NOOPT)) pushFrameTier(p, f, base);
}

int ljRunFrame(Closure *cl, Value *func, int nargs, int32_t nres) {
    int baseFrames = G.nframes;
    pushFrame(cl, func, nargs, nres);
    return interpLoop(baseFrames);
}

// One sorted list, descending by stack address; one compare decides whether anything closes.
static inline void closeAt(Value *level) {
    if (G.openupval && G.openupval->v >= level) closeUpvals(level);
}

// Finish a returning frame: move n results to func+1, pad/truncate to the
// requested count, and make the caller current.  Returns 1 at the C entry.
static LJ_INLINE int finishFrame(Value *src, int n, int baseFrames) {
    Frame *f = G.frame;
    Value *func = f->func;
    int32_t want = f->nres;
    if (src != func && n > 0) memmove(func, src, (size_t)n * sizeof(Value));
    G.nframes--;
    if (G.nframes == baseFrames) {
        G.frame = G.nframes ? &G.frames[G.nframes - 1] : NULL;
        if (want >= 0) for (int i = n; i < want; i++) func[i] = NIL;
        G.top = func + (want >= 0 && n < want ? want : n);
        if (!G.nframes) gcDrainFinalizers();
        return 1;
    }
    Frame *caller = &G.frames[G.nframes - 1];
    G.frame = caller;
    uint32_t cfsz = caller->framesize;
    if (want >= 0) {
        for (int i = n; i < want; i++) func[i] = NIL;
        G.top = caller->base + cfsz;
    } else {
        G.top = func + n;
    }
    // Fixed one-result CALL feedback in the caller's hint slot.
    if (G.feedback && !caller->inrbo && caller->pc &&
        !(caller->cl->p->pflags & PF_NOOPT) &&
        (int)(caller->pc - caller->cl->p->code) >= 0) {
        uint32_t ins = *caller->pc;
        if ((ins & 0xFF) == OP_CALL && ((ins >> 24) & 0xFF) == 2)
            recordType(caller->cl->p, caller->pc, func[0]);
    }
    return 0;
}

// ---- phase 6: the helpers machine code calls (vm/jit.c section 4) ---------

// The hot helpers above stay file-local (GCC inlines and specializes them for
// the interpreter, which the tier-0/1 instruction counts depend on) and are
// reached through these one-line wrappers, which are what vm.rt publishes.
// concatRange and bitSlow are deliberately absent: exposing them costs the
// interpreter ten instructions per CAT and one per BIT (GCC drops its .isra
// clone / reallocates the handler), so machine code calls bitResult (already
// external) for the int64 result and exits at CAT instead.
Value ljRtArith(Proto *p, uint32_t i, int kind, Value x, Value y) {
    return arithSlow(p, i, kind, x, y);
}
int ljRtCmp(int op, Value x, Value y) { return cmpSlow(op, x, y); }
Value ljRtIndex(Value t, Value k) { return getIndex(t, k); }
void ljRtNewindex(Value t, Value k, Value v) { setIndex(t, k, v); }
double ljRtMod(double x, double y) { return modDouble(x, y); }
Value ljRtLen(Value x) { return lenValue(x); }
Value ljRtGetStr(Proto *p, uint32_t *hint, uint32_t i, Value t, Value key) {
    return getStrHintSlow(p, hint, i, t, key);
}
void ljRtSetStr(Proto *p, uint32_t *hint, uint32_t i, Value t, Value key, Value v) {
    setStrHintSlow(p, hint, i, t, key, v);
}
// VARG without feedback: mirrors L_VARG (no allocation, never raises).
void ljRtVarg(GState *g, Value *base, uint32_t a, uint32_t b) {
    Frame *f = g->frame;
    Proto *p = f->cl->p;
    int nva = (int)(f->base - f->func) - 1 - (int)p->numparams;
    if (nva < 0) nva = 0;
    Value *src = f->func + 1 + p->numparams;
    uint32_t want = b ? b - 1 : (uint32_t)nva;
    uint32_t n = want < (uint32_t)nva ? want : (uint32_t)nva;
    for (uint32_t i = 0; i < n; i++) base[a + i] = src[i];
    if (!b) g->top = base + a + nva;
    else for (uint32_t i = n; i < want; i++) base[a + i] = NIL;
}

// FNEW without SAVEPC (the machine-code caller stored Frame.pc first).
void ljRtFnew(GState *g, Value *base, uint32_t a, Proto *np) {
    Closure *cl = g->frame->cl;
    Closure *n = newClosure(np);
    base[a] = obj(n);  // rooted before findUpval can allocate
    for (uint32_t j = 0; j < np->nupvals; j++) {
        int16_t desc = np->uvdesc[j];
        n->uv[j] = desc >= 0 ? findUpval(base + (uint32_t)desc)
                             : cl->uv[(uint32_t)(-desc - 1)];
    }
}

// FORI: coerce R[a..a+2] in place, R[a+3] = the visible index, 1 if it runs.
int ljRtFori(Value *base, uint32_t a) {
    double init = toNum(base[a], "'for' initial value must be a number");
    double limit = toNum(base[a + 1], "'for' limit must be a number");
    double step = toNum(base[a + 2], "'for' step must be a number");
    base[a] = num(init);
    base[a + 1] = num(limit);
    base[a + 2] = num(step);
    int run = step > 0 ? init <= limit : init >= limit;
    if (run) base[a + 3] = num(init);
    return run;
}

// UNM for a non-number operand (the isNum sign flip is the template's job).
Value ljRtUnm(Value x) {
    double v;
    if (coerce(x, &v)) return arithResult(x, x, -1, -v);
    return metaBin(MM_UNM, x, x, "attempt to negate a non-number");
}

// SETLIST with b != 0: checkTab + tabSetList, exactly like L_SETLIST.
void ljRtSetList(GState *g, Value *base, uint32_t a, uint32_t c, int n) {
    Proto *p = g->frame->cl->p;
    uint32_t start = (uint32_t)asNum(p->k[c]);
    Table *t = checkTab(base[a], "SETLIST expects a table");
    tabSetList(t, start, base + a + 1, n, 1);
}

// Resume the top frame in the interpreter and run it to completion.
int ljRtResumeTop(GState *g) {
    Frame *f = g->frame;
    if (f->inrbo && f->rbo) g->top = f->base + f->rbo->framesize;
    return interpLoop(g->nframes - 1);
}

// Push a compiled callee's frame and return its machine entry, or NULL (and
// no frame) when base[a] is not a closure with mcode.
void *ljRtCallPrep(GState *g, Value *base, int a, int b, int c) {
    Value fn = base[a];
    if (!isKind(fn, O_CLO)) return NULL;
    Proto *p = ((Closure *)asObj(fn))->p;
    if (!p->rbo || !p->rbo->mcode) return NULL;
    int nargs = b ? b - 1 : (int)(g->top - (base + a + 1));
    pushFrame((Closure *)asObj(fn), base + a, nargs, c ? (int32_t)c - 1 : -1);
    Frame *f = g->frame;
    // p->rbo implies !PF_NOOPT, so pushFrameTier armed the frame; mcode is
    // never cleared, so the entry is there.
    if (!f->inrbo) fail("jit: prepared a frame without RBO");
    return f->rbo->mcode;
}

// Complete a call whose callee returned `status` (its eax): -1 resumes the
// frame in the interpreter (which pops it), otherwise pop it here; then apply
// the CALL's c result convention at base[a].
int ljRtCallPost(GState *g, Value *base, int a, int c, int status) {
    Value *func = base + a;
    int n;
    if (status < 0) {
        n = ljRtResumeTop(g);
    } else {
        n = status;
        g->nframes--;
        g->frame = &g->frames[g->nframes - 1];
    }
    if (c) {
        for (int i = n; i < c - 1; i++) func[i] = NIL;
        g->top = base + g->frame->framesize;
    } else {
        g->top = func + n;
    }
    return n;
}

// Full CALL semantics for machine code: everything that is not a compiled
// closure, plus b = 0 and varargs, exactly like the interpreter's CALL.
int ljRtCall(GState *g, Value *base, int a, int b, int c) {
    Value fn = base[a];
    Value *func = base + a;
    int nargs = b ? b - 1 : (int)(g->top - (func + 1));
    int32_t want = c ? (int32_t)c - 1 : -1;
    int n;
    if (isKind(fn, O_CLO)) {
        pushFrame((Closure *)asObj(fn), func, nargs, want);
        n = interpLoop(g->nframes - 1);  // results at func, padded to want
    } else {
        int cap = (int)(g->stack + LJ_STACK - func);
        if (cap < 0) cap = 0;
        Value *argEnd = func + 1 + nargs;
        Value *newTop = base + g->frame->framesize;
        if (argEnd > newTop) newTop = argEnd;
        g->top = newTop;
        int got;
        if (isKind(fn, O_NAT)) {
            g->nativeRetCap = cap;
            got = ((Native *)asObj(fn))->fn(func + 1, nargs, func);
        } else {
            got = callBound(fn, func + 1, nargs, func, want, cap);
        }
        n = got < 0 ? 0 : got;
    }
    if (c) {
        for (int i = n; i < c - 1; i++) func[i] = NIL;
        g->top = base + g->frame->framesize;
    } else {
        g->top = func + n;
    }
    return n;
}

int interpLoop(int baseFrames) {
    static void *disp[256] = {
        [OP__MAX ... 255] = &&L_BAD,
#define ENTRY(name, ...) [OP_##name] = &&L_##name,
        LJ_OPS(ENTRY)
#undef ENTRY
    };

    Frame *f = G.frame;
    Closure *cl = f->cl;
    Proto *p = cl->p;
    Value *base = f->base;
    const uint32_t *pc = f->pc;

// Machine code entry (vm/jit.c sections 5 and 7): run the body at addr and
// turn its eax into the interpreter's next state.  A return finishes the frame
// exactly as finishFrame does; an exit resumes at Frame.pc.
#define JIT_ENTER(addr) do { \
    int st_ = ljRtEnter((addr), base); \
    if (st_ >= 0) { \
        if (finishFrame(f->func, st_, baseFrames)) return st_; \
        f = G.frame; cl = f->cl; p = cl->p; base = f->base; pc = f->pc + 1; \
    } else { \
        pc = f->pc; \
    } \
} while (0)
// A frame pushed with a machine entry pending (inrbo == 2) starts compiled.
#define JIT_FRAME_ENTER() do { \
    if (__builtin_expect(f->inrbo == 2, 0)) { f->inrbo = 1; JIT_ENTER(f->rbo->mcode); } \
} while (0)
// The second hot counter expired inside RBO code: compile, then enter the
// machine entry of the loop this back-edge returns to.  map[target] is the
// baseline body start that keys the osr pair; mosr holds the preheader's
// machine address (vm/jit.c section 7).
#define LATCH_JIT(targetExpr) do { \
    Rbo *r_ = p->rbo; \
    tierUp(p, pc - 1); \
    if (r_->mcode) { \
        uint32_t bpc_ = r_->map[(uint32_t)((targetExpr) - r_->code)] & 0x7FFFFFFFu; \
        void *jm_ = osrMc(r_, osrIndex(r_, bpc_)); \
        if (jm_) { f->inrbo = 1; JIT_ENTER(jm_); NEXT(); } \
    } \
} while (0)
// Baseline back-edge: OSR into the installed Rbo, machine code first; with no
// Rbo yet, count down and try to install one, then retry the lookup.
#define LATCH_OSR(targetExpr) do { \
    Rbo *r_ = p->rbo; \
    uint32_t bpc_ = (uint32_t)((targetExpr) - p->code); \
    if (r_) { \
        const uint32_t *o_ = osrTarget(p, bpc_); \
        if (o_) { \
            f->inrbo = 1; f->rbo = r_; f->pc = o_; G.top = base + r_->framesize; \
            void *jm_ = osrMc(r_, osrIndex(r_, bpc_)); \
            if (jm_) { JIT_ENTER(jm_); NEXT(); } \
            pc = o_; NEXT(); \
        } \
        int32_t h_ = --p->hot; \
        if (h_ <= LJ_FEEDBACK_WINDOW) G.feedback = 1; \
        if (h_ <= 0) tierUp(p, pc - 1); \
    } else { \
        int32_t h_ = --p->hot; \
        if (h_ <= LJ_FEEDBACK_WINDOW) G.feedback = 1; \
        if (h_ <= 0) { \
            tierUp(p, pc - 1); \
            r_ = p->rbo; \
            if (r_) { \
                const uint32_t *o_ = osrTarget(p, bpc_); \
                if (o_) { \
                    f->inrbo = 1; f->rbo = r_; f->pc = o_; G.top = base + r_->framesize; \
                    void *jm_ = osrMc(r_, osrIndex(r_, bpc_)); \
                    if (jm_) { JIT_ENTER(jm_); NEXT(); } \
                    pc = o_; NEXT(); \
                } \
            } \
        } \
    } \
} while (0)

    JIT_FRAME_ENTER();

    for (;;) {
    uint32_t ins;
    uint32_t a;
    int ca, cnargs;
    int32_t cwant;

#define R(n) (base[(n)])
#define FSZ() (f->framesize)
#define SAVEPC() (f->pc = pc - 1)
#define RESUME() (f->pc + 1)
#define NEXT() do { ins = *pc++; a = (ins >> 8) & 0xFF; \
                    goto *disp[ins & 0xFF]; } while (0)
#define d_ (ins >> 16)
#define BREG ((ins >> 16) & 0xFF)
#define CREG ((ins >> 24) & 0xFF)
#define HINT() (f->inrbo ? RBOPC() : (uint32_t)((pc - 1) - p->code))
#define HINTP() (f->inrbo ? f->rbo->hint : p->hint)
#define RBOPC() ((uint32_t)((pc - 1) - f->rbo->code))
#define RBOFAIL() do { rboDeopt(f, RBOPC()); pc = f->pc; NEXT(); } while (0)
#define FVV(expr) do { Value x_ = R(BREG), y_ = R(CREG); R(a) = num(expr); NEXT(); } while (0)
#define FVK(expr) do { Value x_ = R(BREG), y_ = p->k[CREG]; R(a) = num(expr); NEXT(); } while (0)
#define FKV(expr) do { Value x_ = p->k[BREG], y_ = R(CREG); R(a) = num(expr); NEXT(); } while (0)
#define FPAIR(cond) do { \
        if (!(cond)) pc++; \
        else { uint32_t j_ = *pc; \
               if (((j_ >> 8) & 0xFF) == 0) \
                   pc += 1 + (int32_t)(j_ >> 16) - 0x8000; } \
        NEXT(); } while (0)
// At a back-edge.  PF_NOOPT and PF_NOLATCH mean "nothing to do" and are the
// common case, so this is one test to the join at tiers 0 and 1; only tier 2
// (counter armed) and the transient baseline-with-Rbo OSR state enter the body.
#define LATCH(targetExpr) do { \
    if (__builtin_expect(!(p->pflags & (PF_NOOPT | PF_NOLATCH)), 0)) { \
        if (f->inrbo) { \
            if (__builtin_expect(--p->hot <= 0, 0)) LATCH_JIT(targetExpr); \
        } else { \
            LATCH_OSR(targetExpr); \
        } \
    } \
} while (0)
#define ARITH(kind, expr, X, Y) do { \
        Value x_ = (X), y_ = (Y); \
        if (isNum(x_) && isNum(y_)) R(a) = num(expr); \
        else { SAVEPC(); R(a) = arithSlow(p, HINT(), kind, x_, y_); } \
        NEXT(); } while (0)
#define BIT(op, expr, X, Y) do { \
        Value x_ = (X), y_ = (Y); \
        if (isNum(x_) && isNum(y_)) { \
            int64_t ix_ = (int64_t)asNum(x_), iy_ = (int64_t)asNum(y_); \
            R(a) = bitResult(x_, y_, (expr)); \
        } else { SAVEPC(); R(a) = bitSlow(p, HINT(), op, x_, y_); } \
        NEXT(); } while (0)
#define ENTER_PAIR() do { \
        uint32_t j_ = *pc; \
        if (((j_ >> 8) & 0xFF) == 0) { pc += 1 + (int32_t)(j_ >> 16) - 0x8000; NEXT(); } \
    } while (0)
#define CMP(op, expr, Y) do { \
        Value x_ = R(a), y_ = (Y); \
        int cond_; \
        if (isNum(x_) && isNum(y_)) cond_ = (expr); \
        else { SAVEPC(); if (!f->inrbo) p->hint[HINT()] |= HNONNUM; cond_ = cmpSlow(op, x_, y_); } \
        if (cond_) ENTER_PAIR(); else pc++; \
        NEXT(); } while (0)
#define CMP_NOT(op, expr, Y) do { \
        Value x_ = R(a), y_ = (Y); \
        int skip_; \
        if (isNum(x_) && isNum(y_)) skip_ = (expr); \
        else { SAVEPC(); if (!f->inrbo) p->hint[HINT()] |= HNONNUM; skip_ = cmpSlow(op, x_, y_); } \
        if (!skip_) ENTER_PAIR(); else pc++; \
        NEXT(); } while (0)

    ins = *pc++;
    a = (ins >> 8) & 0xFF;
    goto *disp[ins & 0xFF];

L_BAD:
    fail("bad opcode");

L_MOV: R(a) = R(d_); NEXT();
L_KGET: R(a) = p->k[d_]; NEXT();
L_KSHORT: R(a) = num((double)(int16_t)(uint16_t)d_); NEXT();
L_KPRI: R(a) = d_ == 0 ? NIL : d_ == 1 ? FALSE : TRUE; NEXT();
L_KNIL: for (uint32_t i = a; i <= d_; i++) base[i] = NIL; NEXT();

L_NOT: R(a) = boo(isFalsy(R(d_))); NEXT();
L_UNM: {
    Value x = R(d_);
    if (isNum(x)) R(a) = num(-asNum(x));
    else {
        SAVEPC();
        double v;
        if (coerce(x, &v)) R(a) = arithResult(x, x, -1, -v);
        else R(a) = metaBin(MM_UNM, x, x, "attempt to negate a non-number");
    }
    NEXT();
}
L_LEN: {
    Value x = R(d_);
    if (isKind(x, O_STR)) R(a) = num(((Str *)asObj(x))->len);
    else { SAVEPC(); R(a) = lenValue(x); }
    NEXT();
}
L_BNOT: {
    Value x = R(d_);
    if (isNum(x)) R(a) = bitResult(x, x, ~(int64_t)asNum(x));
    else {
        SAVEPC();
        if (!f->inrbo) p->hint[HINT()] |= HNONNUM;
        R(a) = bitResult(x, x, ~cdataToI64(x, "attempt to complement a non-number"));
    }
    NEXT();
}

L_ADDVV: ARITH(A_ADD, asNum(x_) + asNum(y_), R(BREG), R(CREG));
L_SUBVV: ARITH(A_SUB, asNum(x_) - asNum(y_), R(BREG), R(CREG));
L_MULVV: ARITH(A_MUL, asNum(x_) * asNum(y_), R(BREG), R(CREG));
L_DIVVV: ARITH(A_DIV, asNum(x_) / asNum(y_), R(BREG), R(CREG));
L_MODVV: ARITH(A_MOD, modDouble(asNum(x_), asNum(y_)), R(BREG), R(CREG));
L_POWVV: ARITH(A_POW, pow(asNum(x_), asNum(y_)), R(BREG), R(CREG));
L_IDIVVV: ARITH(A_IDIV, floor(asNum(x_) / asNum(y_)), R(BREG), R(CREG));
L_ADDVK: ARITH(A_ADD, asNum(x_) + asNum(y_), R(BREG), p->k[CREG]);
L_SUBVK: ARITH(A_SUB, asNum(x_) - asNum(y_), R(BREG), p->k[CREG]);
L_MULVK: ARITH(A_MUL, asNum(x_) * asNum(y_), R(BREG), p->k[CREG]);
L_DIVVK: ARITH(A_DIV, asNum(x_) / asNum(y_), R(BREG), p->k[CREG]);
L_MODVK: ARITH(A_MOD, modDouble(asNum(x_), asNum(y_)), R(BREG), p->k[CREG]);
L_POWVK: ARITH(A_POW, pow(asNum(x_), asNum(y_)), R(BREG), p->k[CREG]);
L_IDIVVK: ARITH(A_IDIV, floor(asNum(x_) / asNum(y_)), R(BREG), p->k[CREG]);
L_SUBKV: ARITH(A_SUB, asNum(x_) - asNum(y_), p->k[BREG], R(CREG));
L_DIVKV: ARITH(A_DIV, asNum(x_) / asNum(y_), p->k[BREG], R(CREG));

L_BANDVV: BIT(0, ix_ & iy_, R(BREG), R(CREG));
L_BORVV: BIT(1, ix_ | iy_, R(BREG), R(CREG));
L_BXORVV: BIT(2, ix_ ^ iy_, R(BREG), R(CREG));
L_SHLVV: BIT(3, (int64_t)((uint64_t)ix_ << (iy_ & 63)), R(BREG), R(CREG));
L_SHRVV: BIT(4, (int64_t)((uint64_t)ix_ >> (iy_ & 63)), R(BREG), R(CREG));
L_SARVV: BIT(5, ix_ >> (iy_ & 63), R(BREG), R(CREG));
L_BANDVK: BIT(0, ix_ & iy_, R(BREG), p->k[CREG]);
L_BORVK: BIT(1, ix_ | iy_, R(BREG), p->k[CREG]);
L_BXORVK: BIT(2, ix_ ^ iy_, R(BREG), p->k[CREG]);
L_SHLVK: BIT(3, (int64_t)((uint64_t)ix_ << (iy_ & 63)), R(BREG), p->k[CREG]);
L_SHRVK: BIT(4, (int64_t)((uint64_t)ix_ >> (iy_ & 63)), R(BREG), p->k[CREG]);
L_SARVK: BIT(5, ix_ >> (iy_ & 63), R(BREG), p->k[CREG]);

L_CAT: {
    SAVEPC();
    R(a) = concatRange(p, HINT(), base, BREG, CREG);
    NEXT();
}

L_ISLT: CMP(0, asNum(x_) < asNum(y_), R(d_));
L_ISGE: CMP_NOT(0, asNum(x_) < asNum(y_), R(d_));
L_ISLE: CMP(2, asNum(x_) <= asNum(y_), R(d_));
L_ISGT: CMP_NOT(2, asNum(x_) <= asNum(y_), R(d_));
L_ISEQV: CMP(4, asNum(x_) == asNum(y_), R(d_));
L_ISNEV: CMP(5, asNum(x_) != asNum(y_), R(d_));
L_ISEQK: {
    Value x = R(a), y = p->k[d_];
    int cond;
    if (isNum(x) && isNum(y)) cond = asNum(x) == asNum(y);
    else {
        SAVEPC();
        if (!f->inrbo) p->hint[HINT()] |= HNONNUM;
        cond = (isCdata(x) || isCdata(y)) ? valueEq(x, y) : (x == y);
    }
    if (!cond) pc++;
    NEXT();
}
L_ISNEK: {
    Value x = R(a), y = p->k[d_];
    int cond;
    if (isNum(x) && isNum(y)) cond = asNum(x) != asNum(y);
    else {
        SAVEPC();
        if (!f->inrbo) p->hint[HINT()] |= HNONNUM;
        cond = (isCdata(x) || isCdata(y)) ? !valueEq(x, y) : (x != y);
    }
    if (!cond) pc++;
    NEXT();
}
L_ISEQP: {
    Value want = d_ == 0 ? NIL : d_ == 1 ? FALSE : TRUE;
    int cond = (isCdata(R(a))) ? valueEq(R(a), want) : (R(a) == want);
    if (!cond) pc++;
    NEXT();
}
L_ISNEP: {
    Value want = d_ == 0 ? NIL : d_ == 1 ? FALSE : TRUE;
    int cond = (isCdata(R(a))) ? !valueEq(R(a), want) : (R(a) != want);
    if (!cond) pc++;
    NEXT();
}
L_ISLTK: CMP(0, asNum(x_) < asNum(y_), p->k[d_]);
L_ISGEK: CMP_NOT(0, asNum(x_) < asNum(y_), p->k[d_]);
L_ISLEK: CMP(2, asNum(x_) <= asNum(y_), p->k[d_]);
L_ISGTK: CMP_NOT(2, asNum(x_) <= asNum(y_), p->k[d_]);
L_IST: if (isFalsy(R(d_))) pc++; NEXT();
L_ISF: if (!isFalsy(R(d_))) pc++; NEXT();
L_ISTC: R(a) = R(d_); if (isFalsy(R(d_))) pc++; NEXT();
L_ISFC: R(a) = R(d_); if (!isFalsy(R(d_))) pc++; NEXT();

L_JMP: {
    if (a) closeAt(base + a);
    pc += (int32_t)d_ - 0x8000;
    NEXT();
}
L_LOOP: {
    // Hot count and OSR point only.  d is the loop extent, never taken.
    LATCH(pc);
    NEXT();
}
L_FORI: {
    Value vi = R(a), vl = R(a + 1), vs = R(a + 2);
    SAVEPC();
    double init = toNum(vi, "'for' initial value must be a number");
    double limit = toNum(vl, "'for' limit must be a number");
    double step = toNum(vs, "'for' step must be a number");
    // FORL reads R[a]/R[a+2] directly, so a string bound must not survive.
    R(a) = num(init);
    R(a + 1) = num(limit);
    R(a + 2) = num(step);
    int run = (step > 0) ? (init <= limit) : (init >= limit);
    if (!run) pc += (int32_t)d_ - 0x8000;
    else { R(a + 3) = num(init);
}
    NEXT();
}
L_FORL: {
    double step = asNum(R(a + 2));
    double idx = asNum(R(a)) + step;
    double limit = asNum(R(a + 1));
    R(a) = num(idx);
    if (step > 0) {
        if (__builtin_expect(idx > limit, 0)) NEXT();
    } else {
        if (__builtin_expect(idx < limit, 0)) NEXT();
    }
    R(a + 3) = num(idx);
    LATCH(pc + ((int32_t)d_ - 0x8000));
    pc += (int32_t)d_ - 0x8000;
    NEXT();
}
L_ISNEXT: {
    uint32_t *target = (uint32_t *)(pc + ((int32_t)d_ - 0x8000));
    uint32_t tin = *target;
    uint32_t top_ = tin & 0xFF;
    int can = a >= 3 && a < FSZ();
    Value iter = can ? R(a - 3) : NIL;
    if (can && top_ == OP_ITERC && iter == G.nextFn && isKind(R(a - 2), O_TAB) &&
        isNil(R(a - 1)) && (((tin >> 16) & 0xFF) <= 3)) {
        *target = (tin & 0xFFFFFF00u) | OP_ITERN;
        R(a - 1) = num(0);
    } else if (can && top_ == OP_ITERC && iter == G.ipairsAux) {
        *target = (tin & 0xFFFFFF00u) | OP_ITERI;
        if (isNil(R(a - 1))) R(a - 1) = num(0);
    } else if (can && top_ == OP_ITERN) {
        // A later loop entry no longer matches: restore the generic iterator.
        *target = (tin & 0xFFFFFF00u) | OP_ITERC;
    } else if (can && top_ == OP_ITERI && iter != G.ipairsAux) {
        *target = (tin & 0xFFFFFF00u) | OP_ITERC;
    }
    pc = target;
    NEXT();
}
L_ITERC: {
    R(a) = R(a - 3);
    R(a + 1) = R(a - 2);
    R(a + 2) = R(a - 1);
    ca = (int)a;
    cnargs = 2;
    cwant = (int32_t)((ins >> 16) & 0xFF) - 1;
    callSite(p, pc - 1, R(ca));
    goto doCall;
}
L_ITERL: {
    if (!isNil(R(a))) {
        // ITERN/ITERI keep their own control slot; only generic ITERC copies
        // the first result back as the next control.
        uint32_t at = f->inrbo ? RBOPC() : (uint32_t)((pc - 1) - p->code);
        uint32_t prevop = at ? (pc[-2] & 0xFF) : 0;
        if (prevop != OP_ITERN && prevop != OP_ITERI) R(a - 1) = R(a);
        LATCH(pc + ((int32_t)d_ - 0x8000));
        pc += (int32_t)d_ - 0x8000;
    }
    NEXT();
}

L_TNEW: {
    SAVEPC();
    R(a) = obj(newTablePrealloc(BREG, CREG ? (1u << CREG) : 0));
    NEXT();
}
L_GGET: {
    SAVEPC();
    R(a) = getStrHint(p, HINTP(), HINT(), G.globals, p->k[d_]);
    NEXT();
}
L_GSET: {
    SAVEPC();
    setStrHint(p, HINTP(), HINT(), G.globals, p->k[d_], R(a));
    NEXT();
}
L_TGETV: {
    Value t = R(BREG), k = R(CREG);
    SAVEPC();
    R(a) = getIndex(t, k);
    recordType(p, pc - 1, R(a));
    NEXT();
}
L_TGETS: {
    SAVEPC();
    R(a) = getStrHint(p, HINTP(), HINT(), R(BREG), p->k[CREG]);
    NEXT();
}
L_TGETI: {
    SAVEPC();
    R(a) = getIndex(R(BREG), num((double)CREG));
    recordType(p, pc - 1, R(a));
    NEXT();
}
L_TSETV: {
    Value t = R(BREG), k = R(CREG), v = R(a);
    if (setIndexFast(t, k, v)) NEXT();
    SAVEPC();
    setIndex(t, k, v);
    NEXT();
}
L_TSETS: {
    SAVEPC();
    setStrHint(p, HINTP(), HINT(), R(BREG), p->k[CREG], R(a));
    NEXT();
}
L_TSETI: {
    if (setIndexFast(R(BREG), num((double)CREG), R(a))) NEXT();
    SAVEPC();
    setIndex(R(BREG), num((double)CREG), R(a));
    NEXT();
}
L_SELF: {
    Value receiver = R(BREG);
    SAVEPC();
    Value fn = getStrHint(p, HINTP(), HINT(), receiver, p->k[CREG]);
    R(a) = fn;
    R(a + 1) = receiver;
    NEXT();
}
L_SETLIST: {
    uint32_t n = BREG ? BREG - 1 : (uint32_t)(G.top - (base + a + 1));
    uint32_t start = (uint32_t)asNum(p->k[CREG]);
    SAVEPC();
    Table *t = checkTab(R(a), "SETLIST expects a table");
    tabSetList(t, start, base + a + 1, (int)n, 1);
    NEXT();
}

// ---- RBO ownership handlers: guards deopt on the first miss --------------

L_GNUM: if (!isNum(R(a))) RBOFAIL(); NEXT();
L_GNUM2: if (!isNum(R(a)) || !isNum(R(BREG)) || !isNum(R(CREG))) RBOFAIL(); NEXT();
L_GSTR: if (!isKind(R(a), O_STR)) RBOFAIL(); NEXT();
L_GTAB: if (!isKind(R(a), O_TAB)) RBOFAIL(); NEXT();
L_GNOMT: {
    Value v = R(a);
    if (!isKind(v, O_TAB) || ((Table *)asObj(v))->meta) RBOFAIL();
    NEXT();
}
L_GVAL: if (R(a) != f->rbo->xk[d_]) RBOFAIL(); NEXT();
L_GFUN: {
    Value v = R(a), want = f->rbo->xk[d_];
    if (!isKind(v, O_CLO) || !isKind(want, O_CLO) ||
        ((Closure *)asObj(v))->p != ((Closure *)asObj(want))->p) RBOFAIL();
    NEXT();
}
L_GCT: {
    const CType *ct = cdataType(R(a));
    if (!ct || ct != (const CType *)asObj(f->rbo->xk[d_])) RBOFAIL();
    NEXT();
}

L_FADD: FVV(asNum(x_) + asNum(y_));
L_FSUB: FVV(asNum(x_) - asNum(y_));
L_FMUL: FVV(asNum(x_) * asNum(y_));
L_FDIV: FVV(asNum(x_) / asNum(y_));
L_FMOD: FVV(modDouble(asNum(x_), asNum(y_)));
L_FPOW: FVV(pow(asNum(x_), asNum(y_)));
L_FUNM: R(a) = num(-asNum(R(d_))); NEXT();
L_FADDK: FVK(asNum(x_) + asNum(y_));
L_FSUBK: FVK(asNum(x_) - asNum(y_));
L_FMULK: FVK(asNum(x_) * asNum(y_));
L_FDIVK: FVK(asNum(x_) / asNum(y_));
L_FMODK: FVK(modDouble(asNum(x_), asNum(y_)));
L_FSUBKV: FKV(asNum(x_) - asNum(y_));
L_FDIVKV: FKV(asNum(x_) / asNum(y_));

L_FLT: FPAIR(asNum(R(a)) < asNum(R(d_)));
L_FGE: FPAIR(!(asNum(R(a)) < asNum(R(d_))));
L_FLE: FPAIR(asNum(R(a)) <= asNum(R(d_)));
L_FGT: FPAIR(!(asNum(R(a)) <= asNum(R(d_))));
L_FEQ: FPAIR(asNum(R(a)) == asNum(R(d_)));
L_FNE: FPAIR(asNum(R(a)) != asNum(R(d_)));
L_FLTK: FPAIR(asNum(R(a)) < asNum(p->k[d_]));
L_FGEK: FPAIR(!(asNum(R(a)) < asNum(p->k[d_])));
L_FLEK: FPAIR(asNum(R(a)) <= asNum(p->k[d_]));
L_FGTK: FPAIR(!(asNum(R(a)) <= asNum(p->k[d_])));
L_FEQK: FPAIR(asNum(R(a)) == asNum(p->k[d_]));
L_FNEK: FPAIR(asNum(R(a)) != asNum(p->k[d_]));

L_TGETA: {
    // b is guard-proven a table and c a number (TGETV was renamed here by the
    // type analysis); a guard miss deopts before this handler.
    Table *tab = (Table *)asObj(R(BREG));
    Value k = R(CREG);
    uint32_t i;
    if (arrayKey(k, &i) && i <= tab->asize) {
        Value v = tab->arr[i - 1];
        // A present array slot bypasses __index; a hole must not.
        if (!isNil(v) || !tab->meta) { R(a) = v; NEXT(); }
    }
    SAVEPC();
    R(a) = getIndex(R(BREG), k);
    NEXT();
}
L_TSETA: {
    // As TGETA: proven table + number key.  Frozen/sealed tables and any
    // metatable take the generic path; an existing in-range slot is stored with
    // the GC barrier, and a non-nil append inside the array capacity extends
    // asize exactly as tabSet does.
    Table *tab = (Table *)asObj(R(BREG));
    Value k = R(CREG), v = R(a);
    uint32_t i;
    if (!tab->meta && !tab->tflags && arrayKey(k, &i)) {
        if (i <= tab->asize) {
            tableStore(tab, &tab->arr[i - 1], v);
            NEXT();
        }
        if (i == tab->asize + 1 && !isNil(v) && i <= tab->acap) {
            tableStore(tab, &tab->arr[i - 1], v);
            tab->asize = i;
            NEXT();
        }
    }
    SAVEPC();
    setIndex(R(BREG), k, v);
    NEXT();
}
// TGETH/TSETH are reached only with a statically proven table: the preceding
// GTAB guard (or a TNEW/guard fact) carries the runtime check and a miss
// deopts before the handler.  The string-slot IC lives in the RBO hint array.
L_TGETH: {
    Table *tab = (Table *)asObj(R(BREG));
    uint32_t rp = RBOPC(), slot = f->rbo->hint[rp] & 0xFFFFFFu;
    Value key = p->k[CREG];
    if (slot && tab->node && slot - 1 <= tab->hmask) {
        Node *n = &tab->node[slot - 1];
        if (n->key == key && !isNil(n->val)) { R(a) = n->val; NEXT(); }
    }
    SAVEPC();
    R(a) = getStrHintSlow(p, f->rbo->hint, rp, R(BREG), key);
    NEXT();
}
L_TSETH: {
    Table *tab = (Table *)asObj(R(BREG));
    uint32_t rp = RBOPC(), slot = f->rbo->hint[rp] & 0xFFFFFFu;
    Value key = p->k[CREG], v = R(a);
    if ((tab->tflags & (TB_SEALED | TB_FROZEN)) == 0 &&
        slot && tab->node && slot - 1 <= tab->hmask) {
        Node *n = &tab->node[slot - 1];
        if (n->key == key && !isNil(n->val)) {
            tableStore(tab, &n->val, v);
            if (key == mmName[MM_INDEX]) tab->mmindex = v;
            NEXT();
        }
    }
    SAVEPC();
    setStrHintSlow(p, f->rbo->hint, rp, R(BREG), key, v);
    NEXT();
}
L_TGETH2: {
    uint32_t rp = RBOPC(), kidx = *pc;
    SAVEPC();
    Value v = getStrHint(p, f->rbo->hint, rp, R(BREG), p->k[CREG]);
    R(a) = getStrHint(p, f->rbo->hint, rp + 1, v, p->k[kidx]);
    pc++;
    NEXT();
}
L_GCALL: {
    uint32_t kidx = *pc;
    Value key = p->k[kidx];
    R(a) = getStrHint(p, HINTP(), HINT(), G.globals, key);
    pc++;
    ca = (int)a;
    cnargs = BREG ? (int)BREG - 1 : (int)(G.top - (base + a + 1));
    cwant = CREG ? (int32_t)CREG - 1 : -1;
    goto doCall;
}
L_CALLL: {
    if (!isKind(R(a), O_CLO)) RBOFAIL();
    ca = (int)a;
    cnargs = BREG ? (int)BREG - 1 : (int)(G.top - (base + a + 1));
    cwant = CREG ? (int32_t)CREG - 1 : -1;
    goto doCall;
}
L_INTR: {
    int id = (int)CREG;
    if (R(a) != G.intrFns[id]) RBOFAIL();
    ca = (int)a;
    cnargs = BREG ? (int)BREG - 1 : (int)(G.top - (base + a + 1));
    Value res = NIL;
    if (ljRboIntrinsic(id, base + a + 1, cnargs, &res) < 0) RBOFAIL();
    R(a) = res;
    G.top = base + FSZ();
    NEXT();
}
L_CDGET: L_CDSET: RBOFAIL();  // CDGET/CDSET are phase 7; deopt if seen
L_MOV2: R(a) = R(d_); R(a + 1) = R(d_ + 1); NEXT();

L_UGET: {
    Upval *u = cl->uv[d_];
    Value v = *u->v;
    R(a) = v;
    recordType(p, pc - 1, v);
    NEXT();
}
L_USET: {
    Upval *u = cl->uv[d_];
    Value v = R(a);
    if (u->v == &u->closed) gcBarrier(&u->head, v);
    *u->v = v;
    NEXT();
}
L_UCLO: closeAt(base + a); NEXT();
L_FNEW: {
    SAVEPC();
    Proto *np = (Proto *)asObj(p->k[d_]);
    Closure *n = newClosure(np);
    R(a) = obj(n);
    for (uint32_t j = 0; j < np->nupvals; j++) {
        int16_t desc = np->uvdesc[j];
        n->uv[j] = desc >= 0 ? findUpval(base + (uint32_t)desc)
                             : cl->uv[(uint32_t)(-desc - 1)];
    }
    NEXT();
}

L_CALL: {
    ca = (int)a;
    cnargs = ((ins >> 16) & 0xFF) ? (int)((ins >> 16) & 0xFF) - 1
                                  : (int)(G.top - (base + a + 1));
    cwant = ((ins >> 24) & 0xFF) ? (int32_t)((ins >> 24) & 0xFF) - 1 : -1;
    callSite(p, pc - 1, R(ca));
    goto doCall;
}

doCall: {
    Value fn = R(ca);
    if (isKind(fn, O_CLO)) {
        SAVEPC();
        pushFrame((Closure *)asObj(fn), base + ca, cnargs, cwant);
        f = G.frame;
        cl = f->cl;
        p = cl->p;
        base = f->base;
        pc = f->pc;
        JIT_FRAME_ENTER();
        continue;
    }
    // A native writes at R[ca..]; its argument list (b=0 may pass framesize)
    // must stay below top for the native's own nested calls.
    int cap = (int)(G.stack + LJ_STACK - (base + ca));
    if (cap < 0) cap = 0;
    int got;
    Value *argEnd = base + ca + 1 + cnargs;
    Value *newTop = base + FSZ();
    if (argEnd > newTop) newTop = argEnd;
    G.top = newTop;
    if (isKind(fn, O_NAT)) {
        G.nativeRetCap = cap;
        got = ((Native *)asObj(fn))->fn(base + ca + 1, cnargs, base + ca);
    } else {
        got = callBound(fn, base + ca + 1, cnargs, base + ca, cwant, cap);
    }
    if (got < 0) got = 0;
    if (cwant < 0) {
        G.top = base + ca + got;
        if ((ins & 0xFF) == OP_ITERL) { /* unreachable */ }
        if ((ins & 0xFF) == OP_CALL && got > 0)
            recordType(p, pc - 1, base[ca]);
    } else {
        for (int i = got; i < cwant; i++) base[ca + i] = NIL;
        G.top = base + FSZ();
        if ((ins & 0xFF) == OP_CALL && cwant == 1)
            recordType(p, pc - 1, base[ca]);
    }
    NEXT();
}

L_CALLT: {
    Value fn = R(a);
    int nargs = ((ins >> 16) & 0xFF) ? (int)((ins >> 16) & 0xFF) - 1
                                     : (int)(G.top - (base + a + 1));
    int32_t want = f->nres;
    Value *func = f->func;
    Value *oldbase = base;
    int olda = (int)a;
    callSite(p, pc - 1, fn);
    closeAt(base);
    G.nframes--;
    G.frame = G.nframes ? &G.frames[G.nframes - 1] : NULL;
    if (isKind(fn, O_CLO)) {
        // The replaced frame's call slot is func; the callee's arguments must
        // sit at func+1, so move them down out of the abandoned window.
        if (nargs > 0) memmove(func + 1, oldbase + olda + 1, (size_t)nargs * sizeof(Value));
        *func = fn;
        pushFrame((Closure *)asObj(fn), func, nargs, want);
        f = G.frame;
        cl = f->cl;
        p = cl->p;
        base = f->base;
        pc = f->pc;
        JIT_FRAME_ENTER();
        continue;
    }
    int cap = (int)(G.stack + LJ_STACK - func);
    if (cap < 0) cap = 0;
    int got;
    // Same as doCall: the native's args are in the abandoned window and must
    // stay below top, including a b=0 list past framesize.
    Value *argEnd = oldbase + olda + 1 + nargs;
    Value *newTop = oldbase + FSZ();
    if (argEnd > newTop) newTop = argEnd;
    G.top = newTop;
    if (isKind(fn, O_NAT)) {
        G.nativeRetCap = cap;
        got = ((Native *)asObj(fn))->fn(oldbase + olda + 1, nargs, func);
    } else {
        got = callBound(fn, oldbase + olda + 1, nargs, func, want, cap);
    }
    if (got < 0) got = 0;
    if (want >= 0) for (int i = got; i < want; i++) func[i] = NIL;
    if (G.nframes == baseFrames) {
        G.top = func + (want >= 0 && got < want ? want : got);
        return got;
    }
    Frame *caller = &G.frames[G.nframes - 1];
    G.frame = caller;
    G.top = want < 0 ? func + got : caller->base + (caller->inrbo && caller->rbo ? caller->rbo->framesize : caller->cl->p->framesize);
    f = caller;
    cl = f->cl;
    p = cl->p;
    base = f->base;
    pc = RESUME();
    continue;
}

L_RET: {
    int n = d_ ? (int)d_ - 1 : (int)(G.top - (base + a));
    Value *src = base + a;
    closeAt(base);
    if (finishFrame(src, n, baseFrames)) return n;
    f = G.frame;
    cl = f->cl;
    p = cl->p;
    base = f->base;
    pc = RESUME();
    continue;
}
L_RET0: {
    closeAt(base);
    if (finishFrame(base + a, 0, baseFrames)) return 0;
    f = G.frame; cl = f->cl; p = cl->p; base = f->base; pc = RESUME();
    continue;
}
L_RET1: {
    closeAt(base);
    if (finishFrame(base + a, 1, baseFrames)) return 1;
    f = G.frame; cl = f->cl; p = cl->p; base = f->base; pc = RESUME();
    continue;
}
L_VARG: {
    int nva = (int)(f->base - f->func) - 1 - (int)p->numparams;
    if (nva < 0) nva = 0;
    // The extra actuals sit just above the fixed parameter slots.
    Value *src = f->func + 1 + p->numparams;
    uint32_t want = ((ins >> 16) & 0xFF) ? (uint32_t)((ins >> 16) & 0xFF) - 1 : (uint32_t)nva;
    uint32_t n = want < (uint32_t)nva ? want : (uint32_t)nva;
    for (uint32_t i = 0; i < n; i++) {
        R(a + i) = src[i];
        recordType(p, pc - 1, src[i]);
    }
    if (!((ins >> 16) & 0xFF)) {
        G.top = base + a + nva;
    } else {
        for (uint32_t i = n; i < want; i++) R(a + i) = NIL;
    }
    NEXT();
}
L_VARGT: {
    int nva = (int)(f->base - f->func) - 1 - (int)p->numparams;
    if (nva < 0) nva = 0;
    Value *src = f->func + 1 + p->numparams;
    SAVEPC();
    Table *t = newTablePrealloc((uint32_t)nva, 1);
    tabSetListPrefix(t, src, nva, 1);
    tabSet(t, str("n"), num((double)nva));
    R(a) = obj(t);
    NEXT();
}

L_ITERN: {
    Value tv = R(a - 2);
    if (!isKind(tv, O_TAB)) goto L_GENITER;
    Table *t = (Table *)asObj(tv);
    Value cv = R(a - 1);
    if (!isNil(cv) && !isNum(cv)) goto L_GENITER;
    uint32_t ctrl = isNil(cv) ? 0 : (uint32_t)asNum(cv);
    uint32_t i = ctrl + 1;
    uint32_t nextctrl = ctrl;
    Value key = NIL, val = NIL;
    int found = 0;
    if (i < 1) i = 1;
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
    if (found) {
        R(a) = key;
        R(a + 1) = val;
        R(a - 1) = num((double)nextctrl);
        recordType(p, pc - 1, val);
    } else {
        R(a) = NIL;
        R(a + 1) = NIL;
    }
    NEXT();
}

L_ITERI: {
    Value tv = R(a - 2);
    Value cv = R(a - 1);
    if (!isKind(tv, O_TAB) || (!isNil(cv) && !isNum(cv))) goto L_GENITER;
    double i = (isNil(cv) ? 0 : asNum(cv)) + 1;
    SAVEPC();
    Value v = getIndex(tv, num(i));
    if (isNil(v)) {
        R(a) = NIL;
        R(a + 1) = NIL;
    } else {
        R(a) = num(i);
        R(a + 1) = v;
        R(a - 1) = num(i);
        recordType(p, pc - 1, v);
    }
    NEXT();
}

// The generic iterator path for a specialized ITERN/ITERI that no longer
// matches its shape.  Layout is ITERC's: R[a-3] f, R[a-2] state, R[a-1] ctrl.
L_GENITER: {
    Value fn = R(a - 3);
    Value args[2] = { R(a - 2), R(a - 1) };
    int want = (int)((ins >> 16) & 0xFF) - 1;
    if (want < 0) want = 0;
    SAVEPC();
    G.top = base + FSZ();
    int got = callBound(fn, args, 2, base + a, want, want);
    for (int i = got; i < want; i++) base[a + i] = NIL;
    // ITERL skips the generic control copy for ITERN/ITERI, so the fallback
    // has to perform it here or the next iteration would reuse the old control
    // and call the iterator with the same arguments forever.
    R(a - 1) = R(a);
    G.top = base + FSZ();
    NEXT();
}
}   // for (;;)
}
