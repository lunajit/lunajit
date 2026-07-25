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
#include <setjmp.h>
#include <stdbool.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#define REGS      256              // registers per frame
#define STACK    (REGS * 4096)     // total register slots
#define ARENA    (1 << 20)         // arena block size
#define NRET      64               // most results a native can return

typedef uint64_t Value;

// Errors unwind to the innermost pcall; with none active they end the process.
static jmp_buf *errJmp;
static Value errValue;
static Value newStrV(const char *s, uint32_t len);
static void writeValue(FILE *f, Value v);
static double toNum(Value v, const char *what);
static int64_t toInt(Value v, const char *what);

static void throwValue(Value v) {
    if (errJmp) { errValue = v; longjmp(*errJmp, 1); }
    fputs("lj: ", stderr);
    writeValue(stderr, v);
    fputc('\n', stderr);
    exit(1);
}

static void fail(const char *msg) { throwValue(newStrV(msg, (uint32_t)strlen(msg))); }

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
#define O_FFN 5
#define O_CT  6
#define O_CD  7

typedef struct { uint8_t kind; } Obj;
static uint8_t kindOf(Value v) { return isObj(v) ? ((Obj *)asObj(v))->kind : 0xFF; }
static bool isKind(Value v, uint8_t k) { return isObj(v) && ((Obj *)asObj(v))->kind == k; }

typedef struct {
    uint8_t kind;
    uint32_t len, hash;
    char *data;
} Str;

typedef struct Table Table;
typedef struct { Value key, val; } Slot;
struct Table {
    uint8_t kind;
    uint32_t n, cap;   // n counts occupied slots, including nil-valued ones
    Slot *slots;
    Table *meta;
};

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

// A bound foreign function: symbol and argument/return types are resolved
// once at bind time, so calls do no parsing. args[] holds one F_* type per
// parameter.
typedef struct {
    uint8_t kind;
    uint8_t ret;
    uint16_t nargs;
    void *fn;
    uint8_t args[];
} FFun;
static int callForeign(FFun *f, Value *args, int nargs, Value *ret, int nres);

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

static Value newStrV(const char *s, uint32_t len) { return newStr(s, len); }

// --------------------------------------------------------------------- tables

static Table *newTable(void) {
    Table *t = alloc(sizeof(Table));
    t->kind = O_TAB;
    t->n = t->cap = 0;
    t->slots = NULL;
    t->meta = NULL;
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

// --------------------------------------------------------------------- cdata
//
// Ctypes describe a C layout; cdata is a value of one. Built-in ctypes are
// interned (one instance each, so pointer equality is type identity); struct
// types are created per ffi.struct() call. A cdata object carries its payload
// inline: 8 bytes for scalars and pointers, ctype size for structs.

enum { CT_F32, CT_F64, CT_I8, CT_U8, CT_I16, CT_U16, CT_I32, CT_U32,
       CT_I64, CT_U64, CT_PTR, CT_STRUCT };

typedef struct CType CType;
typedef struct { Str *name; uint32_t offset; const CType *type; } CField;
struct CType {
    uint8_t kind;      // O_CT
    uint8_t ct;        // CT_*
    uint16_t nfields;
    uint32_t size, align;
    Str *tname;
    CField *fields;    // structs only
};

typedef struct {
    uint8_t kind;
    const CType *ct;
    uint8_t data[];
} CData;

static const struct { const char *name; uint8_t ct; uint32_t size, align; } CT_DEFS[] = {
    { "f32", CT_F32, 4, 4 }, { "f64", CT_F64, 8, 8 },
    { "i8",  CT_I8,  1, 1 }, { "u8",  CT_U8,  1, 1 },
    { "i16", CT_I16, 2, 2 }, { "u16", CT_U16, 2, 2 },
    { "i32", CT_I32, 4, 4 }, { "u32", CT_U32, 4, 4 },
    { "i64", CT_I64, 8, 8 }, { "u64", CT_U64, 8, 8 },
    { "ptr", CT_PTR, 8, 8 },
};
#define NCT ((int)(sizeof CT_DEFS / sizeof *CT_DEFS))

static CType ctBuiltins[NCT];
static bool ctInit;
static Value ctypeMetaTab = NIL;   // holds the shared __call for ctypes

static Value str(const char *s);

static void ctInitBuiltins(void) {
    if (ctInit) return;
    ctInit = true;
    for (int i = 0; i < NCT; i++) {
        ctBuiltins[i].kind = O_CT;
        ctBuiltins[i].ct = CT_DEFS[i].ct;
        ctBuiltins[i].nfields = 0;
        ctBuiltins[i].size = CT_DEFS[i].size;
        ctBuiltins[i].align = CT_DEFS[i].align;
        ctBuiltins[i].tname = asObj(str(CT_DEFS[i].name));
        ctBuiltins[i].fields = NULL;
    }
}

static const CType *ctypeByName(const char *name) {
    ctInitBuiltins();
    for (int i = 0; i < NCT; i++)
        if (!strcmp(name, CT_DEFS[i].name)) return &ctBuiltins[i];
    char msg[128];
    snprintf(msg, sizeof msg, "ffi: unknown type '%s'", name);
    fail(msg);
    return NULL;
}

static double scalarLoad(const uint8_t *p, int ct) {
    switch (ct) {
    case CT_F32: { float x; memcpy(&x, p, 4); return (double)x; }
    case CT_F64: { double x; memcpy(&x, p, 8); return x; }
    case CT_I8:  { int8_t x; memcpy(&x, p, 1); return x; }
    case CT_U8:  { uint8_t x; memcpy(&x, p, 1); return x; }
    case CT_I16: { int16_t x; memcpy(&x, p, 2); return x; }
    case CT_U16: { uint16_t x; memcpy(&x, p, 2); return x; }
    case CT_I32: { int32_t x; memcpy(&x, p, 4); return x; }
    case CT_U32: { uint32_t x; memcpy(&x, p, 4); return x; }
    case CT_I64: { int64_t x; memcpy(&x, p, 8); return (double)x; }
    case CT_U64: { uint64_t x; memcpy(&x, p, 8); return (double)x; }
    default: return 0;
    }
}

static void scalarStore(uint8_t *p, int ct, double d) {
    switch (ct) {
    case CT_F32: { float x = (float)d; memcpy(p, &x, 4); break; }
    case CT_F64: { double x = d; memcpy(p, &x, 8); break; }
    case CT_I8:  { int8_t x = (int8_t)(int64_t)d; memcpy(p, &x, 1); break; }
    case CT_U8:  { uint8_t x = (uint8_t)(uint64_t)(int64_t)d; memcpy(p, &x, 1); break; }
    case CT_I16: { int16_t x = (int16_t)(int64_t)d; memcpy(p, &x, 2); break; }
    case CT_U16: { uint16_t x = (uint16_t)(uint64_t)(int64_t)d; memcpy(p, &x, 2); break; }
    case CT_I32: { int32_t x = (int32_t)(int64_t)d; memcpy(p, &x, 4); break; }
    case CT_U32: { uint32_t x = (uint32_t)(uint64_t)(int64_t)d; memcpy(p, &x, 4); break; }
    case CT_I64: { int64_t x = (int64_t)d; memcpy(p, &x, 8); break; }
    case CT_U64: { uint64_t x = (uint64_t)(int64_t)d; memcpy(p, &x, 8); break; }
    default: break;
    }
}

static Value newCdata(const CType *ct) {
    size_t sz = ct->size < 8 ? 8 : ct->size;
    CData *c = alloc(sizeof(CData) + sz);
    c->kind = O_CD;
    c->ct = ct;
    memset(c->data, 0, sz);
    return obj(c);
}

static Value newPtrCdata(void *p) {
    ctInitBuiltins();
    Value v = newCdata(&ctBuiltins[CT_PTR]);
    memcpy(((CData *)asObj(v))->data, &p, 8);
    return v;
}

// Anything pointer-shaped: nil is NULL, strings are their bytes, ptr cdata is
// its payload, struct cdata decays to its address, numbers are raw addresses.
static void *valueToPtr(Value v) {
    if (isNil(v)) return NULL;
    if (isKind(v, O_STR)) return ((Str *)asObj(v))->data;
    if (isKind(v, O_CD)) {
        CData *c = asObj(v);
        if (c->ct->ct == CT_PTR) { void *p; memcpy(&p, c->data, 8); return p; }
        return c->data;
    }
    return (void *)(uintptr_t)toInt(v, "ffi: a pointer must be a string, cdata, number or nil");
}

// Struct field read; returns false when the field does not exist.
static bool cdataGet(CData *c, Value k, Value *out) {
    if (c->ct->ct != CT_STRUCT || !isKind(k, O_STR)) return false;
    Str *name = asObj(k);
    for (int i = 0; i < c->ct->nfields; i++) {
        CField *f = &c->ct->fields[i];
        if (f->name != name) continue;   // interned strings: pointer compare
        const uint8_t *p = c->data + f->offset;
        if (f->type->ct == CT_STRUCT) {
            Value sub = newCdata(f->type);
            memcpy(((CData *)asObj(sub))->data, p, f->type->size);
            *out = sub;
        } else if (f->type->ct == CT_PTR) {
            void *ptr;
            memcpy(&ptr, p, 8);
            *out = newPtrCdata(ptr);
        } else {
            *out = num(scalarLoad(p, f->type->ct));
        }
        return true;
    }
    return false;
}

// Struct field write; returns false when the field does not exist.
static bool cdataSet(CData *c, Value k, Value v) {
    if (c->ct->ct != CT_STRUCT || !isKind(k, O_STR)) return false;
    Str *name = asObj(k);
    for (int i = 0; i < c->ct->nfields; i++) {
        CField *f = &c->ct->fields[i];
        if (f->name != name) continue;
        uint8_t *p = c->data + f->offset;
        if (f->type->ct == CT_STRUCT) {
            if (!isKind(v, O_CD) || ((CData *)asObj(v))->ct != f->type)
                fail("ffi: incompatible struct field assignment");
            memcpy(p, ((CData *)asObj(v))->data, f->type->size);
        } else if (f->type->ct == CT_PTR) {
            void *ptr = valueToPtr(v);
            memcpy(p, &ptr, 8);
        } else {
            scalarStore(p, f->type->ct, toNum(v, "ffi: a number expected for this field"));
        }
        return true;
    }
    return false;
}

// Initializes a scalar or pointer cdata from a Value at construction time.
static void cdataInit(CData *c, Value v) {
    if (c->ct->ct == CT_PTR) {
        void *p = valueToPtr(v);
        memcpy(c->data, &p, 8);
        return;
    }
    if (isKind(v, O_CD)) {
        CData *s = asObj(v);
        if (s->ct->ct == CT_STRUCT || s->ct->ct == CT_PTR)
            fail("ffi: cannot convert this cdata to a number");
        scalarStore(c->data, c->ct->ct, scalarLoad(s->data, s->ct->ct));
        return;
    }
    scalarStore(c->data, c->ct->ct, toNum(v, "ffi: a number expected"));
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
    else if (kindOf(v) == O_CD) n = snprintf(buf, 32, "cdata<%s>: %p", ((CData *)asObj(v))->ct->tname->data, asObj(v));
    else if (kindOf(v) == O_CT) n = snprintf(buf, 32, "ctype<%s>", ((CType *)asObj(v))->tname->data);
    else n = snprintf(buf, 32, "%s: %p", kindOf(v) == O_TAB ? "table" : "function", asObj(v));
    *len = (uint32_t)n;
    return buf;
}

// ---------------------------------------------------------------------- run

static Value stack[STACK];
static size_t stackTop;   // first free register slot
static Value globals;
static Value compilerFn;  // the embedded compiler's compile() function, or NIL

static int call(Value fn, Value *args, int nargs, Value *ret, int nres);

// ------------------------------------------------------------- metamethods

// Order must match MM_* below; MM_ADD..MM_POW line up with ADD..POW.
static const char *MM_NAMES[] = {
    "__index", "__newindex", "__call", "__eq", "__lt", "__le", "__len",
    "__concat", "__unm", "__tostring",
    "__add", "__sub", "__mul", "__div", "__idiv", "__mod", "__pow"
};
enum { MM_INDEX, MM_NEWINDEX, MM_CALL, MM_EQ, MM_LT, MM_LE, MM_LEN,
       MM_CONCAT, MM_UNM, MM_TOSTRING, MM_ADD };
#define NMM ((int)(sizeof MM_NAMES / sizeof *MM_NAMES))
static Value mmName[NMM + 1];   // the extra slot holds the string "string"

// Only tables carry metatables; strings share the global `string` table as
// their __index, which is what makes ("x"):upper() work. Ctypes share one
// metatable providing __call (construction).
static Value getmeta(Value v, int mm) {
    if (isKind(v, O_TAB)) {
        Table *t = asObj(v);
        return t->meta ? tabGet(t->meta, mmName[mm]) : NIL;
    }
    if (isKind(v, O_STR) && mm == MM_INDEX) return tabGet(asObj(globals), mmName[NMM]);
    if (isKind(v, O_CT) && mm == MM_CALL && !isNil(ctypeMetaTab))
        return tabGet(asObj(ctypeMetaTab), mmName[MM_CALL]);
    return NIL;
}

static Value call1(Value fn, Value a, Value b) {
    Value args[2] = { a, b }, r = NIL;
    call(fn, args, 2, &r, 1);
    return r;
}

static Value index(Value t, Value k) {
    for (int depth = 0; depth < 64; depth++) {
        if (isKind(t, O_TAB)) {
            Value v = tabGet(asObj(t), k);
            if (!isNil(v)) return v;
        } else if (isKind(t, O_CD)) {
            Value v;
            if (!cdataGet(asObj(t), k, &v)) fail("cdata has no such field");
            return v;
        } else if (!isKind(t, O_STR)) {
            fail("attempt to index a non-table value");
        }
        Value h = getmeta(t, MM_INDEX);
        if (isNil(h)) return NIL;
        if (isKind(h, O_CLO) || isKind(h, O_NAT)) return call1(h, t, k);
        t = h;
    }
    fail("__index chain too long");
    return NIL;
}

static void newindex(Value t, Value k, Value v) {
    for (int depth = 0; depth < 64; depth++) {
        if (!isKind(t, O_TAB)) {
            if (isKind(t, O_CD)) {
                if (!cdataSet(asObj(t), k, v)) fail("cdata has no such field");
                return;
            }
            fail("attempt to index a non-table value");
        }
        Table *tt = asObj(t);
        if (!isNil(tabGet(tt, k)) || !tt->meta) { tabSet(tt, k, v); return; }
        Value h = tabGet(tt->meta, mmName[MM_NEWINDEX]);
        if (isNil(h)) { tabSet(tt, k, v); return; }
        if (isKind(h, O_CLO) || isKind(h, O_NAT)) {
            Value args[3] = { t, k, v }, r = NIL;
            call(h, args, 3, &r, 0);
            return;
        }
        t = h;
    }
    fail("__newindex chain too long");
}

// Binary metamethod fallback: whichever operand defines it wins.
static Value metaBin(int mm, Value x, Value y, const char *what) {
    Value h = getmeta(x, mm);
    if (isNil(h)) h = getmeta(y, mm);
    if (isNil(h)) fail(what);
    return call1(h, x, y);
}

// Numbers, and strings that look like numbers, are usable as numbers.
static bool coerce(Value v, double *out) {
    if (isNum(v)) { *out = asNum(v); return true; }
    if (isKind(v, O_STR)) {
        Str *s = asObj(v);
        char *end;
        double d = strtod(s->data, &end);
        if (end != s->data && *end == 0) { *out = d; return true; }
    }
    if (isKind(v, O_CD)) {
        CData *c = asObj(v);
        if (c->ct->ct == CT_STRUCT || c->ct->ct == CT_PTR) return false;
        *out = scalarLoad(c->data, c->ct->ct);
        return true;
    }
    return false;
}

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
        case GETTAB: R[a] = index(R[b], R[c]); break;
        case SETTAB: newindex(R[a], R[b], R[c]); break;
        case NEWTAB: R[a] = obj(newTable()); break;
        case LEN: {
            Value h = getmeta(R[b], MM_LEN);
            if (!isNil(h)) R[a] = call1(h, R[b], R[b]);
            else if (isKind(R[b], O_STR)) R[a] = num(((Str *)asObj(R[b]))->len);
            else if (isKind(R[b], O_TAB)) R[a] = num(tabLen(asObj(R[b])));
            else fail("attempt to get length of a non-string/table value");
            break;
        }
        case NOT: R[a] = boo(isFalsy(R[b])); break;
        case UNM: {
            double x;
            if (coerce(R[b], &x)) R[a] = num(-x);
            else R[a] = metaBin(MM_UNM, R[b], R[b], "attempt to negate a non-number");
            break;
        }
        case BNOT: R[a] = num((double)~toInt(R[b], "attempt to complement a non-number")); break;

#define ARITH(expr) { double x, y; \
                      if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = num(expr); \
                      else R[a] = metaBin(MM_ADD + (i[0] - ADD), R[b], R[c], \
                                          "attempt to perform arithmetic on a non-number"); \
                      break; }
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
            if ((!isNum(R[b]) && !isKind(R[b], O_STR)) || (!isNum(R[c]) && !isKind(R[c], O_STR))) {
                R[a] = metaBin(MM_CONCAT, R[b], R[c], "attempt to concatenate a non-string value");
                break;
            }
            const char *x = toStr(R[b], xb, &xl), *y = toStr(R[c], yb, &yl);
            char *buf = alloc(xl + yl + 1);
            memcpy(buf, x, xl);
            memcpy(buf + xl, y, yl);
            R[a] = newStr(buf, xl + yl);
            break;
        }
        case EQ:
            if (R[b] == R[c]) R[a] = TRUE;
            else if ((isKind(R[b], O_CD) || isKind(R[c], O_CD))) {
                // Numeric cdata compares with numbers by value.
                double x, y;
                R[a] = boo(coerce(R[b], &x) && coerce(R[c], &y) && x == y);
            }
            else if (isKind(R[b], O_TAB) && isKind(R[c], O_TAB) && !isNil(getmeta(R[b], MM_EQ)))
                R[a] = boo(!isFalsy(call1(getmeta(R[b], MM_EQ), R[b], R[c])));
            else R[a] = FALSE;
            break;
        case LT:
            if (isKind(R[b], O_STR) && isKind(R[c], O_STR)) {
                // Strings may contain NUL bytes, so compare by length, not strcmp.
                Str *x = asObj(R[b]), *y = asObj(R[c]);
                int d = memcmp(x->data, y->data, x->len < y->len ? x->len : y->len);
                R[a] = boo(d ? d < 0 : x->len < y->len);
            } else {
                double x, y;
                if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = boo(x < y);
                else R[a] = boo(!isFalsy(metaBin(MM_LT, R[b], R[c],
                                                 "attempt to compare incompatible values")));
            }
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
                tabSet(t, newStr("n", 1), num(nva));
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
    if (isKind(fn, O_FFN)) return callForeign(asObj(fn), args, nargs, ret, nres);
    if (isKind(fn, O_NAT)) {
        Value out[8];
        int got = ((Native *)asObj(fn))->fn(args, nargs, out);
        if (nres >= 0 && got > nres) got = nres;
        for (int i = 0; i < got; i++) ret[i] = out[i];
        return got;
    }
    Value h = getmeta(fn, MM_CALL);
    if (!isNil(h)) {
        Value buf[REGS];
        if (nargs > REGS - 1) fail("too many arguments");
        buf[0] = fn;
        for (int i = 0; i < nargs; i++) buf[i + 1] = args[i];
        return call(h, buf, nargs + 1, ret, nres);
    }
    fail("attempt to call a non-function value");
    return 0;
}

// ----------------------------------------------------------------------- ffi
//
// A minimal foreign function interface. `ffi.lib(name, defs)` opens a shared
// library and returns a table of bound functions; `lib:bind(name, args, ret)`
// binds one. Every argument type is either integer-class (up to 64 bits) or a
// double, so a single hand-written trampoline per ABI is all the backend
// needs. Types are parsed once at bind time; a bound FFun only converts
// Values and jumps.

#if !defined(__x86_64__) || defined(_WIN32)
#error "lj's ffi currently requires x86-64 with the SysV ABI (linux or macos)"
#endif

static Str *checkStr(Value v, const char *what);
static Table *checkTab(Value v, const char *what);
static Value str(const char *s);

#include <dlfcn.h>

// ffiCall(fn, iargs, dargs, out, nd): calls fn with the SysV AMD64 ABI,
// loading the integer-class argument registers from iargs[0..5] and xmm0-7
// from dargs[0..7]. rax comes back in out[0], xmm0 in out[1]. al is set to nd
// so variadic callees (printf & co) know how many vector registers are live.
extern void ffiCall(void *fn, const uint64_t *iargs, const double *dargs,
                    uint64_t *out, long nd);

#ifdef __APPLE__
#define FFICALL_SYM "_ffiCall"
#else
#define FFICALL_SYM "ffiCall"
#endif

__asm__(
    ".text\n"
    ".globl " FFICALL_SYM "\n"
    FFICALL_SYM ":\n"
    "movq %rdi, %r10\n"        // fn
    "movq %r8, %rax\n"         // al = number of vector registers used
    "movq %rcx, %r11\n"        // out (kept on the stack across the call)
    // movq, not movsd: f32 arguments arrive as raw bits in the low 32.
    "movq 0(%rdx), %xmm0\n"
    "movq 8(%rdx), %xmm1\n"
    "movq 16(%rdx), %xmm2\n"
    "movq 24(%rdx), %xmm3\n"
    "movq 32(%rdx), %xmm4\n"
    "movq 40(%rdx), %xmm5\n"
    "movq 48(%rdx), %xmm6\n"
    "movq 56(%rdx), %xmm7\n"
    "movq 0(%rsi), %rdi\n"
    "movq 16(%rsi), %rdx\n"
    "movq 32(%rsi), %r8\n"
    "movq 40(%rsi), %r9\n"
    "movq 24(%rsi), %rcx\n"
    "movq 8(%rsi), %rsi\n"
    "pushq %r11\n"              // also aligns rsp to 16 for the call
    "call *%r10\n"
    "popq %r11\n"
    "movq %rax, 0(%r11)\n"
    "movsd %xmm0, 8(%r11)\n"
    "ret\n"
#ifndef __APPLE__
    ".section .note.GNU-stack,\"\",@progbits\n"
    ".previous\n"   // back to .text: leaving the assembler in the note
                    // section corrupts everything compiled after this block
#endif
);
enum {
    F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR
};

// Signature types for ffi functions. Canonical names only; void/bool/str are
// valid here but not as cdata (str is a borrowed char*, not a ctype).
static int ffiType(const char *s) {
    static const struct { const char *name; int type; } TYPES[] = {
        { "void", F_VOID }, { "bool", F_BOOL }, { "str", F_STR },
        { "f32", F_F32 }, { "f64", F_DOUBLE },
        { "i8", F_INT }, { "i16", F_INT }, { "i32", F_INT }, { "i64", F_I64 },
        { "u8", F_INT }, { "u16", F_INT }, { "u32", F_INT }, { "u64", F_U64 },
        { "ptr", F_PTR },
    };
    for (size_t i = 0; i < sizeof TYPES / sizeof *TYPES; i++)
        if (!strcmp(s, TYPES[i].name)) return TYPES[i].type;
    char msg[128];
    snprintf(msg, sizeof msg, "ffi: unknown type '%s'", s);
    fail(msg);
    return 0;
}

// Converts one Value into the next free integer or double argument slot.
static void ffiMarshal(Value v, int type, uint64_t *iargs, int *ni, double *dargs, int *nd) {
    switch (type) {
    case F_DOUBLE:
        if (*nd == 8) fail("ffi: too many floating-point arguments (max 8)");
        dargs[(*nd)++] = toNum(v, "ffi: a number argument expected");
        return;
    case F_F32: {
        if (*nd == 8) fail("ffi: too many floating-point arguments (max 8)");
        float f = (float)toNum(v, "ffi: a number argument expected");
        uint64_t bits = 0;
        memcpy(&bits, &f, 4);   // passed raw in the low 32 bits of the xmm
        ((uint64_t *)dargs)[(*nd)++] = bits;
        return;
    }
    case F_STR: {
        if (*ni == 6) fail("ffi: too many integer-class arguments (max 6)");
        if (!isKind(v, O_STR) && !isKind(v, O_CD)) fail("ffi: a string argument expected");
        iargs[(*ni)++] = (uint64_t)(uintptr_t)valueToPtr(v);
        return;
    }
    case F_PTR:
        if (*ni == 6) fail("ffi: too many integer-class arguments (max 6)");
        iargs[(*ni)++] = (uint64_t)(uintptr_t)valueToPtr(v);
        return;
    case F_BOOL:
        if (*ni == 6) fail("ffi: too many integer-class arguments (max 6)");
        iargs[(*ni)++] = isFalsy(v) ? 0 : 1;
        return;
    default:
        if (*ni == 6) fail("ffi: too many integer-class arguments (max 6)");
        iargs[(*ni)++] = (uint64_t)toInt(v, "ffi: a number argument expected");
        return;
    }
}

// Executes a bound foreign function.
static int callForeign(FFun *f, Value *args, int nargs, Value *ret, int nres) {
    if (nargs != (int)f->nargs) fail("ffi: wrong number of arguments");
    uint64_t iargs[6] = { 0 };
    double dargs[8] = { 0 };
    int ni = 0, nd = 0;
    for (int i = 0; i < nargs; i++) ffiMarshal(args[i], f->args[i], iargs, &ni, dargs, &nd);

    uint64_t out[2] = { 0, 0 };
    ffiCall(f->fn, iargs, dargs, out, nd);

    if (f->ret == F_VOID || nres == 0) return 0;
    switch (f->ret) {
    case F_BOOL:   ret[0] = boo(out[0] != 0); break;
    case F_INT:    ret[0] = num((double)(int32_t)(uint32_t)out[0]); break;
    case F_I64:    ret[0] = num((double)(int64_t)out[0]); break;
    case F_U64:    ret[0] = num((double)out[0]); break;
    case F_F32:    { uint32_t lo = (uint32_t)out[1]; float x; memcpy(&x, &lo, 4); ret[0] = num((double)x); break; }
    case F_DOUBLE: { union { uint64_t u; double d; } c = { out[1] }; ret[0] = num(c.d); break; }
    case F_STR:
        ret[0] = out[0] ? newStr((const char *)(uintptr_t)out[0], (uint32_t)strlen((const char *)(uintptr_t)out[0])) : NIL;
        break;
    default:       ret[0] = out[0] ? newPtrCdata((void *)(uintptr_t)out[0]) : NIL; break;  // F_PTR
    }
    return 1;
}

// Open library handles, kept forever (the arena philosophy: never freed).
static void *ffiHandles[64];
static int ffiHandleCount;

static int ffiOpen(const char *name) {
    void *h = NULL;
    if (!name || !strcmp(name, "c")) h = dlopen(NULL, RTLD_LAZY | RTLD_GLOBAL);
    if (!h && name) {
        h = dlopen(name, RTLD_LAZY | RTLD_GLOBAL);
        // A bare name like "m" is expanded to libm.so / libm.dylib; anything
        // with a path or an extension ("libm.so.6", "./x.dll") is used as-is.
        if (!h && !strchr(name, '/') && !strchr(name, '.')) {
            static const char *FORMS[] = { "lib%s.so", "lib%s.dylib", "%s.dll" };
            char buf[256];
            for (int i = 0; i < 3 && !h; i++) {
                snprintf(buf, sizeof buf, FORMS[i], name);
                h = dlopen(buf, RTLD_LAZY | RTLD_GLOBAL);
            }
        }
    }
    if (!h) {
        char msg[300];
        snprintf(msg, sizeof msg, "ffi: cannot open library '%s'", name ? name : "c");
        fail(msg);
    }
    if (ffiHandleCount == 64) fail("ffi: too many open libraries");
    ffiHandles[ffiHandleCount] = h;
    return ffiHandleCount++;
}

// Binds `name` in library `h`: resolves the symbol, parses the types, and
// returns the prepared function object.
static Value ffiBind(void *h, const char *name, Table *argsT, const char *retName) {
    void *sym = dlsym(h, name);
    if (!sym) {
        char msg[300];
        snprintf(msg, sizeof msg, "ffi: symbol '%s' not found", name);
        fail(msg);
    }
    int nargs = argsT ? (int)tabLen(argsT) : 0;
    FFun *f = alloc(sizeof(FFun) + (size_t)nargs);
    f->kind = O_FFN;
    f->fn = sym;
    f->ret = (uint8_t)ffiType(retName);
    f->nargs = (uint16_t)nargs;
    for (int i = 0; i < nargs; i++) {
        Str *t = checkStr(tabGet(argsT, num(i + 1)), "ffi: argument types must be strings");
        f->args[i] = (uint8_t)ffiType(t->data);
    }
    return obj(f);
}

// One entry of a defs table: { args, ret } or { args = ..., ret = ... }.
static void ffiDefInto(void *h, Table *lib, Value key, Table *def) {
    Value args = tabGet(def, str("args"));
    if (isNil(args)) args = tabGet(def, num(1));
    Value ret = tabGet(def, str("ret"));
    if (isNil(ret)) ret = tabGet(def, num(2));
    Table *argsT = isNil(args) ? NULL : checkTab(args, "ffi: def args must be a table");
    const char *retName = isNil(ret) ? "void" : checkStr(ret, "ffi: def ret must be a string")->data;
    tabSet(lib, key, ffiBind(h, ((Str *)asObj(key))->data, argsT, retName));
}
// ------------------------------------------------------------------- natives

// Natives read their arguments before writing results, because `ret` may
// overlap `args`. They return at most NRET values.
static Value str(const char *s) { return newStr(s, (uint32_t)strlen(s)); }

#define NAT(name) static int name(Value *a, int n, Value *r)
#define ARG(i) ((i) < n ? a[i] : NIL)

static void writeValue(FILE *f, Value v) {
    char buf[32];
    uint32_t len;
    const char *s = toStr(v, buf, &len);
    fwrite(s, 1, len, f);
}

static Str *checkStr(Value v, const char *what) {
    if (!isKind(v, O_STR)) fail(what);
    return asObj(v);
}
static Table *checkTab(Value v, const char *what) {
    if (!isKind(v, O_TAB)) fail(what);
    return asObj(v);
}
static double checkNum(Value v, const char *what) {
    double d;
    if (!coerce(v, &d)) fail(what);
    return d;
}

NAT(natType) {
    const char *t = "nil";
    Value v = ARG(0);
    if (isNum(v)) t = "number";
    else if (v == TRUE || v == FALSE) t = "boolean";
    else if (isKind(v, O_STR)) t = "string";
    else if (isKind(v, O_TAB)) t = "table";
    else if (isKind(v, O_CD) || isKind(v, O_CT)) t = "cdata";
    else if (!isNil(v)) t = "function";
    r[0] = newStr(t, (uint32_t)strlen(t));
    return 1;
}

NAT(natRawget) { Table *t = checkTab(ARG(0), "rawget expects a table"); r[0] = tabGet(t, ARG(1)); return 1; }
NAT(natRawset) { Table *t = checkTab(ARG(0), "rawset expects a table"); Value k = ARG(1), v = ARG(2); tabSet(t, k, v); r[0] = obj(t); return 1; }
NAT(natRawlen) { Value v = ARG(0); r[0] = num(isKind(v, O_STR) ? ((Str *)asObj(v))->len : tabLen(checkTab(v, "rawlen expects a table or string"))); return 1; }
NAT(natRawequal) { r[0] = boo(ARG(0) == ARG(1)); return 1; }

NAT(natTostring) {
    char buf[32];
    uint32_t len;
    const char *s = toStr(ARG(0), buf, &len);
    r[0] = newStr(s, len);
    return 1;
}

NAT(natTonumber) {
    Value v = ARG(0);
    double base = isNil(ARG(1)) ? 10 : checkNum(ARG(1), "tonumber base must be a number");
    if (base != 10) {
        Str *s = checkStr(v, "tonumber with a base expects a string");
        char *end;
        long l = strtol(s->data, &end, (int)base);
        r[0] = (end != s->data && *end == 0) ? num((double)l) : NIL;
        return 1;
    }
    double d;
    r[0] = coerce(v, &d) ? num(d) : NIL;
    return 1;
}

// next(t, k): walks the hash slots, skipping keys whose value is nil.
NAT(natNext) {
    Table *t = checkTab(ARG(0), "next expects a table");
    Value k = ARG(1);
    uint32_t i = 0;
    if (!isNil(k)) {
        if (!t->cap) { r[0] = NIL; return 1; }
        i = (uint32_t)(findSlot(t->slots, t->cap, normKey(k)) - t->slots) + 1;
    }
    for (; i < t->cap; i++) {
        if (isNil(t->slots[i].key) || isNil(t->slots[i].val)) continue;
        r[0] = t->slots[i].key;
        r[1] = t->slots[i].val;
        return 2;
    }
    r[0] = NIL;
    return 1;
}

NAT(natSetmetatable) {
    Table *t = checkTab(ARG(0), "setmetatable expects a table");
    Value mt = ARG(1);
    t->meta = isNil(mt) ? NULL : checkTab(mt, "metatable must be a table or nil");
    r[0] = obj(t);
    return 1;
}

NAT(natGetmetatable) {
    Value v = ARG(0);
    Table *t = isKind(v, O_TAB) ? ((Table *)asObj(v))->meta : NULL;
    r[0] = t ? obj(t) : NIL;
    return 1;
}

NAT(natError) { (void)n; (void)r; throwValue(ARG(0)); return 0; }

NAT(natPcall) {
    if (n < 1) fail("pcall expects a function");
    Value fn = a[0];
    Value args[REGS];
    int nargs = n - 1;
    if (nargs > REGS) fail("too many arguments");
    for (int i = 0; i < nargs; i++) args[i] = a[i + 1];

    jmp_buf jb, *prev = errJmp;
    size_t savedStack = stackTop;
    errJmp = &jb;
    if (setjmp(jb)) {
        errJmp = prev;
        stackTop = savedStack;
        r[0] = FALSE;
        r[1] = errValue;
        return 2;
    }
    int got = call(fn, args, nargs, r + 1, NRET - 1);
    errJmp = prev;
    r[0] = TRUE;
    return got + 1;
}

NAT(natUnpack) {
    Table *t = checkTab(ARG(0), "unpack expects a table");
    double i = isNil(ARG(1)) ? 1 : checkNum(ARG(1), "unpack index must be a number");
    double j = isNil(ARG(2)) ? tabLen(t) : checkNum(ARG(2), "unpack index must be a number");
    int got = 0;
    for (; i <= j && got < NRET; i++) r[got++] = tabGet(t, num(i));
    return got;
}

NAT(natSub) {
    Str *s = checkStr(ARG(0), "string.sub expects a string");
    double len = s->len;
    double i = isNil(ARG(1)) ? 1 : checkNum(ARG(1), "string.sub expects a number");
    double j = isNil(ARG(2)) ? -1 : checkNum(ARG(2), "string.sub expects a number");
    if (i < 0) i = len + i + 1;
    if (j < 0) j = len + j + 1;
    if (i < 1) i = 1;
    if (j > len) j = len;
    r[0] = j < i ? newStr("", 0) : newStr(s->data + (int)i - 1, (uint32_t)(j - i + 1));
    return 1;
}

NAT(natByte) {
    Str *s = checkStr(ARG(0), "string.byte expects a string");
    double i = isNil(ARG(1)) ? 1 : checkNum(ARG(1), "string.byte expects a number");
    double j = isNil(ARG(2)) ? i : checkNum(ARG(2), "string.byte expects a number");
    if (i < 0) i = s->len + i + 1;
    if (j < 0) j = s->len + j + 1;
    if (i < 1) i = 1;
    if (j > s->len) j = s->len;
    int got = 0;
    for (; i <= j && got < NRET; i++) r[got++] = num((uint8_t)s->data[(int)i - 1]);
    return got;
}

NAT(natChar) {
    char buf[NRET];
    int len = n > NRET ? NRET : n;
    for (int i = 0; i < len; i++) buf[i] = (char)(int)checkNum(a[i], "string.char expects numbers");
    r[0] = newStr(buf, (uint32_t)len);
    return 1;
}

// load(str, name?): turns an ljbc chunk or — via the embedded compiler — a
// source string into a callable function. Returns nil plus a message when the
// input is neither loadable bytecode nor compilable source.
NAT(natLoad) {
    Str *s = checkStr(ARG(0), "load expects a string");
    const uint8_t *data = (const uint8_t *)s->data;
    size_t size = s->len;
    if (size < 4 || memcmp(data, "ljbc", 4)) {
        if (isNil(compilerFn)) { r[0] = NIL; r[1] = str("not an lj bytecode chunk"); return 2; }
        Value args[2] = { ARG(0), ARG(1) }, out[2] = { NIL, NIL };
        call(compilerFn, args, 2, out, 2);
        if (!isKind(out[0], O_STR)) {
            r[0] = NIL;
            r[1] = isNil(out[1]) ? str("compilation failed") : out[1];
            return 2;
        }
        Str *bc = asObj(out[0]);
        data = (const uint8_t *)bc->data;
        size = bc->len;
    }
    Reader rd = { data + 4, data + size };
    Closure *cl = alloc(sizeof(Closure));
    cl->kind = O_CLO;
    cl->proto = readProto(&rd);
    cl->upvals = NULL;
    r[0] = obj(cl);
    return 1;
}

// --- raw file handles -------------------------------------------------------
// Files are exposed as small integer ids; src/stdlib/init.lua wraps them in
// the usual file objects. 0, 1 and 2 are stdin, stdout and stderr.

#define MAXFILES 64
static FILE *files[MAXFILES];

static FILE *checkFile(Value v) {
    double id = checkNum(v, "expected a file handle");
    if (id < 0 || id >= MAXFILES || !files[(int)id]) fail("attempt to use a closed file");
    return files[(int)id];
}

NAT(natFopen) {
    (void)n;
    Str *path = checkStr(ARG(0), "io.open expects a path");
    Str *mode = checkStr(ARG(1), "io.open expects a mode");
    int slot = 3;
    while (slot < MAXFILES && files[slot]) slot++;
    if (slot == MAXFILES) { r[0] = NIL; r[1] = str("too many open files"); return 2; }
    FILE *f = fopen(path->data, mode->data);
    if (!f) { r[0] = NIL; r[1] = str("cannot open file"); return 2; }
    files[slot] = f;
    r[0] = num(slot);
    return 1;
}

NAT(natFclose) {
    (void)n;
    double id = checkNum(ARG(0), "expected a file handle");
    if (id >= 3 && id < MAXFILES && files[(int)id]) {
        fclose(files[(int)id]);
        files[(int)id] = NULL;
    }
    r[0] = TRUE;
    return 1;
}

// Reads exactly `count` bytes, or as many as remain; nil once at EOF.
NAT(natFread) {
    (void)n;
    FILE *f = checkFile(ARG(0));
    long count = (long)checkNum(ARG(1), "expected a byte count");
    if (count <= 0) { r[0] = str(""); return 1; }
    char *buf = malloc((size_t)count);
    if (!buf) fail("out of memory");
    size_t got = fread(buf, 1, (size_t)count, f);
    r[0] = got ? newStr(buf, (uint32_t)got) : NIL;
    free(buf);
    return 1;
}

NAT(natFreadline) {
    (void)n;
    FILE *f = checkFile(ARG(0));
    bool keep = !isFalsy(ARG(1));
    size_t cap = 128, len = 0;
    char *buf = malloc(cap);
    if (!buf) fail("out of memory");
    int ch;
    while ((ch = fgetc(f)) != EOF) {
        if (len + 1 >= cap) { cap *= 2; buf = realloc(buf, cap); if (!buf) fail("out of memory"); }
        if (ch == '\n') { if (keep) buf[len++] = '\n'; break; }
        buf[len++] = (char)ch;
    }
    r[0] = (ch == EOF && len == 0) ? NIL : newStr(buf, (uint32_t)len);
    free(buf);
    return 1;
}

NAT(natFreadall) {
    (void)n;
    FILE *f = checkFile(ARG(0));
    size_t cap = 4096, len = 0;
    char *buf = malloc(cap);
    for (;;) {
        if (len == cap) { cap *= 2; buf = realloc(buf, cap); }
        if (!buf) fail("out of memory");
        size_t got = fread(buf + len, 1, cap - len, f);
        len += got;
        if (got == 0) break;
    }
    r[0] = newStr(buf, (uint32_t)len);
    free(buf);
    return 1;
}

NAT(natFwrite) {
    FILE *f = checkFile(ARG(0));
    for (int i = 1; i < n; i++) writeValue(f, a[i]);
    r[0] = TRUE;
    return 1;
}

NAT(natFseek) {
    (void)n;
    FILE *f = checkFile(ARG(0));
    Str *whence = checkStr(ARG(1), "seek expects a whence string");
    long off = (long)checkNum(ARG(2), "seek expects an offset");
    int mode = SEEK_CUR;
    if (!strcmp(whence->data, "set")) mode = SEEK_SET;
    else if (!strcmp(whence->data, "end")) mode = SEEK_END;
    else if (strcmp(whence->data, "cur")) { r[0] = NIL; r[1] = str("invalid whence"); return 2; }
    if (fseek(f, off, mode)) { r[0] = NIL; r[1] = str("seek failed"); return 2; }
    r[0] = num((double)ftell(f));
    return 1;
}

NAT(natFflush) { (void)n; fflush(checkFile(ARG(0))); r[0] = TRUE; return 1; }

static int natFfiBind(Value *a, int n, Value *r);

// ffi.lib(name?, defs?): opens a library and returns a table of bound
// functions. `name` is nil/"c" for the process, or a library name ("m"
// resolves to libm.so/libm.dylib). defs maps names to { args, ret }.
NAT(natFfiLib) {
    Value nv = ARG(0);
    int hi = ffiOpen(isNil(nv) ? NULL : checkStr(nv, "ffi.lib expects a library name")->data);

    Table *lib = newTable();
    tabSet(lib, str("__h"), num(hi));
    Native *bind = alloc(sizeof(Native));
    bind->kind = O_NAT;
    bind->fn = natFfiBind;
    tabSet(lib, str("bind"), obj(bind));

    Value defs = ARG(1);
    if (!isNil(defs)) {
        Table *d = checkTab(defs, "ffi.lib defs must be a table");
        for (uint32_t i = 0; i < d->cap; i++) {
            Slot s = d->slots[i];
            if (isKind(s.key, O_STR) && isKind(s.val, O_TAB) && !isNil(s.val))
                ffiDefInto(ffiHandles[hi], lib, s.key, asObj(s.val));
        }
    }
    r[0] = obj(lib);
    return 1;
}

// lib:bind(name, args, ret): binds a single function into the table and
// returns it. All type parsing happens here, never at call time.
NAT(natFfiBind) {
    Table *lib = checkTab(ARG(0), "bind must be called as lib:bind(name, args, ret)");
    Value hv = tabGet(lib, str("__h"));
    if (!isNum(hv)) fail("ffi: bind on something that is not an ffi library");
    Str *name = checkStr(ARG(1), "ffi: bind expects a function name");
    Table *argsT = isNil(ARG(2)) ? NULL : checkTab(ARG(2), "ffi: bind args must be a table");
    const char *ret = isNil(ARG(3)) ? "void" : checkStr(ARG(3), "ffi: bind ret must be a string")->data;
    Value f = ffiBind(ffiHandles[(int)asNum(hv)], name->data, argsT, ret);
    tabSet(lib, ARG(1), f);
    r[0] = f;
    return 1;
}

// ffi.type(name): the interned ctype object for a built-in type. Calling it
// constructs a cdata; structs come from ffi.struct().
NAT(natFfiType) {
    (void)n;
    Str *s = checkStr(ARG(0), "ffi.type expects a type name");
    r[0] = obj((void *)ctypeByName(s->data));
    return 1;
}

static void ffiAddField(CField *fields, int *nf, Str *name, Value ty) {
    if (*nf == 64) fail("ffi.struct: too many fields");
    const CType *ft;
    if (isKind(ty, O_CT)) ft = asObj(ty);
    else if (isKind(ty, O_STR)) ft = ctypeByName(((Str *)asObj(ty))->data);
    else { fail("ffi.struct: a field type must be a type name or ctype"); return; }
    fields[*nf].name = name;
    fields[*nf].type = ft;
    fields[*nf].offset = 0;
    (*nf)++;
}

// Parses one "name: type" entry (ws-tolerant).
static void ffiParseField(char *s, CField *fields, int *nf) {
    while (*s == ' ' || *s == '\t') s++;
    char *colon = strchr(s, ':');
    if (!colon) fail("ffi.struct: expected 'name: type'");
    char *end = colon;
    while (end > s && (end[-1] == ' ' || end[-1] == '\t')) end--;
    char *ty = colon + 1;
    while (*ty == ' ' || *ty == '\t') ty++;
    char *tyEnd = ty + strlen(ty);
    while (tyEnd > ty && (tyEnd[-1] == ' ' || tyEnd[-1] == '\t' || tyEnd[-1] == '\r')) *--tyEnd = 0;
    if (end == s || !*ty) fail("ffi.struct: expected 'name: type'");
    Str *name = asObj(newStr(s, (uint32_t)(end - s)));
    ffiAddField(fields, nf, name, newStr(ty, (uint32_t)(tyEnd - ty)));
}

// ffi.struct(spec): a new struct ctype. spec is a list of {name, type}
// tables or "name: type" strings, or one "name: type, ..." string.
NAT(natFfiStruct) {
    ctInitBuiltins();
    CField fields[64];
    int nf = 0;
    Value spec = ARG(0);
    if (isKind(spec, O_TAB)) {
        Table *t = asObj(spec);
        int len = (int)tabLen(t);
        for (int i = 1; i <= len; i++) {
            Value e = tabGet(t, num(i));
            if (isKind(e, O_TAB)) {
                Table *et = asObj(e);
                Str *nm = checkStr(tabGet(et, num(1)), "ffi.struct: a field name must be a string");
                ffiAddField(fields, &nf, nm, tabGet(et, num(2)));
            } else if (isKind(e, O_STR)) {
                Str *es = asObj(e);
                char *copy = alloc(es->len + 1);
                memcpy(copy, es->data, es->len + 1);
                ffiParseField(copy, fields, &nf);
            } else {
                fail("ffi.struct: entries must be {name, type} tables or 'name: type' strings");
            }
        }
    } else if (isKind(spec, O_STR)) {
        Str *ss = asObj(spec);
        char *copy = alloc(ss->len + 1);
        memcpy(copy, ss->data, ss->len + 1);
        char *p = copy;
        for (;;) {
            char *sep = strpbrk(p, ",\n");
            if (sep) *sep = 0;
            while (*p == ' ' || *p == '\t' || *p == '\r' || *p == '\n') p++;
            if (*p) ffiParseField(p, fields, &nf);
            if (!sep) break;
            p = sep + 1;
        }
    } else {
        fail("ffi.struct expects a table or a string");
    }

    // C layout rules: each field aligned to its type, the struct to the max.
    uint32_t off = 0, align = 1;
    for (int i = 0; i < nf; i++) {
        uint32_t fa = fields[i].type->align;
        off = (off + fa - 1) & ~(fa - 1);
        fields[i].offset = off;
        off += fields[i].type->size;
        if (fa > align) align = fa;
    }

    CType *st = alloc(sizeof(CType));
    st->kind = O_CT;
    st->ct = CT_STRUCT;
    st->nfields = (uint16_t)nf;
    st->align = align;
    st->size = (off + align - 1) & ~(align - 1);
    st->tname = asObj(str("struct"));
    st->fields = alloc((size_t)(nf ? nf : 1) * sizeof(CField));
    memcpy(st->fields, fields, (size_t)nf * sizeof(CField));
    r[0] = obj(st);
    return 1;
}

// The __call behind every ctype: constructs a cdata. Structs take an optional
// initializer table (or a cdata of the same type, copied); scalars a value.
NAT(natCdataNew) {
    if (!isKind(ARG(0), O_CT)) fail("attempt to call a non-ctype value");
    const CType *ct = asObj(ARG(0));
    Value init = ARG(1);
    Value v = newCdata(ct);
    CData *c = asObj(v);
    if (ct->ct == CT_STRUCT) {
        if (isNil(init)) { r[0] = v; return 1; }
        if (isKind(init, O_CD) && ((CData *)asObj(init))->ct == ct) {
            memcpy(c->data, ((CData *)asObj(init))->data, ct->size);
            r[0] = v;
            return 1;
        }
        Table *t = checkTab(init, "a struct constructor expects a table or cdata");
        for (uint32_t i = 0; i < t->cap; i++) {
            if (isNil(t->slots[i].key) || isNil(t->slots[i].val)) continue;
            if (!cdataSet(c, t->slots[i].key, t->slots[i].val)) fail("ffi: unknown struct field in constructor");
        }
        r[0] = v;
        return 1;
    }
    if (!isNil(init)) cdataInit(c, init);
    r[0] = v;
    return 1;
}

// ffi.sizeof(ctype or cdata): the byte size.
NAT(natFfiSizeof) {
    (void)n;
    Value v = ARG(0);
    if (isKind(v, O_CT)) { r[0] = num(((CType *)asObj(v))->size); return 1; }
    if (isKind(v, O_CD)) { r[0] = num(((CData *)asObj(v))->ct->size); return 1; }
    fail("ffi.sizeof expects a ctype or cdata");
    return 0;
}

NAT(natClock) { (void)a; (void)n; r[0] = num((double)clock() / CLOCKS_PER_SEC); return 1; }
NAT(natTime)  { (void)a; (void)n; r[0] = num((double)time(NULL)); return 1; }
NAT(natExit)  { (void)r; exit(n > 0 ? (int)checkNum(a[0], "os.exit expects a number") : 0); }
NAT(natRandom) {
    double x = (double)rand() / ((double)RAND_MAX + 1);
    if (n == 0) r[0] = num(x);
    else if (n == 1) r[0] = num(floor(x * checkNum(a[0], "math.random expects numbers")) + 1);
    else {
        double lo = checkNum(a[0], "math.random expects numbers"), hi = checkNum(a[1], "math.random expects numbers");
        r[0] = num(floor(lo + x * (hi - lo + 1)));
    }
    return 1;
}

// --- bit --------------------------------------------------------------------
// 32-bit bit operations with LuaJIT's bit library semantics. Doing these in C
// sidesteps double precision: a 64-bit logical shift of a negative number
// exceeds 2^53 and would lose bits if computed in Lua.

static uint32_t bitU32(Value v) { return (uint32_t)(int64_t)checkNum(v, "bit expects numbers"); }
static uint32_t bitShift(Value v) { return bitU32(v) & 31; }
static Value bitNum(uint32_t x) { return num((double)(int32_t)x); }

NAT(natBitBand) { uint32_t acc = 0xFFFFFFFFu; for (int i = 0; i < n; i++) acc &= bitU32(a[i]); r[0] = bitNum(acc); return 1; }
NAT(natBitBor)  { uint32_t acc = 0; for (int i = 0; i < n; i++) acc |= bitU32(a[i]); r[0] = bitNum(acc); return 1; }
NAT(natBitBxor) { uint32_t acc = 0; for (int i = 0; i < n; i++) acc ^= bitU32(a[i]); r[0] = bitNum(acc); return 1; }
NAT(natBitBnot) { r[0] = bitNum(~bitU32(ARG(0))); return 1; }
NAT(natBitLshift) { r[0] = bitNum(bitU32(ARG(0)) << bitShift(ARG(1))); return 1; }
NAT(natBitRshift) { r[0] = bitNum(bitU32(ARG(0)) >> bitShift(ARG(1))); return 1; }
NAT(natBitArshift) { r[0] = num((double)((int32_t)bitU32(ARG(0)) >> bitShift(ARG(1)))); return 1; }
NAT(natBitRol) {
    uint32_t x = bitU32(ARG(0)), s = bitShift(ARG(1));
    r[0] = bitNum(s ? (x << s) | (x >> (32 - s)) : x);
    return 1;
}
NAT(natBitRor) {
    uint32_t x = bitU32(ARG(0)), s = bitShift(ARG(1));
    r[0] = bitNum(s ? (x >> s) | (x << (32 - s)) : x);
    return 1;
}
NAT(natBitTobit) { r[0] = bitNum(bitU32(ARG(0))); return 1; }

#define MATH1(name, fn) NAT(name) { (void)n; r[0] = num(fn(checkNum(ARG(0), "number expected"))); return 1; }
MATH1(natFloor, floor)
MATH1(natCeil, ceil)
MATH1(natSqrt, sqrt)
MATH1(natSin, sin)
MATH1(natCos, cos)
MATH1(natTan, tan)
MATH1(natExp, exp)
MATH1(natLog, log)
MATH1(natAtan, atan)

static const struct { const char *lib, *name; NativeFn fn; } NATIVES[] = {
    { NULL, "type", natType },
    { NULL, "rawget", natRawget },
    { NULL, "rawset", natRawset },
    { NULL, "rawlen", natRawlen },
    { NULL, "rawequal", natRawequal },
    { NULL, "rawtostring", natTostring },
    { NULL, "tonumber", natTonumber },
    { NULL, "next", natNext },
    { NULL, "setmetatable", natSetmetatable },
    { NULL, "getmetatable", natGetmetatable },
    { NULL, "error", natError },
    { NULL, "pcall", natPcall },
    { NULL, "unpack", natUnpack },
    { "string", "sub", natSub },
    { "string", "byte", natByte },
    { "string", "char", natChar },
    { "math", "floor", natFloor },
    { "math", "ceil", natCeil },
    { "math", "sqrt", natSqrt },
    { "math", "sin", natSin },
    { "math", "cos", natCos },
    { "math", "tan", natTan },
    { "math", "exp", natExp },
    { "math", "log", natLog },
    { "math", "atan", natAtan },
    { "math", "random", natRandom },
    { "bit", "band", natBitBand },
    { "bit", "bor", natBitBor },
    { "bit", "bxor", natBitBxor },
    { "bit", "bnot", natBitBnot },
    { "bit", "lshift", natBitLshift },
    { "bit", "rshift", natBitRshift },
    { "bit", "arshift", natBitArshift },
    { "bit", "rol", natBitRol },
    { "bit", "ror", natBitRor },
    { "bit", "tobit", natBitTobit },
    { "os", "clock", natClock },
    { "os", "time", natTime },
    { "os", "exit", natExit },
    { NULL, "load", natLoad },
    { "ffi", "lib", natFfiLib },
    { "ffi", "type", natFfiType },
    { "ffi", "struct", natFfiStruct },
    { "ffi", "sizeof", natFfiSizeof },
    { "file", "open", natFopen },
    { "file", "close", natFclose },
    { "file", "read", natFread },
    { "file", "readline", natFreadline },
    { "file", "readall", natFreadall },
    { "file", "write", natFwrite },
    { "file", "seek", natFseek },
    { "file", "flush", natFflush },
};


// Builds the table of C primitives handed to the stdlib chunk. Nothing is
// installed into _G here; src/stdlib/init.lua decides what becomes public.
static Value openLibs(void) {
    files[0] = stdin; files[1] = stdout; files[2] = stderr;

    for (int i = 0; i < NMM; i++) mmName[i] = str(MM_NAMES[i]);
    mmName[NMM] = str("string");

    // Ctypes share a metatable whose only entry is the constructor __call.
    Table *cm = newTable();
    Native *new = alloc(sizeof(Native));
    new->kind = O_NAT;
    new->fn = natCdataNew;
    tabSet(cm, str("__call"), obj(new));
    ctypeMetaTab = obj(cm);
    ctInitBuiltins();

    Table *g = newTable();
    for (size_t i = 0; i < sizeof NATIVES / sizeof *NATIVES; i++) {
        Native *fn = alloc(sizeof(Native));
        fn->kind = O_NAT;
        fn->fn = NATIVES[i].fn;
        Table *dst = g;
        if (NATIVES[i].lib) {
            Value lib = tabGet(g, str(NATIVES[i].lib));
            if (!isKind(lib, O_TAB)) { lib = obj(newTable()); tabSet(g, str(NATIVES[i].lib), lib); }
            dst = asObj(lib);
        }
        tabSet(dst, str(NATIVES[i].name), obj(fn));
    }
    return obj(g);
}

// ---------------------------------------------------------------------- main

#include "stdlib.h"    // generated from src/stdlib/init.lua by `just build`
#include "compiler.h"  // generated from the src/compiler bundle by `just build`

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

// Loads an ljbc image — or source, compiled through the embedded compiler —
// and runs its chunk; returns how many values it returned.
static int runImage(const uint8_t *data, size_t size, Value *args, int nargs, Value *ret) {
    if (size < 4 || memcmp(data, "ljbc", 4)) {
        if (isNil(compilerFn)) fail("not an ljbc image");
        Value src = newStr((const char *)data, (uint32_t)size);
        Value cargs[2] = { src, str("=(command line)") }, out[2] = { NIL, NIL };
        call(compilerFn, cargs, 2, out, 2);
        if (!isKind(out[0], O_STR)) throwValue(isNil(out[1]) ? str("compilation failed") : out[1]);
        Str *bc = asObj(out[0]);
        data = (const uint8_t *)bc->data;
        size = bc->len;
    }
    Reader r = { data + 4, data + size };
    Closure *cl = alloc(sizeof(Closure));
    cl->kind = O_CLO;
    cl->proto = readProto(&r);
    cl->upvals = NULL;
    return run(cl, args, nargs, ret, 1);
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

    globals = obj(newTable());
    Value prims = openLibs();

    Value ret = NIL;
    compilerFn = NIL;
    runImage(STDLIB, sizeof STDLIB, &prims, 1, &ret);
    if (runImage(COMPILER, sizeof COMPILER, NULL, 0, &ret) > 0) compilerFn = ret;

    if (runImage(data, size, NULL, 0, &ret) > 0) {
        writeValue(stdout, ret);
        putchar('\n');
    }
    free(data);   // keeps the sanitizer build quiet; the arena stays by design
    return 0;
}
