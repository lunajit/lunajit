// lj — bytecode interpreter.
//
// Values are NaN-boxed doubles.  Objects (strings, tables, closures, protos,
// natives) live in a bump-allocated arena that is never freed: a program runs,
// exits, and the OS reclaims everything.  Strings are interned, so equality and
// table hashing are always a comparison of the 64-bit value.
//
// Every call frame gets a fixed window of 256 registers, so any register byte
// in the bytecode is in bounds by construction.  R[0] holds the globals table.

#include <math.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define REGS      256              // registers per frame
#define STACK    (REGS * 4096)     // total register slots
#define ARENA    (1 << 20)         // arena block size

static void fail(const char *msg) { fprintf(stderr, "lj: %s\n", msg); exit(1); }

// ---------------------------------------------------------------- allocator

static char *arenaPtr;
static size_t arenaLeft;

static void *alloc(size_t n) {
    n = (n + 15) & ~(size_t)15;
    if (n > arenaLeft) {
        size_t blk = n > ARENA ? n : ARENA;
        arenaPtr = malloc(blk);
        if (!arenaPtr) fail("out of memory");
        arenaLeft = blk;
    }
    void *p = arenaPtr;
    arenaPtr += n;
    arenaLeft -= n;
    return p;
}

// -------------------------------------------------------------------- values

// A quiet NaN with one extra mantissa bit set.  Hardware never produces this
// pattern, so any Value matching it is not a number; the low bits then hold
// either a tag or, with the sign bit set, a 48-bit object pointer.
#define QNAN 0x7FFC000000000000ULL
#define SIGN 0x8000000000000000ULL
#define PAYL 0x0000FFFFFFFFFFFFULL

typedef uint64_t Value;

#define NIL   (QNAN | 1)
#define FALSE (QNAN | 2)
#define TRUE  (QNAN | 3)

static Value num(double d)     { union { double d; Value v; } c = { d }; return c.v; }
static double asNum(Value v)   { union { Value v; double d; } c = { v }; return c.d; }
static bool isNum(Value v)     { return (v & QNAN) != QNAN; }
static Value boo(bool b)       { return b ? TRUE : FALSE; }
static bool isNil(Value v)     { return v == NIL; }
static bool isFalsy(Value v)   { return v == NIL || v == FALSE; }
static bool isObj(Value v)     { return (v & (SIGN | QNAN)) == (SIGN | QNAN); }
static void *asObj(Value v)    { return (void *)(uintptr_t)(v & PAYL); }
static Value obj(void *p)      { return SIGN | QNAN | (uint64_t)(uintptr_t)p; }

#define O_STR 0
#define O_TAB 1
#define O_CLO 2
#define O_NAT 3
#define O_PRO 4

typedef struct { uint8_t kind; } Obj;
static uint8_t kindOf(Value v) { return isObj(v) ? ((Obj *)asObj(v))->kind : 0xFF; }
static bool isKind(Value v, uint8_t k) { return isObj(v) && ((Obj *)asObj(v))->kind == k; }

typedef struct {
    uint8_t kind;
    uint32_t len, hash;
    char *data;
} Str;

typedef struct { Value key, val; } Slot;
typedef struct {
    uint8_t kind;
    uint32_t n, cap;   // n counts occupied slots, including nil-valued ones
    Slot *slots;
} Table;

typedef struct Proto {
    uint8_t kind;
    uint8_t numParams, hasVararg;
    uint16_t numUpvals, numConsts, numOps;
    int16_t *upvals;   // >0: enclosing register, <0: enclosing upvalue index
    Value *consts;     // 1-based; consts[0] is nil
    uint8_t *code;
} Proto;

typedef struct Upval {
    Value *slot;       // points into the stack while open, at `closed` after
    Value closed;
    struct Upval *next;
} Upval;

typedef struct {
    uint8_t kind;
    Proto *proto;
    Upval **upvals;
} Closure;

typedef int (*NativeFn)(Value *args, int nargs, Value *ret);
typedef struct { uint8_t kind; NativeFn fn; } Native;

// -------------------------------------------------------------------- strings

// Interning table: every string in the system is unique, so `a == b` on Values
// is string equality and table keys need no special casing.
static Str **interned;
static uint32_t internCap, internCount;

static Value newStr(const char *s, uint32_t len) {
    uint32_t h = 2166136261u;
    for (uint32_t i = 0; i < len; i++) h = (h ^ (uint8_t)s[i]) * 16777619u;

    if (internCount * 2 >= internCap) {
        uint32_t cap = internCap ? internCap * 2 : 256;
        Str **tbl = calloc(cap, sizeof(Str *));
        if (!tbl) fail("out of memory");
        for (uint32_t i = 0; i < internCap; i++) {
            if (!interned[i]) continue;
            uint32_t j = interned[i]->hash & (cap - 1);
            while (tbl[j]) j = (j + 1) & (cap - 1);
            tbl[j] = interned[i];
        }
        free(interned);
        interned = tbl;
        internCap = cap;
    }

    uint32_t i = h & (internCap - 1);
    while (interned[i]) {
        Str *e = interned[i];
        if (e->hash == h && e->len == len && !memcmp(e->data, s, len)) return obj(e);
        i = (i + 1) & (internCap - 1);
    }

    Str *str = alloc(sizeof(Str));
    str->kind = O_STR;
    str->len = len;
    str->hash = h;
    str->data = alloc(len + 1);
    memcpy(str->data, s, len);
    str->data[len] = 0;
    interned[i] = str;
    internCount++;
    return obj(str);
}

// --------------------------------------------------------------------- tables

static Table *newTable(void) {
    Table *t = alloc(sizeof(Table));
    t->kind = O_TAB;
    t->n = t->cap = 0;
    t->slots = NULL;
    return t;
}

// Keys are compared bitwise, so -0.0 has to fold into 0.0 first.
static Value normKey(Value k) { return isNum(k) && asNum(k) == 0 ? num(0) : k; }

static uint32_t hashValue(Value k) {
    if (isKind(k, O_STR)) return ((Str *)asObj(k))->hash;
    uint64_t x = k;
    x ^= x >> 33; x *= 0xFF51AFD7ED558CCDULL; x ^= x >> 33;
    return (uint32_t)x;
}

// Returns the slot for `k`: either the one holding it or the first free one.
static Slot *findSlot(Slot *slots, uint32_t cap, Value k) {
    uint32_t i = hashValue(k) & (cap - 1);
    while (!isNil(slots[i].key) && slots[i].key != k) i = (i + 1) & (cap - 1);
    return &slots[i];
}

static Value tabGet(Table *t, Value k) {
    if (!t->cap || isNil(k)) return NIL;
    return findSlot(t->slots, t->cap, normKey(k))->val;
}

static void tabSet(Table *t, Value key, Value v) {
    if (isNil(key)) fail("table index is nil");
    if (isNum(key) && asNum(key) != asNum(key)) fail("table index is NaN");
    Value k = normKey(key);
    if (t->n * 2 >= t->cap) {
        // Rehash into a bigger table.  Slots whose value went back to nil are
        // dropped here; that is the only time deleted keys are reclaimed.
        uint32_t cap = t->cap ? t->cap * 2 : 8;
        Slot *slots = alloc(cap * sizeof(Slot));
        for (uint32_t i = 0; i < cap; i++) slots[i].key = slots[i].val = NIL;
        uint32_t n = 0;
        for (uint32_t i = 0; i < t->cap; i++) {
            if (isNil(t->slots[i].key) || isNil(t->slots[i].val)) continue;
            *findSlot(slots, cap, t->slots[i].key) = t->slots[i];
            n++;
        }
        t->slots = slots;
        t->cap = cap;
        t->n = n;
    }
    Slot *s = findSlot(t->slots, t->cap, k);
    if (isNil(s->key)) { s->key = k; t->n++; }
    s->val = v;
}

// Lua's `#` on a table: the length of the sequence starting at 1.
static double tabLen(Table *t) {
    double n = 0;
    while (!isNil(tabGet(t, num(n + 1)))) n++;
    return n;
}

// ------------------------------------------------------------------ bytecode

// Must stay in the same order as Op in src/compiler/opcode.lua.
enum {
    MOVE, LOADK, GETTAB, SETTAB, NEWTAB, LEN, NOT, UNM, BNOT,
    ADD, SUB, MUL, DIV, IDIV, MOD, POW,
    BAND, BOR, BXOR, SHL, SHR, SAR,
    CONCAT, EQ, LT, JMP, JF, CALL, RET,
    CLOSURE, GETUPV, SETUPV, CLOSE, VARARG, SETLIST
};

typedef struct { const uint8_t *p, *end; } Reader;

static uint8_t r8(Reader *r) {
    if (r->p >= r->end) fail("truncated bytecode");
    return *r->p++;
}
static uint16_t r16(Reader *r) { uint16_t a = r8(r); return a | ((uint16_t)r8(r) << 8); }

static Proto *readProto(Reader *r) {
    Proto *p = alloc(sizeof(Proto));
    p->kind = O_PRO;
    p->numParams = r8(r);
    p->hasVararg = r8(r);
    p->numUpvals = r16(r);
    p->numConsts = r16(r);
    p->numOps = r16(r);

    p->upvals = alloc(p->numUpvals * sizeof(int16_t) + 1);
    for (int i = 0; i < p->numUpvals; i++) p->upvals[i] = (int16_t)r16(r);

    // Constant 0 is always nil, so LOADK dst,0 is the nil load.
    p->consts = alloc((p->numConsts + 1) * sizeof(Value));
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
    p->code = alloc(len + 1);
    memcpy(p->code, r->p, len);
    r->p += len;
    return p;
}

// ---------------------------------------------------------------- conversions

static double toNum(Value v, const char *what) {
    if (isNum(v)) return asNum(v);
    if (isKind(v, O_STR)) {
        Str *s = asObj(v);
        char *end;
        double d = strtod(s->data, &end);
        if (end != s->data && *end == 0) return d;
    }
    fail(what);
    return 0;
}

static int64_t toInt(Value v, const char *what) { return (int64_t)toNum(v, what); }

// Renders `v` into `buf` (must hold 32 bytes) and returns the text; for strings
// it returns the string's own storage and ignores the buffer.
static const char *toStr(Value v, char *buf, uint32_t *len) {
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
    else n = snprintf(buf, 32, "%s: %p", kindOf(v) == O_TAB ? "table" : "function", asObj(v));
    *len = (uint32_t)n;
    return buf;
}

// ---------------------------------------------------------------------- run

static Value stack[STACK];
static size_t stackTop;   // first free register slot
static Value globals;

static int call(Value fn, Value *args, int nargs, Value *ret, int nres);

// Executes `cl` with `nargs` arguments at `args`, writing at most `nres`
// results to `ret` (nres < 0 means "all of them") and returning how many
// results there were.
static int run(Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    Proto *p = cl->proto;
    if (stackTop + REGS > STACK) fail("stack overflow");

    Value *R = &stack[stackTop];
    size_t frame = stackTop;
    stackTop += REGS;

    R[0] = globals;
    int np = p->numParams;
    for (int i = 0; i < np; i++) R[i + 1] = i < nargs ? args[i] : NIL;
    for (int i = np + 1; i < REGS; i++) R[i] = NIL;

    // Extra arguments stay in the caller's frame, which outlives this one.
    Value *va = args + np;
    int nva = nargs > np ? nargs - np : 0;

    Upval *open = NULL;   // unordered list of open upvalues into this frame
    const uint8_t *code = p->code;
    int pc = 0, top = 0, nout = 0;

    for (;;) {
        if (pc < 0 || pc >= p->numOps) fail("pc out of range");
        const uint8_t *i = &code[pc++ * 4];
        uint8_t a = i[1], b = i[2], c = i[3];
        uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);

        switch (i[0]) {
        case MOVE: R[a] = R[b]; break;
        case LOADK: R[a] = bc <= p->numConsts ? p->consts[bc] : NIL; break;
        case GETTAB:
            if (!isKind(R[b], O_TAB)) fail("attempt to index a non-table value");
            R[a] = tabGet(asObj(R[b]), R[c]);
            break;
        case SETTAB:
            if (!isKind(R[a], O_TAB)) fail("attempt to index a non-table value");
            tabSet(asObj(R[a]), R[b], R[c]);
            break;
        case NEWTAB: R[a] = obj(newTable()); break;
        case LEN:
            if (isKind(R[b], O_STR)) R[a] = num(((Str *)asObj(R[b]))->len);
            else if (isKind(R[b], O_TAB)) R[a] = num(tabLen(asObj(R[b])));
            else fail("attempt to get length of a non-string/table value");
            break;
        case NOT: R[a] = boo(isFalsy(R[b])); break;
        case UNM: R[a] = num(-toNum(R[b], "attempt to negate a non-number")); break;
        case BNOT: R[a] = num((double)~toInt(R[b], "attempt to complement a non-number")); break;

#define ARITH(expr) { double x = toNum(R[b], "attempt to perform arithmetic on a non-number"), \
                             y = toNum(R[c], "attempt to perform arithmetic on a non-number"); \
                      R[a] = num(expr); break; }
#define BITOP(expr) { int64_t x = toInt(R[b], "attempt to perform bitwise op on a non-number"), \
                              y = toInt(R[c], "attempt to perform bitwise op on a non-number"); \
                      R[a] = num((double)(expr)); break; }

        case ADD: ARITH(x + y)
        case SUB: ARITH(x - y)
        case MUL: ARITH(x * y)
        case DIV: ARITH(x / y)
        case IDIV: ARITH(floor(x / y))
        case MOD: ARITH(x - floor(x / y) * y)
        case POW: ARITH(pow(x, y))
        case BAND: BITOP(x & y)
        case BOR: BITOP(x | y)
        case BXOR: BITOP(x ^ y)
        case SHL: BITOP((int64_t)((uint64_t)x << (y & 63)))
        case SHR: BITOP((int64_t)((uint64_t)x >> (y & 63)))
        case SAR: BITOP(x >> (y & 63))
        case CONCAT: {
            char xb[32], yb[32];
            uint32_t xl, yl;
            if ((!isNum(R[b]) && !isKind(R[b], O_STR)) || (!isNum(R[c]) && !isKind(R[c], O_STR)))
                fail("attempt to concatenate a non-string value");
            const char *x = toStr(R[b], xb, &xl), *y = toStr(R[c], yb, &yl);
            char *buf = alloc(xl + yl + 1);
            memcpy(buf, x, xl);
            memcpy(buf + xl, y, yl);
            R[a] = newStr(buf, xl + yl);
            break;
        }
        case EQ: R[a] = boo(R[b] == R[c]); break;
        case LT:
            if (isKind(R[b], O_STR) && isKind(R[c], O_STR)) {
                // Strings may contain NUL bytes, so compare by length, not strcmp.
                Str *x = asObj(R[b]), *y = asObj(R[c]);
                int d = memcmp(x->data, y->data, x->len < y->len ? x->len : y->len);
                R[a] = boo(d ? d < 0 : x->len < y->len);
            } else
                R[a] = boo(toNum(R[b], "attempt to compare incompatible values")
                         < toNum(R[c], "attempt to compare incompatible values"));
            break;
        case JMP: pc += (int16_t)bc; break;
        case JF: if (isFalsy(R[a])) pc += (int16_t)bc; break;
        case CALL: {
            int nargs2 = b ? b - 1 : top - a - 1;
            int want = c ? c - 1 : -1;
            if (a + 1 + nargs2 > REGS) fail("too many arguments");
            int got = call(R[a], &R[a + 1], nargs2, &R[a], want);
            if (a + got > REGS) fail("too many results");
            if (want < 0) top = a + got;
            else for (int j = got; j < want; j++) R[a + j] = NIL;
            break;
        }
        case RET:
            nout = b ? b - 1 : top - a;
            if (nres >= 0 && nout > nres) nout = nres;
            for (int j = 0; j < nout; j++) ret[j] = R[a + j];
            goto done;
        case CLOSURE: {
            Proto *sub = asObj(p->consts[bc]);
            Closure *n = alloc(sizeof(Closure));
            n->kind = O_CLO;
            n->proto = sub;
            n->upvals = alloc(sub->numUpvals * sizeof(Upval *) + 1);
            for (int j = 0; j < sub->numUpvals; j++) {
                int16_t d = sub->upvals[j];
                if (d < 0) { n->upvals[j] = cl->upvals[-d - 1]; continue; }
                // Reuse the open upvalue for this slot if there is one, so two
                // closures over the same local share it.
                Upval *u = open;
                while (u && u->slot != &R[d]) u = u->next;
                if (!u) {
                    u = alloc(sizeof(Upval));
                    u->slot = &R[d];
                    u->next = open;
                    open = u;
                }
                n->upvals[j] = u;
            }
            R[a] = obj(n);
            break;
        }
        case GETUPV: R[a] = *cl->upvals[b - 1]->slot; break;
        case SETUPV: *cl->upvals[a - 1]->slot = R[b]; break;
        case CLOSE: {
            Upval **link = &open;
            while (*link) {
                Upval *u = *link;
                if (u->slot < &R[a]) { link = &u->next; continue; }
                u->closed = *u->slot;
                u->slot = &u->closed;
                *link = u->next;
            }
            break;
        }
        case VARARG: {
            if (b == 1) {   // pack into a table: `function f(...xs)`
                Table *t = newTable();
                for (int j = 0; j < nva; j++) tabSet(t, num(j + 1), va[j]);
                R[a] = obj(t);
                break;
            }
            int want = b ? b - 1 : nva;
            if (a + want > REGS) fail("too many varargs");
            for (int j = 0; j < want; j++) R[a + j] = j < nva ? va[j] : NIL;
            if (!b) top = a + nva;
            break;
        }
        case SETLIST: {
            if (!isKind(R[a], O_TAB)) fail("attempt to index a non-table value");
            Table *t = asObj(R[a]);
            double idx = asNum(R[c]);
            for (int j = b; j < top; j++) tabSet(t, num(idx + (j - b)), R[j]);
            break;
        }
        default: fail("bad opcode");
        }
    }

done:
    // Anything still open points into this frame, which is about to go away.
    while (open) {
        open->closed = *open->slot;
        open->slot = &open->closed;
        open = open->next;
    }
    stackTop = frame;
    return nout;
}

static int call(Value fn, Value *args, int nargs, Value *ret, int nres) {
    if (isKind(fn, O_CLO)) return run(asObj(fn), args, nargs, ret, nres);
    if (isKind(fn, O_NAT)) {
        Value out[8];
        int got = ((Native *)asObj(fn))->fn(args, nargs, out);
        if (nres >= 0 && got > nres) got = nres;
        for (int i = 0; i < got; i++) ret[i] = out[i];
        return got;
    }
    fail("attempt to call a non-function value");
    return 0;
}

// ------------------------------------------------------------------- natives

static void writeValue(FILE *f, Value v) {
    char buf[32];
    uint32_t len;
    const char *s = toStr(v, buf, &len);
    fwrite(s, 1, len, f);
}

static int nativePrint(Value *args, int nargs, Value *ret) {
    (void)ret;
    for (int i = 0; i < nargs; i++) {
        if (i) putchar('\t');
        writeValue(stdout, args[i]);
    }
    putchar('\n');
    return 0;
}

static void defGlobal(const char *name, NativeFn fn) {
    Native *n = alloc(sizeof(Native));
    n->kind = O_NAT;
    n->fn = fn;
    tabSet(asObj(globals), newStr(name, (uint32_t)strlen(name)), obj(n));
}

// ---------------------------------------------------------------------- main

static uint8_t *readAll(FILE *f, size_t *outLen) {
    size_t cap = 1 << 16, len = 0;
    uint8_t *buf = malloc(cap);
    for (;;) {
        if (len == cap) { cap *= 2; buf = realloc(buf, cap); }
        if (!buf) fail("out of memory");
        size_t n = fread(buf + len, 1, cap - len, f);
        len += n;
        if (n == 0) break;
    }
    *outLen = len;
    return buf;
}

int main(int argc, char **argv) {
    const char *path = argc > 1 ? argv[1] : "-";
    size_t size;
    uint8_t *data;
    if (!strcmp(path, "-")) {
        data = readAll(stdin, &size);
    } else {
        FILE *f = fopen(path, "rb");
        if (!f) { perror(path); return 1; }
        data = readAll(f, &size);
        fclose(f);
    }

    if (size < 4 || memcmp(data, "ljbc", 4)) fail("not an ljbc image");
    Reader r = { data + 4, data + size };

    globals = obj(newTable());
    defGlobal("print", nativePrint);

    Proto *p = readProto(&r);
    Closure *cl = alloc(sizeof(Closure));
    cl->kind = O_CLO;
    cl->proto = p;
    cl->upvals = NULL;

    Value ret = NIL;
    if (run(cl, NULL, 0, &ret, 1) > 0) {
        writeValue(stdout, ret);
        putchar('\n');
    }
    return 0;
}
