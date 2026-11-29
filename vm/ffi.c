// lj — the foreign function interface; see vm/ffi.h.
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "ffi.h"
#include "lj.h"
#include "platform.h"
// The only platform branch: independent register files (SysV, AAPCS64, LP64D).
#if defined(_WIN32) || defined(__wasm__)
#define LJ_FFI_PORTABLE 0
#else
#define LJ_FFI_PORTABLE 1
#include <dlfcn.h>
#endif
#define NUMARG "ffi: a number argument expected"
#define FFI_UNSUPPORTED \
    "ffi: unsupported signature (max 6 integer + 8 float args, no varargs, no struct by value)"
#define I64_MIN_BITS 0x8000000000000000ULL
#define PTR_BYTES (sizeof(void *))
static const struct { const char *name; uint8_t ct; uint32_t size, align; } CT_DEFS[] = {
    { "f32", CT_F32, 4, 4 }, { "f64", CT_F64, 8, 8 },
    { "i8",  CT_I8,  1, 1 }, { "u8",  CT_U8,  1, 1 },
    { "i16", CT_I16, 2, 2 }, { "u16", CT_U16, 2, 2 },
    { "i32", CT_I32, 4, 4 }, { "u32", CT_U32, 4, 4 },
    { "i64", CT_I64, 8, 8 }, { "u64", CT_U64, 8, 8 },
    { "ptr", CT_PTR, sizeof(void *), sizeof(void *) }, { "void", CT_VOID, 0, 1 },
    { "str", CT_STR, sizeof(void *), sizeof(void *) }, { "bool", CT_BOOL, 1, 1 },
};
#define NCT ((int)(sizeof CT_DEFS / sizeof *CT_DEFS))
static CType ctBuiltins[NCT];
static bool ctInit;
Value ctypeMetaTab = NIL;
static Value ctRegistry = NIL;
// A Lua error raised inside a callback: caught before any foreign frame unwinds
// and rethrown by the enclosing ffiCall (both are rooted at init).
static Value cbError = NIL;
// Set when cbError is set: a traced CALLXS polls it (PLAN.md §FFI re-entrancy).
static uint8_t cbErrorFlag;
static Value cbToString = NIL;
static Value newCallback(const CType *fnct, Value luaFn);
void ctInitBuiltins(void) {
    if (ctInit) return;
    ctInit = true;
    for (int i = 0; i < NCT; i++) {
        ctBuiltins[i].gc.kind = O_CT;
        ctBuiltins[i].gc.flags = GCF_STATIC;
        ctBuiltins[i].ct = CT_DEFS[i].ct;
        ctBuiltins[i].size = CT_DEFS[i].size, ctBuiltins[i].align = CT_DEFS[i].align;
    }
}
int ctBuiltinCount(void) { return NCT; }
const CType *ctBuiltin(int i) { ctInitBuiltins(); return &ctBuiltins[i]; }
const char *ctBuiltinName(int i) { return CT_DEFS[i].name; }
const char *ctKindName(int ct) {
    for (int i = 0; i < NCT; i++)
        if (CT_DEFS[i].ct == ct) return CT_DEFS[i].name;
    if (ct == CT_STRUCT) return "struct";
    if (ct == CT_UNION) return "union";
    if (ct == CT_ARRAY) return "array";
    if (ct == CT_FN) return "function";
    if (ct == CT_VSTRUCT) return "vstruct";
    return "?";
}
const CType *ctypeOf(Value v) {
    if (isKind(v, O_CT)) return asObj(v);
    fail("ffi: a type must be a ctype (ffi.u64, ffi.ptr, ...)");
    return NULL;
}
static const CType *builtinCache[32];
static bool builtinCacheInit;
static const CType *builtinType(int ct) {
    if ((unsigned)ct >= sizeof builtinCache / sizeof builtinCache[0]) return NULL;
    if (!builtinCacheInit) {
        ctInitBuiltins();
        for (int i = 0; i < NCT; i++) builtinCache[ctBuiltins[i].ct] = &ctBuiltins[i];
        builtinCacheInit = true;
    }
    return builtinCache[ct];
}
static Table *registry(void) {
    if (isNil(ctRegistry)) {
        ctRegistry = obj(newTable());
        gcRoot(&ctRegistry);
    }
    return asObj(ctRegistry);
}
static bool sameFields(const CType *a, const CType *b) {
    if (a->nfields != b->nfields) return false;
    for (int i = 0; i < a->nfields; i++)
        if (a->fields[i].name != b->fields[i].name ||
            a->fields[i].offset != b->fields[i].offset ||
            a->fields[i].type != b->fields[i].type)
            return false;
    return true;
}
static bool sameType(const CType *a, const CType *b) {
    if (a == b) return true;
    if (a->ct != b->ct) return false;
    switch (a->ct) {
    case CT_PTR: case CT_ARRAY: return a->base == b->base && a->n == b->n;
    case CT_STRUCT:
    case CT_UNION: return a->size == b->size && a->align == b->align && sameFields(a, b);
    case CT_VSTRUCT: return a->size == b->size && sameFields(a, b);
    case CT_FN:
        if (a->nfields != b->nfields || !a->sig || !b->sig) return false;
        if (memcmp(a->sig, b->sig, (size_t)a->nfields + 1) != 0) return false;
        for (int i = 0; i < a->nfields; i++) {
            const CType *ta = a->fields ? a->fields[i].type : NULL;
            const CType *tb = b->fields ? b->fields[i].type : NULL;
            if (ta != tb) return false;
        }
        return true;
    default: return false;
    }
}
static const CType *intern(CType *cand) {
    Table *r = registry();
    for (uint32_t i = 0; i < r->asize; i++) {
        const CType *have = asObj(r->arr[i]);
        if (sameType(have, cand)) {
            // The candidate is GC-owned: clear the buffers the sweep frees.
            free(cand->fields);
            free(cand->sig);
            cand->fields = NULL;
            cand->sig = NULL;
            return have;
        }
    }
    tabSet(r, num((double)r->asize + 1), obj(cand));
    return cand;
}
static CType *newCType(int kind) {
    CType *t = gcAllocZeroed(sizeof(CType), O_CT);
    t->ct = (uint8_t)kind;
    return t;
}
static const CType *ctPtrTo(const CType *base) {
    CType *t = newCType(CT_PTR);
    t->base = base;
    t->size = t->align = (uint32_t)sizeof(void *);
    return intern(t);
}
static const CType *ctArrayOf(const CType *base, uint32_t n) {
    if (base->ct == CT_VOID || base->ct == CT_FN || base->ct == CT_STR)
        fail("ffi.array: an array element type must be a C object type");
    if (base->ct == CT_VSTRUCT) fail("ffi.array: a value struct has no C layout");
    if (base->size == 0) fail("ffi.array: an array element type must have a size");
    if (n > UINT32_MAX / base->size) fail("ffi.array: array is too large");
    CType *t = newCType(CT_ARRAY);
    t->base = base;
    t->n = n;
    t->size = n * base->size;
    t->align = base->align;
    return intern(t);
}
static const CType *ctAggregate(int kind, const CField *fields, int nfields) {
    if (nfields < 0 || nfields > FFI_MAX_FIELDS) fail("ffi: too many fields");
    uint32_t align = 1, size = 0;
    CField *copy = malloc((size_t)(nfields ? nfields : 1) * sizeof(CField));
    if (!copy) fail("out of memory");
    memcpy(copy, fields, (size_t)nfields * sizeof(CField));
    for (int i = 0; i < nfields; i++)
        if (copy[i].type->ct == CT_VSTRUCT)
            fail("ffi: a value struct has no C layout");
    for (int i = 0; i < nfields; i++) {
        uint32_t fieldAlign = copy[i].type->align;
        if (kind == CT_UNION) {
            copy[i].offset = 0;
            if (copy[i].type->size > size) size = copy[i].type->size;
        } else {
            size = (size + fieldAlign - 1) & ~(fieldAlign - 1);
            copy[i].offset = size;
            size += copy[i].type->size;
        }
        if (fieldAlign > align) align = fieldAlign;
    }
    size = (size + align - 1) & ~(align - 1);
    CType *t = newCType(kind);
    t->nfields = (uint16_t)nfields;
    t->size = size;
    t->align = align;
    t->fields = copy;
    return intern(t);
}
static const CType *ctFn(const uint8_t *sig, int nargs, const CType *const *argct) {
    CType *t = newCType(CT_FN);
    t->nfields = (uint16_t)nargs;
    t->size = t->align = (uint32_t)sizeof(void *);
    t->sig = malloc((size_t)nargs + 1);
    t->fields = malloc((size_t)(nargs ? nargs : 1) * sizeof(CField));
    if (!t->sig || !t->fields) fail("out of memory");
    memcpy(t->sig, sig, (size_t)nargs + 1);
    for (int i = 0; i < nargs; i++) {
        t->fields[i].name = NULL;
        t->fields[i].offset = 0;
        t->fields[i].type = argct ? argct[i] : NULL;
    }
    return intern(t);
}
static const uint8_t CT_SIZE[CT_VSTRUCT + 1] = {
    [CT_F32] = 4, [CT_F64] = 8, [CT_I8] = 1, [CT_U8] = 1,
    [CT_I16] = 2, [CT_U16] = 2, [CT_I32] = 4, [CT_U32] = 4,
    [CT_I64] = 8, [CT_U64] = 8, [CT_PTR] = sizeof(void *),
    [CT_FN] = sizeof(void *), [CT_BOOL] = 1,
};
static const bool CT_SIGNED[CT_VSTRUCT + 1] = {
    [CT_I8] = true, [CT_I16] = true, [CT_I32] = true, [CT_I64] = true,
};
// The value struct's private layout: declaration order, packed raw scalars, no
// padding, alignment 1.  It is deliberately not ctAggregate's C layout.
static const CType *ctValueStruct(const CField *fields, int nfields) {
    if (nfields < 0 || nfields > FFI_MAX_FIELDS) fail("ffi: too many fields");
    CField *copy = malloc((size_t)(nfields ? nfields : 1) * sizeof(CField));
    if (!copy) fail("out of memory");
    memcpy(copy, fields, (size_t)nfields * sizeof(CField));
    uint32_t size = 0;
    for (int i = 0; i < nfields; i++) {
        const CType *ft = copy[i].type;
        uint32_t fsz;
        switch (ft->ct) {
        case CT_VSTRUCT: fsz = ft->size; break;
        case CT_F32: case CT_F64: case CT_I8: case CT_U8:
        case CT_I16: case CT_U16: case CT_I32: case CT_U32:
        case CT_I64: case CT_U64: case CT_PTR: case CT_BOOL:
            fsz = CT_SIZE[ft->ct];
            break;
        default:
            fail("ffi.struct: a value struct field must be a numeric scalar, bool, a pointer or a value struct");
            return NULL;
        }
        if (size > UINT32_MAX - fsz) fail("ffi: value struct is too large");
        copy[i].offset = size;
        size += fsz;
    }
    CType *t = newCType(CT_VSTRUCT);
    t->nfields = (uint16_t)nfields;
    t->size = size;
    t->align = 1;
    t->fields = copy;
    return intern(t);
}
static uint64_t payloadBits(const uint8_t *p, int ct) {
    uint64_t u = 0;
    switch (CT_SIZE[ct]) {
    case 1: { uint8_t x; memcpy(&x, p, 1); u = x; break; }
    case 2: { uint16_t x; memcpy(&x, p, 2); u = x; break; }
    case 4: { uint32_t x; memcpy(&x, p, 4); u = x; break; }
    case 8: memcpy(&u, p, 8); break;
    default: break;
    }
    return u;
}
static int64_t signExtend(uint64_t u, int ct) {
    int bits = CT_SIZE[ct] * 8;
    return bits == 64 ? (int64_t)u : (int64_t)(u << (64 - bits)) >> (64 - bits);
}
double scalarLoad(const uint8_t *p, int ct) {
    if (ct == CT_F32) { float x; memcpy(&x, p, 4); return (double)x; }
    if (ct == CT_F64) { double x; memcpy(&x, p, 8); return x; }
    uint64_t u = payloadBits(p, ct);
    return CT_SIGNED[ct] ? (double)signExtend(u, ct) : (double)u;
}
int64_t scalarLoadI64(const uint8_t *p, int ct) {
    if (ct == CT_F32 || ct == CT_F64) return ffiNumToI64(scalarLoad(p, ct));
    uint64_t u = payloadBits(p, ct);
    return CT_SIGNED[ct] ? signExtend(u, ct) : (int64_t)u;
}
uint64_t scalarLoadU64(const uint8_t *p, int ct) {
    if (ct == CT_F32 || ct == CT_F64) return ffiNumToU64(scalarLoad(p, ct));
    uint64_t u = payloadBits(p, ct);
    return CT_SIGNED[ct] ? (uint64_t)signExtend(u, ct) : u;
}
void scalarStoreU64(uint8_t *p, int ct, uint64_t x) {
    if (ct == CT_F32 || ct == CT_F64 || !CT_SIZE[ct]) return;
    switch (CT_SIZE[ct]) {
    case 1: { uint8_t v = (uint8_t)x; memcpy(p, &v, 1); break; }
    case 2: { uint16_t v = (uint16_t)x; memcpy(p, &v, 2); break; }
    case 4: { uint32_t v = (uint32_t)x; memcpy(p, &v, 4); break; }
    case 8: memcpy(p, &x, 8); break;
    default: break;
    }
}

void scalarStore(uint8_t *p, int ct, double d) {
    if (ct == CT_F32) { float x = (float)d; memcpy(p, &x, 4); return; }
    if (ct == CT_F64) { memcpy(p, &d, 8); return; }
    bool unsignedClass = ct == CT_PTR || ct == CT_FN || ctIsUnsigned(ct);
    scalarStoreU64(p, ct, unsignedClass ? ffiNumToU64(d) : (uint64_t)ffiNumToI64(d));
}
int64_t ffiNumToI64(double d) {
    if (d >= -9223372036854775808.0 && d < 9223372036854775808.0)
        return (int64_t)d;
    return INT64_MIN;
}
uint64_t ffiNumToU64(double d) {
    if (d >= 0.0) {
        if (d < 9223372036854775808.0) return (uint64_t)d;
        if (d < 18446744073709551616.0)
            return (uint64_t)(d - 9223372036854775808.0) + I64_MIN_BITS;
        return (uint64_t)ffiNumToI64(d - 18446744073709551616.0);
    }
    return (uint64_t)ffiNumToI64(d);
}
int ffiTypeSpec(Value v) {
    if (isNil(v)) return F_VOID;
    if (!isKind(v, O_CT)) fail("ffi: a type must be a ctype (ffi.u64, ffi.ptr, ...)");
    const CType *t = asObj(v);
    switch (t->ct) {
    case CT_F32: return F_F32;
    case CT_F64: return F_DOUBLE;
    case CT_I64: return F_I64;
    case CT_U64: return F_U64;
    case CT_VOID: return F_VOID;
    case CT_STR: return F_STR;
    case CT_BOOL: return F_BOOL;
    case CT_PTR: case CT_FN: return F_PTR;
    case CT_STRUCT: case CT_UNION: case CT_ARRAY: fail(FFI_UNSUPPORTED); return 0;
    case CT_VSTRUCT:
        fail("ffi: a value struct is passed through ffi.ptr(VS), not by value");
        return 0;
    default: return F_INT;
    }
}
// sig[i] is the F_* kind and argct[i] the exact ctype of argument i (NULL when
// the caller had none): a ffi.ptr(value struct) parameter needs the pointee.
static int sigFromTable(Value retSpec, Table *argsT, uint8_t *sig, const CType *argct[256]) {
    int nargs = argsT ? (int)tabLen(argsT) : 0;
    if (nargs > 255) fail("ffi: too many arguments");
    sig[0] = (uint8_t)ffiTypeSpec(retSpec);
    for (int i = 0; i < nargs; i++) {
        Value av = tabGet(argsT, num(i + 1));
        sig[i + 1] = (uint8_t)ffiTypeSpec(av);
        argct[i] = isKind(av, O_CT) ? asObj(av) : NULL;
    }
    return nargs;
}
static void checkSig(const uint8_t *sig, int nargs) {
    int ni = 0, nf = 0;
    for (int i = 1; i <= nargs; i++) {
        if (sig[i] == F_F32 || sig[i] == F_DOUBLE) nf++;
        else ni++;
    }
    if (ni > 6 || nf > 8) fail(FFI_UNSUPPORTED);
}
static FFun *newFFun(void *fn, const CType *fnct) {
    checkSig(fnct->sig, fnct->nfields);
    FFun *f = gcAllocZeroed(sizeof(FFun) + (size_t)fnct->nfields, O_FFN);
    f->fn = fn;
    f->ret = fnct->sig[0];
    f->nargs = fnct->nfields;
    f->fnct = fnct;
    memcpy(f->args, fnct->sig + 1, (size_t)fnct->nfields);
    return f;
}
static Value boxPtr(void *p) { return p ? newPtrCdata(p) : NIL; }
static Value boxStr(const char *p) { return p ? newStr(p, (uint32_t)strlen(p)) : NIL; }
static void *openLib(const char *name) {
#if LJ_FFI_PORTABLE
    void *h = NULL;
    if (!name || !strcmp(name, "c")) h = dlopen(NULL, RTLD_LAZY | RTLD_GLOBAL);
    if (!h && name) h = dlopen(name, RTLD_LAZY | RTLD_GLOBAL);
    if (!h && name && !strchr(name, '/') && !strchr(name, '.')) {
        static const char *FORMS[] = { "lib%s.so", "lib%s.dylib", "%s.dll" };
        char buf[256];
        for (int i = 0; i < 3 && !h; i++)
            h = dlopen((snprintf(buf, sizeof buf, FORMS[i], name), buf), RTLD_LAZY | RTLD_GLOBAL);
    }
    if (!h) {
        char msg[300];
        snprintf(msg, sizeof msg, "ffi: cannot open library '%s'", name ? name : "c");
        fail(msg);
    }
    return h;
#else
    (void)name;
    fail("ffi: foreign calls unsupported on this ABI");
    return NULL;
#endif
}
static Value ffiBindSym(void *h, const char *name, const CType *fnct) {
#if LJ_FFI_PORTABLE
    void *sym = dlsym(h, name);
#else
    void *sym = NULL;
#endif
    if (!sym) {
        char msg[300];
        snprintf(msg, sizeof msg, "ffi: symbol '%s' not found", name);
        fail(msg);
    }
    return obj(newFFun(sym, fnct));
}
static Value ffiBind(void *h, const char *name, Table *argsT, Value retSpec) {
    uint8_t sig[256];
    const CType *argct[256];
    int nargs = sigFromTable(retSpec, argsT, sig, argct);
    return ffiBindSym(h, name, ctFn(sig, nargs, argct));
}
const CType *cdataType(Value v) {
    if (isKind(v, O_CD)) return ((CData *)asObj(v))->ct;
    if (isKind(v, O_CDV)) return ((CDataRef *)asObj(v))->ct;
    return NULL;
}
uint8_t *cdataPtr(Value v) {
    if (isKind(v, O_CD)) return ((CData *)asObj(v))->data;
    if (isKind(v, O_CDV)) return ((CDataRef *)asObj(v))->ptr;
    return NULL;
}
Value newCdata(const CType *ct) {
    size_t sz = ct->size < 8 ? 8 : ct->size;
    CData *c = gcAllocZeroed(sizeof(CData) + sz, O_CD);
    c->ct = ct;
    c->fin = NIL;
    return obj(c);
}
Value newPtrCdata(void *p) {
    return newPtrCdataOf(builtinType(CT_PTR), p);
}
Value newPtrCdataOf(const CType *ct, void *p) {
    Value v = newCdata(ct);
    memcpy(((CData *)asObj(v))->data, &p, PTR_BYTES);
    return v;
}
Value newScalarCdata(int ct, uint64_t bits) {
    const CType *t = builtinType(ct);
    if (!t) fail("ffi: no builtin type for this scalar");
    Value v = newCdata(t);
    scalarStoreU64(((CData *)asObj(v))->data, ct, bits);
    return v;
}
Value newCdataRef(const CType *ct, Value owner, uint8_t *ptr) {
    CDataRef *r = gcAllocZeroed(sizeof(CDataRef), O_CDV);
    r->ct = ct;
    r->owner = owner;
    r->ptr = ptr;
    return obj(r);
}
static inline bool cdataParts(Value v, const CType **tp, uint8_t **pp, Value *owner) {
    switch (kindOf(v)) {
    case O_CD: { CData *c = asObj(v); *tp = c->ct, *pp = c->data, *owner = v; return true; }
    case O_CDV: { CDataRef *r = asObj(v); *tp = r->ct, *pp = r->ptr, *owner = r->owner; return true; }
    default: return false;
    }
}
static void *cdataToAddress(Value v) {
    const CType *t = cdataType(v);
    uint8_t *p = cdataPtr(v);
    if (!t || !p) return NULL;
    if (t->ct == CT_PTR || t->ct == CT_FN) {
        void *x;
        memcpy(&x, p, PTR_BYTES);
        return x;
    }
    if (t->ct == CT_STRUCT || t->ct == CT_ARRAY || t->ct == CT_UNION) return p;
    return (void *)(uintptr_t)scalarLoadU64(p, t->ct);
}
void *valueToPtr(Value v) {
    if (isNil(v)) return NULL;
    if (isKind(v, O_STR)) return ((Str *)asObj(v))->data;
    if (isKind(v, O_FFN)) return ((FFun *)asObj(v))->fn;
    if (isKind(v, O_VSTRUCT)) fail("ffi: a value struct has no C layout");
    if (isCdata(v)) return cdataToAddress(v);
    return (void *)(uintptr_t)ffiNumToU64(toNum(
        v, "ffi: a pointer must be a string, cdata, number or nil"));
}
static inline Value elemLoad(Value owner, const CType *t, const uint8_t *p) {
    switch (t->ct) {
    case CT_STRUCT: case CT_UNION:
    case CT_ARRAY:
        return newCdataRef(t, owner, (uint8_t *)p);
    case CT_PTR: {
        void *ptr;
        memcpy(&ptr, p, PTR_BYTES);
        return newPtrCdataOf(t, ptr);
    }
    case CT_FN: {
        void *code;
        memcpy(&code, p, PTR_BYTES);
        if (!code) return NIL;
        if (!t->sig) fail("ffi: a function type has no signature");
        return obj(newFFun(code, t));
    }
    case CT_I64: case CT_U64: return newScalarCdata(t->ct, scalarLoadU64(p, t->ct));
    case CT_VOID: fail("ffi: cannot read a void field"); return NIL;
    case CT_STR: fail("ffi: a str field is not a C object type"); return NIL;
    case CT_BOOL: return boo(*(const uint8_t *)p != 0);
    default: return numCanonical(scalarLoad(p, t->ct));
    }
}
static double valueAsDouble(Value v) {
    if (isCdata(v)) {
        const CType *t = cdataType(v);
        if (t->ct == CT_STRUCT || t->ct == CT_UNION ||
            t->ct == CT_ARRAY || t->ct == CT_VOID)
            fail("ffi: a number expected for this field");
        return scalarLoad(cdataPtr(v), t->ct);
    }
    return toNum(v, "ffi: a number expected for this field");
}
static inline void elemStore(const CType *t, uint8_t *p, Value v) {
    switch (t->ct) {
    case CT_STRUCT: case CT_UNION: case CT_ARRAY: {
        const uint8_t *src = cdataType(v) == t ? cdataPtr(v) : NULL;
        if (!src) fail(t->ct == CT_STRUCT ? "ffi: incompatible struct field assignment"
                         : t->ct == CT_UNION ? "ffi: incompatible union field assignment"
                         : "ffi: incompatible array field assignment");
        memcpy(p, src, t->size);
        return;
    }
    case CT_PTR: {
        void *ptr = valueToPtr(v);
        memcpy(p, &ptr, PTR_BYTES);
        return;
    }
    case CT_FN: {
        if (isKind(v, O_FFN)) {
            void *code = ((FFun *)asObj(v))->fn;
            memcpy(p, &code, PTR_BYTES);
            return;
        }
        if (isKind(v, O_CLO) || isKind(v, O_NAT))
            fail("ffi: callbacks are not implemented (cannot store a Lua function in a function-pointer field)");
        if (isCdata(v)) {
            void *code = (void *)(uintptr_t)cdataToU64(v, "ffi: a number expected for this field");
            memcpy(p, &code, PTR_BYTES);
            return;
        }
        fail("ffi: a function-pointer cdata expected for this field");
        return;
    }
    case CT_VOID: fail("ffi: cannot write a void field"); return;
    case CT_BOOL: {
        uint8_t b;
        if (isCdata(v)) b = scalarLoadU64(cdataPtr(v), cdataType(v)->ct) != 0;
        else if (isNum(v)) b = asNum(v) != 0;
        else b = !isFalsy(v);
        p[0] = b;
        return;
    }
    case CT_STR: fail("ffi: a str field is not a C object type"); return;
    default:
        if (isCdata(v) && ctIsInt(cdataType(v)->ct))
            scalarStoreU64(p, t->ct, (uint64_t)scalarLoadI64(cdataPtr(v), cdataType(v)->ct));
        else
            scalarStore(p, t->ct, valueAsDouble(v));
        return;
    }
}
static inline const CType *structField(const CType *st, Value k, uint8_t *base, uint8_t **out) {
    if (!isKind(k, O_STR)) return NULL;
    Str *name = asObj(k);
    for (int i = 0; i < st->nfields; i++) {
        CField *f = &st->fields[i];
        if (f->name != name) continue;
        *out = base + f->offset;
        return f->type;
    }
    return NULL;
}
static inline bool indexValue(Value k, int64_t *out) {
    if (isNum(k)) {
        double d = asNum(k);
        if (!(d >= -9223372036854775808.0 && d < 9223372036854775808.0)) return false;
        *out = (int64_t)d;
        return true;
    }
    if (isCdata(k)) {
        const CType *t = cdataType(k);
        if (t && ctIsInt(t->ct)) { *out = scalarLoadI64(cdataPtr(k), t->ct); return true; }
    }
    return false;
}
static int64_t arrayIndex(Value k) {
    if (isNum(k)) {
        double d = asNum(k);
        int64_t i = ffiNumToI64(d);
        if ((double)i != d) fail("ffi: an array index must be an integer");
        return i;
    }
    int64_t i;
    if (indexValue(k, &i)) return i;
    fail("ffi: an array index must be a number");
    return 0;
}
static inline const CType *arrayElement(const CType *at, const uint8_t *data,
                                 int64_t index, uint8_t **out) {
    const CType *base = at->base;
    if (!base) fail("ffi: malformed array type");
    *out = (uint8_t *)data + index * (int64_t)base->size;
    return base;
}
static inline const CType *pointerElement(const CType *pt, const uint8_t *payload,
                                   int64_t index, uint8_t **out) {
    const CType *base = pt->base;
    if (!base) return NULL;
    if (base->size == 0) fail("ffi: pointer arithmetic on a type with no size");
    void *ptr;
    memcpy(&ptr, payload, PTR_BYTES);
    *out = (uint8_t *)ptr + index * (int64_t)base->size;
    return base;
}
static inline const CType *cdataTarget(const CType *ct, uint8_t *data, Value k, uint8_t **out) {
    if (ct->ct == CT_ARRAY) return arrayElement(ct, data, arrayIndex(k), out);
    if (ct->ct == CT_PTR) {
        int64_t index;
        if (indexValue(k, &index)) return pointerElement(ct, data, index, out);
        const CType *base = ct->base;
        if (base && (base->ct == CT_STRUCT || base->ct == CT_UNION) && isKind(k, O_STR)) {
            void *ptr;
            memcpy(&ptr, data, PTR_BYTES);
            return structField(base, k, (uint8_t *)ptr, out);
        }
        return NULL;
    }
    if (ct->ct == CT_STRUCT || ct->ct == CT_UNION) return structField(ct, k, data, out);
    return NULL;
}
// Resolve one cdata/cdata-ref field or element access: the element type, its
// address, and the owner that keeps a reference alive.  NULL means no such key.
static const CType *cdataLocate(CData *c, Value k, uint8_t **p, Value *owner) {
    if (c->gc.kind == O_CD && (c->ct->ct == CT_STRUCT || c->ct->ct == CT_UNION) &&
        isKind(k, O_STR)) {
        *owner = obj(c);
        return structField(c->ct, k, c->data, p);
    }
    const CType *ct;
    if (!cdataParts(obj(c), &ct, p, owner)) return NULL;
    return cdataTarget(ct, *p, k, p);
}
bool cdataGet(CData *c, Value k, Value *out) {
    uint8_t *p;
    Value owner;
    const CType *t = cdataLocate(c, k, &p, &owner);
    if (!t) return false;
    *out = elemLoad(owner, t, p);
    return true;
}
bool cdataSet(CData *c, Value k, Value v) {
    uint8_t *p;
    Value owner;
    const CType *t = cdataLocate(c, k, &p, &owner);
    if (!t) return false;
    elemStore(t, p, v);
    return true;
}
void cdataInit(CData *c, Value v) {
    const CType *t = c->ct;
    if (t->ct == CT_STRUCT) fail("ffi: cannot convert this cdata to a struct");
    if (ctIsInt(t->ct) && isKind(v, O_STR)) {
        Str *s = asObj(v);
        char *end;
        if (ctIsUnsigned(t->ct)) {
            uint64_t u = strtoull(s->data, &end, 0);
            if (end == s->data || *end != 0) fail("ffi: a number expected");
            scalarStoreU64(c->data, t->ct, u);
        } else {
            int64_t i = strtoll(s->data, &end, 0);
            if (end == s->data || *end != 0) fail("ffi: a number expected");
            scalarStoreU64(c->data, t->ct, (uint64_t)i);
        }
        return;
    }
    elemStore(t, c->data, v);
}

// --- value structs ---------------------------------------------------------
// Fields live in packed declaration order with no padding; a nested value
// struct is stored inline.  Reading one returns a view into the root owner, so
// p.inner.x = 3 writes the parent in place; assigning one copies its contents.

static Value newVStructOwned(const CType *ct) {
    VStruct *v = gcAllocZeroed(sizeof(VStruct) + ct->size, O_VSTRUCT);
    v->ct = ct;
    v->owner = NIL;
    v->data = (uint8_t *)(v + 1);
    return obj(v);
}
static Value newVStructView(Value owner, const CType *ct, uint8_t *data) {
    VStruct *v = gcAllocZeroed(sizeof(VStruct), O_VSTRUCT);
    v->ct = ct;
    v->owner = owner;
    v->data = data;
    return obj(v);
}
static CField *vstructField(const CType *ct, Value k) {
    if (!isKind(k, O_STR)) return NULL;
    Str *name = asObj(k);
    for (int i = 0; i < ct->nfields; i++)
        if (ct->fields[i].name == name) return &ct->fields[i];
    return NULL;
}
static Value vstructConstruct(const CType *ct, Value *args, int n);
static Value vstructLoad(Value self, const CType *t, uint8_t *p) {
    switch (t->ct) {
    case CT_VSTRUCT: return newVStructView(self, t, p);
    case CT_PTR: {
        void *ptr;
        memcpy(&ptr, p, PTR_BYTES);
        return newPtrCdataOf(t, ptr);
    }
    case CT_BOOL: return boo(*p != 0);
    case CT_I64: case CT_U64: return newScalarCdata(t->ct, scalarLoadU64(p, t->ct));
    default: return numCanonical(scalarLoad(p, t->ct));
    }
}
static void vstructStore(const CType *t, uint8_t *p, Value v) {
    switch (t->ct) {
    case CT_VSTRUCT: {
        if (isKind(v, O_TAB)) {
            Value one = v;
            Value tmp = vstructConstruct(t, &one, 1);
            memcpy(p, ((VStruct *)asObj(tmp))->data, t->size);
            return;
        }
        if (!isKind(v, O_VSTRUCT) || !sameType(t, ((VStruct *)asObj(v))->ct))
            fail("ffi: incompatible value struct field assignment");
        VStruct *src = asObj(v);
        memcpy(p, src->data, t->size);
        return;
    }
    case CT_PTR: {
        void *ptr = valueToPtr(v);
        memcpy(p, &ptr, PTR_BYTES);
        return;
    }
    case CT_BOOL: {
        uint8_t b;
        if (isKind(v, O_CD) && ctIsInt(((CData *)asObj(v))->ct->ct))
            b = scalarLoadU64(cdataPtr(v), cdataType(v)->ct) != 0;
        else if (isNum(v)) b = asNum(v) != 0;
        else b = !isFalsy(v);
        p[0] = b;
        return;
    }
    default:
        if (isKind(v, O_VSTRUCT)) fail("ffi: a number expected for this field");
        if (isKind(v, O_CD) && ctIsInt(cdataType(v)->ct))
            scalarStoreU64(p, t->ct, (uint64_t)scalarLoadI64(cdataPtr(v), cdataType(v)->ct));
        else
            scalarStore(p, t->ct, valueAsDouble(v));
        return;
    }
}
bool vstructGet(VStruct *v, Value k, Value *out) {
    CField *f = vstructField(v->ct, k);
    if (!f) return false;
    Value self = isNil(v->owner) ? obj(v) : v->owner;
    *out = vstructLoad(self, f->type, v->data + f->offset);
    return true;
}
bool vstructSet(VStruct *v, Value k, Value v2) {
    CField *f = vstructField(v->ct, k);
    if (!f) return false;
    vstructStore(f->type, v->data + f->offset, v2);
    return true;
}
static void vstructInitNamed(VStruct *v, Table *t) {
    for (uint32_t i = 0; i < t->asize; i++)
        if (!isNil(t->arr[i])) fail("ffi: a value struct initializer must name its fields");
    for (uint32_t i = 0; t->node && i <= t->hmask; i++) {
        Value k = t->node[i].key, val = t->node[i].val;
        if (isNil(k) || isNil(val) || shadowedHashKey(t, k)) continue;
        if (!vstructSet(v, k, val)) fail("ffi: unknown value struct field in constructor");
    }
}
static Value vstructConstruct(const CType *ct, Value *args, int n) {
    if (n == 1 && isKind(args[0], O_VSTRUCT)) {
        VStruct *src = asObj(args[0]);
        if (!sameType(ct, src->ct)) fail("ffi: incompatible value struct initializer");
        Value dst = newVStructOwned(ct);
        memcpy(((VStruct *)asObj(dst))->data, src->data, ct->size);
        return dst;
    }
    if (n == 1 && isKind(args[0], O_TAB)) {
        Value dst = newVStructOwned(ct);
        vstructInitNamed(asObj(dst), asObj(args[0]));
        return dst;
    }
    if (n > ct->nfields) fail("ffi: too many value struct initializers");
    Value dst = newVStructOwned(ct);
    VStruct *v = asObj(dst);
    for (int i = 0; i < n; i++)
        vstructStore(ct->fields[i].type, v->data + ct->fields[i].offset, args[i]);
    return dst;
}
static const uint8_t *scalarPayload(Value v, const CType **tp, const char *what) {
    const CType *t = cdataType(v);
    if (!t) return NULL;
    if (t->ct == CT_STRUCT || t->ct == CT_UNION ||
        t->ct == CT_ARRAY || t->ct == CT_VOID) fail(what);
    *tp = t;
    return cdataPtr(v);
}
static uint64_t cdataToBits(Value v, const char *what, bool isSigned) {
    const CType *t;
    const uint8_t *p = scalarPayload(v, &t, what);
    if (p) return isSigned ? (uint64_t)scalarLoadI64(p, t->ct) : scalarLoadU64(p, t->ct);
    if (isNum(v)) return isSigned ? (uint64_t)ffiNumToI64(asNum(v)) : ffiNumToU64(asNum(v));
    double d;
    if (!coerce(v, &d)) fail(what);
    return isSigned ? (uint64_t)ffiNumToI64(d) : ffiNumToU64(d);
}
int64_t cdataToI64(Value v, const char *what) { return (int64_t)cdataToBits(v, what, true); }
uint64_t cdataToU64(Value v, const char *what) { return cdataToBits(v, what, false); }
static bool cdataIsInt(Value v) {
    const CType *t = cdataType(v);
    return t && ctIsInt(t->ct);
}
static bool cdataIsUnsigned(Value v) {
    const CType *t = cdataType(v);
    return t && t->ct == CT_U64;
}
static bool cdataIsPtr(Value v) {
    const CType *t = cdataType(v);
    return t && t->ct == CT_PTR;
}
static uintptr_t pointerAddress(Value v) {
    const CType *t = cdataType(v);
    uint8_t *p = cdataPtr(v);
    if (t && t->ct == CT_PTR) {
        void *x;
        memcpy(&x, p, PTR_BYTES);
        return (uintptr_t)x;
    }
    return (uintptr_t)cdataToAddress(v);
}
int cdataCompare(Value x, Value y, int mode) {
    bool xc = isCdata(x), yc = isCdata(y), xp = xc && cdataIsPtr(x), yp = yc && cdataIsPtr(y);
    if (!xc && !yc) return -1;
    if (xp || yp) {
        if (mode != CDATA_CMP_EQ) {
            if (!xp || !yp) return -1;
            uintptr_t a = pointerAddress(x), b = pointerAddress(y);
            return mode == CDATA_CMP_LT ? a < b : a <= b;
        }
        if (isNil(x) || isNil(y)) {
            Value p = isNil(x) ? y : x;
            return cdataIsPtr(p) && pointerAddress(p) == 0;
        }
        if (xp && yp) return pointerAddress(x) == pointerAddress(y);
        return 0;
    }
    if (mode == CDATA_CMP_EQ && isKind(x, O_CDV) && isKind(y, O_CDV)) {
        CDataRef *rx = asObj(x), *ry = asObj(y);
        return rx->ct == ry->ct && rx->ptr == ry->ptr;
    }
    bool xi = xc && cdataIsInt(x), yi = yc && cdataIsInt(y);
    if (!xi && !yi) return -1;
    bool xnum = xc ? xi : isNum(x), ynum = yc ? yi : isNum(y);
    if (!xnum || !ynum) return mode == CDATA_CMP_EQ ? 0 : -1;
    bool uns = cdataIsUnsigned(x) || cdataIsUnsigned(y);
    uint64_t ux = xc ? scalarLoadU64(cdataPtr(x), cdataType(x)->ct)
                     : uns ? ffiNumToU64(asNum(x)) : (uint64_t)ffiNumToI64(asNum(x));
    uint64_t uy = yc ? scalarLoadU64(cdataPtr(y), cdataType(y)->ct)
                     : uns ? ffiNumToU64(asNum(y)) : (uint64_t)ffiNumToI64(asNum(y));
    if (mode == CDATA_CMP_EQ) return ux == uy;
    if (uns) return mode == CDATA_CMP_LT ? ux < uy : ux <= uy;
    return mode == CDATA_CMP_LT ? (int64_t)ux < (int64_t)uy : (int64_t)ux <= (int64_t)uy;
}
static uint64_t upow(uint64_t base, uint64_t exp) {
    uint64_t r = 1;
    while (exp) {
        if (exp & 1) r *= base;
        base *= base;
        exp >>= 1;
    }
    return r;
}
static Value intArith(Value x, Value y, int op) {
    bool uns = cdataIsUnsigned(x) || cdataIsUnsigned(y);
    uint64_t a = cdataToU64(x, "attempt to perform arithmetic on a non-number");
    uint64_t b = cdataToU64(y, "attempt to perform arithmetic on a non-number");
    uint64_t r;
    int64_t sa = (int64_t)a, sb = (int64_t)b;
    switch (op) {
    case ARITH_ADD: r = a + b; break;
    case ARITH_SUB: r = a - b; break;
    case ARITH_ADD + 2: r = a * b; break;
    case ARITH_ADD + 3:
        if (uns) r = b ? a / b : I64_MIN_BITS;
        else r = (b && !(sa == INT64_MIN && sb == -1)) ? (uint64_t)(sa / sb)
                                                       : I64_MIN_BITS;
        break;
    case ARITH_ADD + 4: {
        if (!b) { r = I64_MIN_BITS; break; }
        if (uns) r = a / b;
        else if (sa == INT64_MIN && sb == -1) r = I64_MIN_BITS;
        else {
            int64_t q = sa / sb;
            if ((sa % sb) != 0 && ((sa < 0) != (sb < 0))) q--;
            r = (uint64_t)q;
        }
        break;
    }
    case ARITH_ADD + 5:
        if (!b) r = I64_MIN_BITS;
        else if (uns) r = a % b;
        else if (sa == INT64_MIN && sb == -1) r = 0;
        else r = (uint64_t)(sa % sb);
        break;
    case ARITH_ADD + 6:
        if (!uns && sb < 0) {
            if (sa == 1) r = 1;
            else if (sa == -1) r = (sb & 1) ? (uint64_t)-1 : 1;
            else if (sa == 0) r = (uint64_t)INT64_MAX;
            else r = 0;
        } else {
            r = upow(a, b);
        }
        break;
    case ARITH_UNM: r = 0 - a; break;
    default: fail("ffi: unsupported integer arithmetic operation"); return NIL;
    }
    return newScalarCdata(uns ? CT_U64 : CT_I64, r);
}
static bool pointerInfo(Value v, const CType **ct, uintptr_t *addr) {
    const CType *t = cdataType(v);
    if (!t || t->ct != CT_PTR) return false;
    *ct = t;
    *addr = pointerAddress(v);
    return true;
}
static int64_t pointerScale(const CType *ct) {
    const CType *base = ct->base;
    if (!base) return 1;
    if (base->ct == CT_VOID || base->ct == CT_FN || base->size == 0)
        fail("ffi: pointer arithmetic on a type with no size");
    return (int64_t)base->size;
}
static const CType *cdataResultType(Value x, Value y);
static bool integerOffset(Value v, int64_t *out) {
    if (isNum(v)) { *out = ffiNumToI64(asNum(v)); return true; }
    if (cdataIsInt(v)) {
        *out = scalarLoadI64(cdataPtr(v), cdataType(v)->ct);
        return true;
    }
    return false;
}
Value arithResult(Value xv, Value yv, int op, double res) {
    const CType *pxct, *pyct;
    uintptr_t px, py;
    bool xp = pointerInfo(xv, &pxct, &px);
    bool yp = pointerInfo(yv, &pyct, &py);
    if (op == ARITH_SUB && xp && yp) {
        int64_t scale = pointerScale(pxct);
        int64_t diff = (int64_t)(px - py);
        return num((double)(diff / scale));
    }
    if (op == ARITH_ADD || op == ARITH_SUB) {
        Value offv = xp ? yv : xv;
        const CType *pct = xp ? pxct : pyct;
        int64_t off;
        if ((xp || yp) && !(xp && yp)) {
            if (!integerOffset(offv, &off))
                fail("ffi: a pointer offset must be an integer");
            uintptr_t raw = xp ? px : py;
            int64_t delta = off * pointerScale(pct);
            if (op == ARITH_SUB) delta = -delta;
            raw += (uintptr_t)delta;
            return newPtrCdataOf(pct, (void *)raw);
        }
        if (xp && yp) fail("ffi: cannot add two pointers");
    }
    if (xp || yp) fail("ffi: invalid arithmetic on a pointer");
    bool xi = cdataIsInt(xv), yi = cdataIsInt(yv);
    if (xi || yi) return intArith(xv, yv, op);
    if (!isCdata(xv) && !isCdata(yv)) return num(res);
    const CType *ctx = cdataType(xv), *cty = cdataType(yv);
    if ((ctx && (ctx->ct == CT_STRUCT || ctx->ct == CT_UNION ||
                 ctx->ct == CT_ARRAY || ctx->ct == CT_FN || ctx->ct == CT_VOID)) ||
        (cty && (cty->ct == CT_STRUCT || cty->ct == CT_UNION ||
                 cty->ct == CT_ARRAY || cty->ct == CT_FN || cty->ct == CT_VOID)))
        fail("ffi: invalid arithmetic on a non-numeric cdata");
    const CType *ct = cdataResultType(xv, yv);
    Value v = newCdata(ct);
    scalarStore(((CData *)asObj(v))->data, ct->ct, res);
    return v;
}
Value bitResult(Value xv, Value yv, int64_t res) {
    if (!isCdata(xv) && !isCdata(yv)) return num((double)res);
    if (cdataType(xv) && (cdataType(xv)->ct == CT_F32 || cdataType(xv)->ct == CT_F64))
        fail("attempt to perform bitwise op on a float cdata");
    if (cdataType(yv) && (cdataType(yv)->ct == CT_F32 || cdataType(yv)->ct == CT_F64))
        fail("attempt to perform bitwise op on a float cdata");
    bool uns = (cdataType(xv) && cdataType(xv)->ct == CT_U64) ||
               (cdataType(yv) && cdataType(yv)->ct == CT_U64);
    const CType *xt = cdataType(xv), *yt = cdataType(yv);
    if ((xt && !ctIsInt(xt->ct) && xt->ct != CT_PTR) ||
        (yt && !ctIsInt(yt->ct) && yt->ct != CT_PTR))
        fail("ffi: invalid bitwise op on a non-numeric cdata");
    return newScalarCdata(uns ? CT_U64 : CT_I64, (uint64_t)res);
}
static const CType *cdataResultType(Value x, Value y) {
    const CType *tx = cdataType(x), *ty = cdataType(y);
    if (!tx) return ty;
    if (!ty) return tx;
    int rx = (tx->ct <= CT_F64 ? 100 : 0) + (int)tx->size;
    int ry = (ty->ct <= CT_F64 ? 100 : 0) + (int)ty->size;
    return rx >= ry ? tx : ty;
}
static Value constructCdata(const CType *ctype, Value init, int nargs);
static int nativeFfiBind(Value *args, int nargs, Value *ret);
static Value aggregateFromSpec(Value specValue, int kind) {
    const char *fn = kind == CT_UNION ? "ffi.union"
                   : kind == CT_VSTRUCT ? "ffi.struct" : "ffi.cstruct";
    char msg[128];
    snprintf(msg, sizeof msg, "%s expects a list of {name, type} tables", fn);
    Table *spec = checkTab(specValue, msg);
    int len = (int)tabLen(spec);
    if (len > FFI_MAX_FIELDS) fail("ffi: too many fields");
    CField fields[FFI_MAX_FIELDS];
    for (int i = 1; i <= len; i++) {
        snprintf(msg, sizeof msg, "%s: entries must be {name, type} tables", fn);
        Table *entry = checkTab(tabGet(spec, num(i)), msg);
        snprintf(msg, sizeof msg, "%s: a field name must be a string", fn);
        Str *name = checkStr(tabGet(entry, num(1)), msg);
        fields[i - 1].name = name;
        fields[i - 1].type = ctypeOf(tabGet(entry, num(2)));
    }
    if (kind == CT_VSTRUCT) return obj((void *)ctValueStruct(fields, len));
    return obj((void *)ctAggregate(kind, fields, len));
}
NAT_PUB(nativeFfiCStruct) {
    RET(0, aggregateFromSpec(ARG(0), CT_STRUCT));
    return 1;
}
NAT_PUB(nativeFfiVStruct) {
    RET(0, aggregateFromSpec(ARG(0), CT_VSTRUCT));
    return 1;
}
NAT_PUB(nativeFfiUnion) {
    RET(0, aggregateFromSpec(ARG(0), CT_UNION));
    return 1;
}
NAT_PUB(nativeFfiFn) {
    Table *argTypes = isNil(ARG(0)) ? NULL : checkTab(ARG(0), "ffi.fn args must be a table");
    int nparams = argTypes ? (int)tabLen(argTypes) : 0;
    if (nparams > 255) fail("ffi.fn: too many arguments");
    uint8_t sig[256];
    const CType *argct[256];
    sigFromTable(ARG(1), argTypes, sig, argct);
    RET(0, obj((void *)ctFn(sig, nparams, argct)));
    return 1;
}
static uint32_t arrayCount(Value count) {
    uint64_t n;
    if (isNum(count)) {
        double d = asNum(count);
        if (!(d >= 0 && d <= 4294967295.0) || (double)(uint32_t)d != d) {
            if (d < 0) fail("ffi.array: a negative element count");
            if (d > 4294967295.0) fail("ffi.array: array is too large");
            fail("ffi.array expects an integer element count");
        }
        return (uint32_t)d;
    }
    if (!isCdata(count) || !ctIsInt(cdataType(count)->ct))
        fail("ffi.array expects an element count");
    const CType *t = cdataType(count);
    if (ctIsUnsigned(t->ct)) n = scalarLoadU64(cdataPtr(count), t->ct);
    else {
        int64_t i = scalarLoadI64(cdataPtr(count), t->ct);
        if (i < 0) fail("ffi.array: a negative element count");
        n = (uint64_t)i;
    }
    if (n > UINT32_MAX) fail("ffi.array: array is too large");
    return (uint32_t)n;
}
NAT_PUB(nativeFfiArray) {
    RET(0, obj((void *)ctArrayOf(ctypeOf(ARG(0)), arrayCount(ARG(1)))));
    return 1;
}
static void initArrayEntry(CData *c, Value k, Value v) {
    if (!isNum(k)) return;
    double d = asNum(k);
    if (d != d || d < 1 || d > 4294967295.0 || (double)(uint32_t)d != d)
        fail("ffi: an array initializer index must be a positive integer");
    if (d > (double)c->ct->n) fail("ffi: too many array initializers");
    if (!cdataSet(c, num(d - 1), v)) fail("ffi: incompatible array element initializer");
}
static void initArrayFromTable(CData *c, Table *t) {
    for (uint32_t i = 0; i < t->asize; i++)
        if (!isNil(t->arr[i])) initArrayEntry(c, num((double)i + 1), t->arr[i]);
    for (uint32_t i = 0; t->node && i <= t->hmask; i++) {
        Value k = t->node[i].key, v = t->node[i].val;
        if (!isNil(k) && !isNil(v) && !shadowedHashKey(t, k)) initArrayEntry(c, k, v);
    }
}
static Value constructCdata(const CType *ctype, Value init, int hasInit) {
    if (ctype->ct == CT_VSTRUCT) fail("value struct has no C layout");
    if (ctype->ct == CT_FN) {
        if (hasInit && (isKind(init, O_CLO) || isKind(init, O_NAT)))
            return newCallback(ctype, init);
        void *code = valueToPtr(init);
        if (!code) fail("ffi: a function type expects a code pointer");
        return obj(newFFun(code, ctype));
    }
    Value cdataValue = newCdata(ctype);
    CData *cdata = asObj(cdataValue);
    if (ctype->ct == CT_STRUCT || ctype->ct == CT_ARRAY || ctype->ct == CT_UNION) {
        if (!hasInit) return cdataValue;
        const uint8_t *src = cdataType(init) == ctype ? cdataPtr(init) : NULL;
        if (src) {
            memcpy(cdata->data, src, ctype->size);
            return cdataValue;
        }
        if (ctype->ct == CT_ARRAY && isKind(init, O_STR)) {
            const CType *base = ctype->base;
            if (base->ct != CT_I8 && base->ct != CT_U8)
                fail("ffi: only a byte array can be initialized from a string");
            Str *s = asObj(init);
            uint32_t n = s->len < ctype->n ? s->len : ctype->n;
            if (n) memcpy(cdata->data, s->data, n);
            return cdataValue;
        }
        if (isKind(init, O_TAB)) {
            Table *t = asObj(init);
            if (ctype->ct == CT_ARRAY) initArrayFromTable(cdata, t);
            else {
                const char *unknown = ctype->ct == CT_UNION
                    ? "ffi: unknown union field in constructor"
                    : "ffi: unknown struct field in constructor";
                for (uint32_t i = 0; i < t->asize; i++) {
                    if (isNil(t->arr[i])) continue;
                    if (!cdataSet(cdata, num((double)i + 1), t->arr[i])) fail(unknown);
                }
                for (uint32_t i = 0; t->node && i <= t->hmask; i++) {
                    Value k = t->node[i].key, v = t->node[i].val;
                    if (isNil(k) || isNil(v) || shadowedHashKey(t, k)) continue;
                    if (!cdataSet(cdata, k, v)) fail(unknown);
                }
            }
            return cdataValue;
        }
        fail(ctype->ct == CT_ARRAY ? "ffi: an array constructor expects a table, string or cdata"
             : ctype->ct == CT_UNION ? "ffi: a union constructor expects a table or cdata"
             : "a struct constructor expects a table or cdata");
    }
    if (hasInit) cdataInit(cdata, init);
    return cdataValue;
}
// Construction and ffi.cast share one entry; only a cast refuses a value
// struct (T(...) builds one, ffi.cast(VS, ...) has no C layout to produce).
static Value ctypeConstruct(const CType *ctype, Value *init, int n, bool isCast) {
    Value first = n > 0 ? init[0] : NIL;
    if (ctype->ct == CT_VSTRUCT) {
        if (isCast) fail("value struct has no C layout");
        return vstructConstruct(ctype, init, n);
    }
    // A Lua function cast to a function or function-pointer type is a callback
    // (LuaJIT's implicit callback from ffi.cast/fi.new).
    if (n == 1 && (isKind(first, O_CLO) || isKind(first, O_NAT))) {
        const CType *fnct = ctype->ct == CT_FN ? ctype
            : (ctype->ct == CT_PTR && ctype->base && ctype->base->ct == CT_FN)
              ? ctype->base : NULL;
        if (fnct) return newCallback(fnct, first);
    }
    if (ctype->ct == CT_VOID || ctype->ct == CT_STR || ctype->ct == CT_BOOL)
        fail("ffi: this type is only valid in function signatures");
    if (ctype->ct == CT_PTR && !ctype->base) {
        if (n == 0) return obj((void *)ctype);
        if (isKind(first, O_CT)) return obj((void *)ctPtrTo(ctypeOf(first)));
    }
    return constructCdata(ctype, first, n > 0);
}
NAT_PUB(nativeNewCdata) {
    if (!isKind(ARG(0), O_CT)) fail("attempt to call a non-ctype value");
    const CType *ctype = asObj(ARG(0));
    int n = nargs > 0 ? nargs - 1 : 0;
    RET(0, ctypeConstruct(ctype, n ? args + 1 : NULL, n, false));
    return 1;
}
NAT_PUB(nativeFfiCast) {
    const CType *ctype = ctypeOf(ARG(0));
    if (isKind(ARG(1), O_VSTRUCT)) fail("value struct has no C layout");
    int n = nargs > 0 ? nargs - 1 : 0;
    RET(0, ctypeConstruct(ctype, n ? args + 1 : NULL, n, true));
    return 1;
}
NAT_PUB(nativeFfiTypeof) {
    Value v = ARG(0);
    if (isKind(v, O_CT)) { RET(0, v); return 1; }
    if (isKind(v, O_VSTRUCT)) { RET(0, obj((void *)((VStruct *)asObj(v))->ct)); return 1; }
    if (cdataType(v)) { RET(0, obj((void *)cdataType(v))); return 1; }
    if (isKind(v, O_FFN)) {
        FFun *f = asObj(v);
        if (f->fnct) { RET(0, obj((void *)f->fnct)); return 1; }
    }
    fail("ffi.typeof expects a ctype, cdata or bound function");
    return 0;
}
// The size/align/offset arguments: a ctype or a cdata-like value, with a value
// struct rejected before its private packed layout leaks out as a C layout.
static const CType *layoutArg(Value v, const char *what) {
    const CType *t = isKind(v, O_CT) ? asObj(v)
                   : isKind(v, O_VSTRUCT) ? ((VStruct *)asObj(v))->ct
                   : cdataType(v);
    if (!t) fail(what);
    if (t->ct == CT_VSTRUCT) fail("value struct has no C layout");
    return t;
}
NAT_PUB(nativeFfiSizeof) {
    (void)nargs;
    RET(0, num(layoutArg(ARG(0), "ffi.sizeof expects a ctype or cdata")->size));
    return 1;
}
NAT_PUB(nativeFfiAlignof) {
    (void)nargs;
    RET(0, num(layoutArg(ARG(0), "ffi.alignof expects a ctype or cdata")->align));
    return 1;
}
NAT_PUB(nativeFfiOffsetof) {
    const CType *t = isKind(ARG(0), O_VSTRUCT) ? ((VStruct *)asObj(ARG(0)))->ct
                                               : ctypeOf(ARG(0));
    if (t->ct == CT_VSTRUCT) fail("value struct has no C layout");
    if (t->ct != CT_STRUCT && t->ct != CT_UNION)
        fail("ffi.offsetof expects a struct or union ctype");
    Str *name = checkStr(ARG(1), "ffi.offsetof expects a field name");
    for (int i = 0; i < t->nfields; i++) {
        if (t->fields[i].name == name) {
            RET(0, num(t->fields[i].offset));
            return 1;
        }
    }
    RET(0, NIL);
    return 1;
}
NAT_PUB(nativeFfiGc) {
    if (!isKind(ARG(0), O_CD)) fail("ffi.gc expects a cdata");
    CData *cdata = asObj(ARG(0));
    int ct = cdata->ct->ct;
    if (ct != CT_PTR && ct != CT_STRUCT && ct != CT_UNION && ct != CT_ARRAY && ct != CT_FN)
        fail("ffi.gc: invalid C type");
    Value fin = ARG(1);
    if (!isNil(fin) && !isKind(fin, O_CLO) && !isKind(fin, O_NAT) && !isKind(fin, O_FFN))
        fail("ffi.gc: the finalizer must be a function or nil");
    gcFinalizerArm(cdata, !isNil(fin));
    gcSet(&cdata->gc, &cdata->fin, fin);
    RET(0, ARG(0));
    return 1;
}
#define MAX_FFI_LENGTH ((double)0x7fffffffu)
static size_t lengthArg(Value v, const char *what) {
    double d = isNum(v) ? asNum(v) : toNum(v, what);
    if (!(d >= 0 && d <= MAX_FFI_LENGTH) || (double)(uint32_t)d != d) fail(what);
    return (size_t)d;
}
static int byteArg(Value v, const char *what) {
    double d = isNum(v) ? asNum(v) : toNum(v, what);
    if (!(d >= -2147483648.0 && d <= 2147483647.0)) fail(what);
    return (int)d;
}
NAT_PUB(nativeFfiCopy) {
    void *dst = valueToPtr(ARG(0));
    void *src = valueToPtr(ARG(1));
    size_t len = lengthArg(ARG(2), "ffi.copy expects a length");
    if (!dst || !src) fail("ffi.copy cannot use a null pointer");
    memcpy(dst, src, len);
    RET(0, ARG(0));
    return 1;
}
NAT_PUB(nativeFfiFill) {
    void *dst = valueToPtr(ARG(0));
    size_t len = lengthArg(ARG(1), "ffi.fill expects a length");
    int byte = isNil(ARG(2)) ? 0 : byteArg(ARG(2), "ffi.fill expects a byte");
    if (!dst) fail("ffi.fill cannot use a null pointer");
    memset(dst, byte, len);
    RET(0, ARG(0));
    return 1;
}
NAT_PUB(nativeFfiAddr) {
    if (isKind(ARG(0), O_VSTRUCT)) fail("value struct has no C layout");
    if (isKind(ARG(0), O_CT) && ((CType *)asObj(ARG(0)))->ct == CT_VSTRUCT)
        fail("value struct has no C layout");
    if (!isObj(ARG(0))) fail("ffi.addr expects an object");
    RET(0, newPtrCdata(asObj(ARG(0))));
    return 1;
}
NAT_PUB(nativeFfiString) {
    Value v = ARG(0);
    if (isKind(v, O_STR)) { RET(0, v); return 1; }
    const char *p = valueToPtr(v);
    if (!p) { RET(0, NIL); return 1; }
    uint32_t len = isNil(ARG(1)) ? (uint32_t)strlen(p)
                                 : (uint32_t)lengthArg(ARG(1), "ffi.string expects a length");
    RET(0, newStr(p, len));
    return 1;
}
NAT_PUB(nativeFfiLib) {
    Value name = ARG(0);
    void *h = openLib(isNil(name) ? NULL : checkStr(name, "ffi.lib expects a library name")->data);
    Table *lib = newTable();
    tabSet(lib, str("__h"), newPtrCdata(h));
    tabSet(lib, str("bind"), obj(newNative(nativeFfiBind)));
    Value defs = ARG(1);
    if (!isNil(defs)) {
        Table *defsTable = checkTab(defs, "ffi.lib defs must be a table");
        for (uint32_t i = 0; defsTable->node && i <= defsTable->hmask; i++) {
            Node slot = defsTable->node[i];
            if (!isKind(slot.key, O_STR) ||
                !(isKind(slot.val, O_TAB) || isKind(slot.val, O_CT))) continue;
            if (!isKind(slot.val, O_CT) || ((CType *)asObj(slot.val))->ct != CT_FN)
                fail("ffi: a def must be a function type (ffi.fn)");
            CType *ct = asObj(slot.val);
            tabSet(lib, slot.key,
                   ffiBindSym(h, ((Str *)asObj(slot.key))->data, ct));
        }
    }
    RET(0, obj(lib));
    return 1;
}
NAT(nativeFfiBind) {
    (void)nargs;
    Table *lib = checkTab(ARG(0), "bind must be called as lib:bind(name, args, ret)");
    Value handle = tabGet(lib, str("__h"));
    if (!isKind(handle, O_CD)) fail("ffi: bind on something that is not an ffi library");
    Str *name = checkStr(ARG(1), "ffi: bind expects a function name");
    Table *argTypes = isNil(ARG(2)) ? NULL : checkTab(ARG(2), "ffi: bind args must be a table");
    Value fn = ffiBind(valueToPtr(handle), name->data, argTypes, ARG(3));
    tabSet(lib, ARG(1), fn);
    RET(0, fn);
    return 1;
}
#define FFI_PARAMS uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, \
                   double, double, double, double, double, double, double, double
#define FFI_ARGS ia[0], ia[1], ia[2], ia[3], ia[4], ia[5], \
                 da[0], da[1], da[2], da[3], da[4], da[5], da[6], da[7]
static uint64_t intArg(Value v, int type) {
    switch (type) {
    case F_STR:
        if (isKind(v, O_STR)) return (uint64_t)(uintptr_t)((Str *)asObj(v))->data;
        if (!isCdata(v)) fail("ffi: a string argument expected");
        return (uint64_t)(uintptr_t)valueToPtr(v);
    case F_PTR:
        if (isNum(v)) return (uint64_t)(int64_t)asNum(v);
        if (isKind(v, O_STR)) return (uint64_t)(uintptr_t)((Str *)asObj(v))->data;
        return (uint64_t)(uintptr_t)valueToPtr(v);
    case F_BOOL: return isFalsy(v) ? 0 : 1;
    case F_I64: return (uint64_t)cdataToI64(v, NUMARG);
    case F_U64: return cdataToU64(v, NUMARG);
    default:
        return isCdata(v) ? (uint64_t)cdataToI64(v, NUMARG)
             : isNum(v) ? (uint64_t)(int64_t)asNum(v)
                        : (uint64_t)toInt(v, NUMARG);
    }
}
static double fpArg(Value v, int type) {
    double d = isNum(v) ? asNum(v) : toNum(v, NUMARG);
    if (type != F_F32) return d;
    float f = (float)d;
    uint32_t lo;
    memcpy(&lo, &f, 4);
    uint64_t bits = lo;
    memcpy(&d, &bits, 8);
    return d;
}
// A C-layout temp for a ffi.ptr(value struct) parameter: natural C alignment
// rules, computed on demand from the private packed type.  C must not retain
// the pointer.
static uint32_t vsCAlign(const CType *t) {
    if (t->ct != CT_VSTRUCT) return CT_SIZE[t->ct];
    uint32_t a = 1;
    for (int i = 0; i < t->nfields; i++) {
        uint32_t fa = vsCAlign(t->fields[i].type);
        if (fa > a) a = fa;
    }
    return a;
}
static uint32_t vsCSize(const CType *t) {
    if (t->ct != CT_VSTRUCT) return CT_SIZE[t->ct];
    uint32_t off = 0, a = 1;
    for (int i = 0; i < t->nfields; i++) {
        uint32_t fa = vsCAlign(t->fields[i].type), sz = vsCSize(t->fields[i].type);
        off = (off + fa - 1) & ~(fa - 1);
        off += sz;
        if (fa > a) a = fa;
    }
    return (off + a - 1) & ~(a - 1);
}
static void vsToC(const CType *vs, const uint8_t *packed, uint8_t *c) {
    uint32_t off = 0;
    for (int i = 0; i < vs->nfields; i++) {
        const CType *ft = vs->fields[i].type;
        uint32_t fa = vsCAlign(ft);
        off = (off + fa - 1) & ~(fa - 1);
        if (ft->ct == CT_VSTRUCT) vsToC(ft, packed + vs->fields[i].offset, c + off);
        else memcpy(c + off, packed + vs->fields[i].offset, CT_SIZE[ft->ct]);
        off += vsCSize(ft);
    }
}
static void vsFromC(const CType *vs, const uint8_t *c, uint8_t *packed) {
    uint32_t off = 0;
    for (int i = 0; i < vs->nfields; i++) {
        const CType *ft = vs->fields[i].type;
        uint32_t fa = vsCAlign(ft);
        off = (off + fa - 1) & ~(fa - 1);
        if (ft->ct == CT_VSTRUCT) vsFromC(ft, c + off, packed + vs->fields[i].offset);
        else memcpy(packed + vs->fields[i].offset, c + off, CT_SIZE[ft->ct]);
        off += vsCSize(ft);
    }
}
static bool vsPtrParam(const CType *fnct, int i, const CType **vs) {
    if (!fnct->fields) return false;
    const CType *at = fnct->fields[i].type;
    if (!at || at->ct != CT_PTR || !at->base || at->base->ct != CT_VSTRUCT) return false;
    *vs = at->base;
    return true;
}
typedef struct { uint8_t *data; const CType *vs; } VsTemp;

int ffiCallCode(const CType *fnct, void *code, Value *args, int n, Value *ret) {
    if (!fnct || fnct->ct != CT_FN) fail("ffi: a function type expected");
    if (n != (int)fnct->nfields) fail("ffi: wrong number of arguments");
    // A callback may run while this call is on the C stack and push Lua frames
    // from G.top: it must sit above every live register of the calling frame
    // (the caller saved G.frame->pc before entering callSlow).
    Value *savedTop = G.top;
    if (G.frame) {
        Value *end = G.frame->base + G.frame->cl->p->framesize;
        if (end > G.top) G.top = end;
    }
    uint64_t ia[6] = { 0 };
    double da[8] = { 0 };
    int slotI[16] = { 0 }, slotD[16] = { 0 };
    int ni = 0, nd = 0;
    // newFFun rejected signatures that do not fit, so neither counter overflows.
    for (int i = 0; i < n; i++) {
        int type = fnct->sig[i + 1];
        if (type == F_F32 || type == F_DOUBLE) slotD[i] = nd++;
        else slotI[i] = ni++;
    }
    const CType *vsArg[16] = { 0 };
    for (int i = 0; i < n; i++) {
        if (!vsPtrParam(fnct, i, &vsArg[i])) continue;
        Value v = args[i];
        if (isNil(v)) continue;
        if (!isKind(v, O_VSTRUCT) || !sameType(vsArg[i], ((VStruct *)asObj(v))->ct))
            fail("ffi: a value struct argument expected for this pointer parameter");
    }
    // Plain arguments first: their conversions can raise, and no temp exists yet.
    for (int i = 0; i < n; i++) {
        if (vsArg[i]) continue;
        int type = fnct->sig[i + 1];
        if (type == F_F32 || type == F_DOUBLE) da[slotD[i]] = fpArg(args[i], type);
        else ia[slotI[i]] = intArg(args[i], type);
    }
    VsTemp temps[16];
    int ntemp = 0;
    for (int i = 0; i < n; i++) {
        if (!vsArg[i]) continue;
        Value v = args[i];
        if (isNil(v)) { ia[slotI[i]] = 0; continue; }
        uint32_t size = vsCSize(vsArg[i]);
        uint8_t *tmp = calloc(size ? size : 1, 1);
        if (!tmp) fail("out of memory");
        vsToC(vsArg[i], ((VStruct *)asObj(v))->data, tmp);
        temps[ntemp].data = tmp, temps[ntemp].vs = vsArg[i];
        ntemp++;
        ia[slotI[i]] = (uint64_t)(uintptr_t)tmp;
    }
#if !LJ_FFI_PORTABLE
    for (int i = 0; i < ntemp; i++) free(temps[i].data);
    G.top = savedTop;
    fail("ffi: foreign calls unsupported on this ABI");
    return 0;
#else
    union { uint64_t i; double d; float f; } r;
    switch (fnct->sig[0]) {
    case F_DOUBLE: r.d = ((double (*)(FFI_PARAMS))code)(FFI_ARGS); break;
    case F_F32: r.f = ((float (*)(FFI_PARAMS))code)(FFI_ARGS); break;
    default: r.i = ((uint64_t (*)(FFI_PARAMS))code)(FFI_ARGS); break;
    }
    // Copy modified fields back out, in order.
    int t = 0;
    for (int i = 0; i < n; i++) {
        if (!vsArg[i] || isNil(args[i])) continue;
        vsFromC(vsArg[i], temps[t].data, ((VStruct *)asObj(args[i]))->data);
        free(temps[t++].data);
    }
    G.top = savedTop;
    // A Lua error raised in a callback never longjmps across foreign frames:
    // it was caught by cbDispatch and is rethrown here, once the C call has
    // returned and its stack is gone.
    if (!isNil(cbError)) {
        Value e = cbError;
        cbError = NIL;
        cbErrorFlag = 0;
        throwValue(e);
    }
    if (fnct->sig[0] == F_VOID || !ret) return 0;
    switch (fnct->sig[0]) {
    case F_BOOL: ret[0] = boo(r.i != 0); break;
    case F_INT: ret[0] = num((double)(int32_t)(uint32_t)r.i); break;
    case F_I64: ret[0] = newScalarCdata(CT_I64, r.i); break;
    case F_U64: ret[0] = newScalarCdata(CT_U64, r.i); break;
    case F_F32: ret[0] = numCanonical((double)r.f); break;
    case F_DOUBLE: ret[0] = numCanonical(r.d); break;
    case F_STR: ret[0] = boxStr((const char *)(uintptr_t)r.i); break;
    default: ret[0] = boxPtr((void *)(uintptr_t)r.i); break;
    }
    return 1;
#endif
}
int ffiCall(FFun *f, Value *args, int n, Value *ret) {
    return ffiCallCode(f->fnct, f->fn, args, n, ret);
}

// Trace-side accessors (vm/trace_ffi.c polls the flag and rethrows the value).
uint8_t *ffiCbFlagRef(void) { return &cbErrorFlag; }
int ffiCbHasError(void) { return !isNil(cbError); }
Value ffiCbTakeError(void) {
    Value e = cbError;
    cbError = NIL;
    cbErrorFlag = 0;
    return e;
}
// The C-layout temp conversion for value-struct pointer parameters, shared
// with the traced CALLXS marshalling.
uint32_t ffiVsCSize(const CType *t) { return vsCSize(t); }
void ffiVsToC(const CType *vs, const uint8_t *packed, uint8_t *c) { vsToC(vs, packed, c); }
void ffiVsFromC(const CType *vs, const uint8_t *c, uint8_t *packed) { vsFromC(vs, c, packed); }

// --- callbacks -------------------------------------------------------------
// 128 trampolines per return class (integer/pointer/void and double), each with
// the same register shape as ffiCall's indirect call: six integer and eight
// float registers, so the slot is a compile-time constant and the dispatch
// code is shared.  A Lua error is caught in cbRun; ffiCall rethrows it.

typedef struct {
    uint8_t used, cls;
    const CType *fnct;
    Value fn;
} CbSlot;
static CbSlot cbSlots[2][128];
static bool cbInited;

static uint64_t cbDispatchI(int slot, const uint64_t *ia, const double *da);
static double cbDispatchD(int slot, const uint64_t *ia, const double *da);

#define CB_ARGS uint64_t a0, uint64_t a1, uint64_t a2, uint64_t a3, \
                uint64_t a4, uint64_t a5, \
                double f0, double f1, double f2, double f3, \
                double f4, double f5, double f6, double f7
#define CB_LOCALS \
    uint64_t ia[6] = { a0, a1, a2, a3, a4, a5 }; \
    double da[8] = { f0, f1, f2, f3, f4, f5, f6, f7 }
#define CB_ONE(n) \
    static uint64_t cbI##n(CB_ARGS) { CB_LOCALS; return cbDispatchI(n, ia, da); } \
    static double cbD##n(CB_ARGS) { CB_LOCALS; return cbDispatchD(n, ia, da); }
    CB_ONE(0) CB_ONE(1) CB_ONE(2) CB_ONE(3) CB_ONE(4) CB_ONE(5) CB_ONE(6) CB_ONE(7) CB_ONE(8) CB_ONE(9) CB_ONE(10) CB_ONE(11) CB_ONE(12) CB_ONE(13) CB_ONE(14) CB_ONE(15)
    CB_ONE(16) CB_ONE(17) CB_ONE(18) CB_ONE(19) CB_ONE(20) CB_ONE(21) CB_ONE(22) CB_ONE(23) CB_ONE(24) CB_ONE(25) CB_ONE(26) CB_ONE(27) CB_ONE(28) CB_ONE(29) CB_ONE(30) CB_ONE(31)
    CB_ONE(32) CB_ONE(33) CB_ONE(34) CB_ONE(35) CB_ONE(36) CB_ONE(37) CB_ONE(38) CB_ONE(39) CB_ONE(40) CB_ONE(41) CB_ONE(42) CB_ONE(43) CB_ONE(44) CB_ONE(45) CB_ONE(46) CB_ONE(47)
    CB_ONE(48) CB_ONE(49) CB_ONE(50) CB_ONE(51) CB_ONE(52) CB_ONE(53) CB_ONE(54) CB_ONE(55) CB_ONE(56) CB_ONE(57) CB_ONE(58) CB_ONE(59) CB_ONE(60) CB_ONE(61) CB_ONE(62) CB_ONE(63)
    CB_ONE(64) CB_ONE(65) CB_ONE(66) CB_ONE(67) CB_ONE(68) CB_ONE(69) CB_ONE(70) CB_ONE(71) CB_ONE(72) CB_ONE(73) CB_ONE(74) CB_ONE(75) CB_ONE(76) CB_ONE(77) CB_ONE(78) CB_ONE(79)
    CB_ONE(80) CB_ONE(81) CB_ONE(82) CB_ONE(83) CB_ONE(84) CB_ONE(85) CB_ONE(86) CB_ONE(87) CB_ONE(88) CB_ONE(89) CB_ONE(90) CB_ONE(91) CB_ONE(92) CB_ONE(93) CB_ONE(94) CB_ONE(95)
    CB_ONE(96) CB_ONE(97) CB_ONE(98) CB_ONE(99) CB_ONE(100) CB_ONE(101) CB_ONE(102) CB_ONE(103) CB_ONE(104) CB_ONE(105) CB_ONE(106) CB_ONE(107) CB_ONE(108) CB_ONE(109) CB_ONE(110) CB_ONE(111)
    CB_ONE(112) CB_ONE(113) CB_ONE(114) CB_ONE(115) CB_ONE(116) CB_ONE(117) CB_ONE(118) CB_ONE(119) CB_ONE(120) CB_ONE(121) CB_ONE(122) CB_ONE(123) CB_ONE(124) CB_ONE(125) CB_ONE(126) CB_ONE(127)
#undef CB_ONE
#undef CB_LOCALS
#undef CB_ARGS

typedef uint64_t (*CbFnI)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                          double, double, double, double, double, double, double, double);
typedef double (*CbFnD)(uint64_t, uint64_t, uint64_t, uint64_t, uint64_t, uint64_t,
                        double, double, double, double, double, double, double, double);
#define CB_IENTRY(n) cbI##n,
#define CB_DENTRY(n) cbD##n,
static const CbFnI cbIntEntry[128] = {
    CB_IENTRY(0) CB_IENTRY(1) CB_IENTRY(2) CB_IENTRY(3) CB_IENTRY(4) CB_IENTRY(5) CB_IENTRY(6) CB_IENTRY(7) CB_IENTRY(8) CB_IENTRY(9) CB_IENTRY(10) CB_IENTRY(11) CB_IENTRY(12) CB_IENTRY(13) CB_IENTRY(14) CB_IENTRY(15)
    CB_IENTRY(16) CB_IENTRY(17) CB_IENTRY(18) CB_IENTRY(19) CB_IENTRY(20) CB_IENTRY(21) CB_IENTRY(22) CB_IENTRY(23) CB_IENTRY(24) CB_IENTRY(25) CB_IENTRY(26) CB_IENTRY(27) CB_IENTRY(28) CB_IENTRY(29) CB_IENTRY(30) CB_IENTRY(31)
    CB_IENTRY(32) CB_IENTRY(33) CB_IENTRY(34) CB_IENTRY(35) CB_IENTRY(36) CB_IENTRY(37) CB_IENTRY(38) CB_IENTRY(39) CB_IENTRY(40) CB_IENTRY(41) CB_IENTRY(42) CB_IENTRY(43) CB_IENTRY(44) CB_IENTRY(45) CB_IENTRY(46) CB_IENTRY(47)
    CB_IENTRY(48) CB_IENTRY(49) CB_IENTRY(50) CB_IENTRY(51) CB_IENTRY(52) CB_IENTRY(53) CB_IENTRY(54) CB_IENTRY(55) CB_IENTRY(56) CB_IENTRY(57) CB_IENTRY(58) CB_IENTRY(59) CB_IENTRY(60) CB_IENTRY(61) CB_IENTRY(62) CB_IENTRY(63)
    CB_IENTRY(64) CB_IENTRY(65) CB_IENTRY(66) CB_IENTRY(67) CB_IENTRY(68) CB_IENTRY(69) CB_IENTRY(70) CB_IENTRY(71) CB_IENTRY(72) CB_IENTRY(73) CB_IENTRY(74) CB_IENTRY(75) CB_IENTRY(76) CB_IENTRY(77) CB_IENTRY(78) CB_IENTRY(79)
    CB_IENTRY(80) CB_IENTRY(81) CB_IENTRY(82) CB_IENTRY(83) CB_IENTRY(84) CB_IENTRY(85) CB_IENTRY(86) CB_IENTRY(87) CB_IENTRY(88) CB_IENTRY(89) CB_IENTRY(90) CB_IENTRY(91) CB_IENTRY(92) CB_IENTRY(93) CB_IENTRY(94) CB_IENTRY(95)
    CB_IENTRY(96) CB_IENTRY(97) CB_IENTRY(98) CB_IENTRY(99) CB_IENTRY(100) CB_IENTRY(101) CB_IENTRY(102) CB_IENTRY(103) CB_IENTRY(104) CB_IENTRY(105) CB_IENTRY(106) CB_IENTRY(107) CB_IENTRY(108) CB_IENTRY(109) CB_IENTRY(110) CB_IENTRY(111)
    CB_IENTRY(112) CB_IENTRY(113) CB_IENTRY(114) CB_IENTRY(115) CB_IENTRY(116) CB_IENTRY(117) CB_IENTRY(118) CB_IENTRY(119) CB_IENTRY(120) CB_IENTRY(121) CB_IENTRY(122) CB_IENTRY(123) CB_IENTRY(124) CB_IENTRY(125) CB_IENTRY(126) CB_IENTRY(127)
};
static const CbFnD cbDoubleEntry[128] = {
    CB_DENTRY(0) CB_DENTRY(1) CB_DENTRY(2) CB_DENTRY(3) CB_DENTRY(4) CB_DENTRY(5) CB_DENTRY(6) CB_DENTRY(7) CB_DENTRY(8) CB_DENTRY(9) CB_DENTRY(10) CB_DENTRY(11) CB_DENTRY(12) CB_DENTRY(13) CB_DENTRY(14) CB_DENTRY(15)
    CB_DENTRY(16) CB_DENTRY(17) CB_DENTRY(18) CB_DENTRY(19) CB_DENTRY(20) CB_DENTRY(21) CB_DENTRY(22) CB_DENTRY(23) CB_DENTRY(24) CB_DENTRY(25) CB_DENTRY(26) CB_DENTRY(27) CB_DENTRY(28) CB_DENTRY(29) CB_DENTRY(30) CB_DENTRY(31)
    CB_DENTRY(32) CB_DENTRY(33) CB_DENTRY(34) CB_DENTRY(35) CB_DENTRY(36) CB_DENTRY(37) CB_DENTRY(38) CB_DENTRY(39) CB_DENTRY(40) CB_DENTRY(41) CB_DENTRY(42) CB_DENTRY(43) CB_DENTRY(44) CB_DENTRY(45) CB_DENTRY(46) CB_DENTRY(47)
    CB_DENTRY(48) CB_DENTRY(49) CB_DENTRY(50) CB_DENTRY(51) CB_DENTRY(52) CB_DENTRY(53) CB_DENTRY(54) CB_DENTRY(55) CB_DENTRY(56) CB_DENTRY(57) CB_DENTRY(58) CB_DENTRY(59) CB_DENTRY(60) CB_DENTRY(61) CB_DENTRY(62) CB_DENTRY(63)
    CB_DENTRY(64) CB_DENTRY(65) CB_DENTRY(66) CB_DENTRY(67) CB_DENTRY(68) CB_DENTRY(69) CB_DENTRY(70) CB_DENTRY(71) CB_DENTRY(72) CB_DENTRY(73) CB_DENTRY(74) CB_DENTRY(75) CB_DENTRY(76) CB_DENTRY(77) CB_DENTRY(78) CB_DENTRY(79)
    CB_DENTRY(80) CB_DENTRY(81) CB_DENTRY(82) CB_DENTRY(83) CB_DENTRY(84) CB_DENTRY(85) CB_DENTRY(86) CB_DENTRY(87) CB_DENTRY(88) CB_DENTRY(89) CB_DENTRY(90) CB_DENTRY(91) CB_DENTRY(92) CB_DENTRY(93) CB_DENTRY(94) CB_DENTRY(95)
    CB_DENTRY(96) CB_DENTRY(97) CB_DENTRY(98) CB_DENTRY(99) CB_DENTRY(100) CB_DENTRY(101) CB_DENTRY(102) CB_DENTRY(103) CB_DENTRY(104) CB_DENTRY(105) CB_DENTRY(106) CB_DENTRY(107) CB_DENTRY(108) CB_DENTRY(109) CB_DENTRY(110) CB_DENTRY(111)
    CB_DENTRY(112) CB_DENTRY(113) CB_DENTRY(114) CB_DENTRY(115) CB_DENTRY(116) CB_DENTRY(117) CB_DENTRY(118) CB_DENTRY(119) CB_DENTRY(120) CB_DENTRY(121) CB_DENTRY(122) CB_DENTRY(123) CB_DENTRY(124) CB_DENTRY(125) CB_DENTRY(126) CB_DENTRY(127)
};
#undef CB_DENTRY
#undef CB_IENTRY

static void cbMark(void) {
    gcMarkValue(cbError);
    gcMarkValue(cbToString);
    for (int c = 0; c < 2; c++)
        for (int i = 0; i < 128; i++)
            if (cbSlots[c][i].used) {
                gcMarkValue(cbSlots[c][i].fn);
                if (cbSlots[c][i].fnct) gcMarkObj((void *)cbSlots[c][i].fnct);
            }
}
static void ffiExtInit(void) {
    if (cbInited) return;
    cbInited = true;
    gcAtMark(cbMark);
    gcRoot(&cbError);
    gcRoot(&cbToString);
}
static void cbBuildArgs(const CType *fnct, const uint64_t *ia, const double *da, Value *argv) {
    int ni = 0, nd = 0;
    for (int i = 0; i < fnct->nfields; i++) {
        switch (fnct->sig[i + 1]) {
        case F_F32: {
            double d = da[nd++];
            uint32_t lo;
            float f;
            memcpy(&lo, &d, 4);
            memcpy(&f, &lo, 4);
            argv[i] = numCanonical((double)f);
            break;
        }
        case F_DOUBLE: argv[i] = numCanonical(da[nd++]); break;
        case F_INT: argv[i] = num((double)(int32_t)(uint32_t)ia[ni++]); break;
        case F_BOOL: argv[i] = boo(ia[ni++] != 0); break;
        case F_I64: argv[i] = newScalarCdata(CT_I64, ia[ni++]); break;
        case F_U64: argv[i] = newScalarCdata(CT_U64, ia[ni++]); break;
        case F_STR: {
            const char *p = (const char *)(uintptr_t)ia[ni++];
            argv[i] = p ? newStr(p, (uint32_t)strlen(p)) : NIL;
            break;
        }
        default: argv[i] = boxPtr((void *)(uintptr_t)ia[ni++]); break;
        }
    }
}
// Runs one callback.  Returns 0 when the call could not complete; the Lua
// error is then in cbError.  The setjmp mirrors nativePcall, including the
// ljSetRunBase restore a longjmp skips.
static int cbRun(int cls, int slot, const uint64_t *ia, const double *da,
                 uint64_t *ri, double *rd) {
    CbSlot *s = &cbSlots[cls][slot];
    if (!s->used) return 0;
    if (!isNil(cbError)) return 0;   // C may keep calling after an error: do not re-enter Lua
    const CType *fnct = s->fnct;
    Value argv[14];
    Value r = NIL;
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
        cbError = G.errValue;
        G.errValue = NIL;
        cbErrorFlag = 1;
        return 0;
    }
    // Argument conversion allocates (cdata/strings) and can raise: keep it
    // under this setjmp too.
    cbBuildArgs(fnct, ia, da, argv);
    callBound(s->fn, argv, fnct->nfields, &r, 1, 1);
    if (cls == 1) *rd = valueAsDouble(r);
    else if (fnct->sig[0] == F_VOID) *ri = 0;
    else *ri = intArg(r, fnct->sig[0]);
    G.errJmp = prev;
    G.top = savedTop;
    return 1;
}
static uint64_t cbDispatchI(int slot, const uint64_t *ia, const double *da) {
    uint64_t r = 0;
    cbRun(0, slot, ia, da, &r, NULL);
    return r;
}
static double cbDispatchD(int slot, const uint64_t *ia, const double *da) {
    double r = 0.0;
    cbRun(1, slot, ia, da, NULL, &r);
    return r;
}
// The ctype a callback value uses: the CT_FN signature is the dispatch shape,
// while a function-pointer ctype (compat's int(*)(int)) is what the value
// reports through ffi.typeof.
static const CType *cbSigType(const CType *ct) {
    if (ct->ct == CT_FN) return ct;
    if (ct->ct == CT_PTR && ct->base && ct->base->ct == CT_FN) return ct->base;
    return NULL;
}
static Value newCallback(const CType *outct, Value luaFn) {
    const CType *fnct = cbSigType(outct);
    if (!fnct) fail("ffi.callback expects a function type");
    if (fnct->sig[0] == F_F32) fail("ffi: a callback cannot return float");
    checkSig(fnct->sig, fnct->nfields);
    int cls = fnct->sig[0] == F_DOUBLE;
    ffiExtInit();
    int slot = -1;
    for (int i = 0; i < 128; i++)
        if (!cbSlots[cls][i].used) { slot = i; break; }
    if (slot < 0) fail("ffi: callback pool exhausted (128 trampolines per return class)");
    CbSlot *s = &cbSlots[cls][slot];
    s->used = 1;
    s->cls = (uint8_t)cls;
    s->fnct = fnct;
    s->fn = luaFn;
    void *code = (void *)(uintptr_t)(cls ? (void *)cbDoubleEntry[slot] : (void *)cbIntEntry[slot]);
    Value v = newCdata(outct);
    memcpy(((CData *)asObj(v))->data, &code, PTR_BYTES);
    return v;
}
static CbSlot *cbFind(void *p) {
    for (int c = 0; c < 2; c++)
        for (int i = 0; i < 128; i++) {
            void *e = (void *)(uintptr_t)(c ? (void *)cbDoubleEntry[i] : (void *)cbIntEntry[i]);
            if (e == p) return cbSlots[c][i].used ? &cbSlots[c][i] : NULL;
        }
    return NULL;
}
NAT_PUB(nativeFfiCallback) {
    const CType *ct = ctypeOf(ARG(0));
    if (!cbSigType(ct)) fail("ffi.callback expects a function type (ffi.fn(ret, {args}))");
    Value fn = ARG(1);
    if (!isKind(fn, O_CLO) && !isKind(fn, O_NAT))
        fail("ffi.callback expects a Lua function");
    RET(0, newCallback(ct, fn));
    return 1;
}
NAT_PUB(nativeFfiFreeCallback) {
    (void)ret;
    void *p = valueToPtr(ARG(0));
    CbSlot *s = p ? cbFind(p) : NULL;
    if (!s) fail("ffi: not a callback function pointer");
    s->used = 0;
    s->fnct = NULL;
    s->fn = NIL;
    return 0;
}

// ffi.struct values print like cdata; table.c routes MM_TOSTRING here.
NAT(nativeVStructToString) {
    (void)nargs;
    char buf[48];
    int n = snprintf(buf, sizeof buf, "cdata<vstruct>: %p", asObj(ARG(0)));
    RET(0, newStr(buf, (uint32_t)(n > 0 ? n : 0)));
    return 1;
}
Value vstructMeta(int mm) {
    if (mm != MM_TOSTRING) return NIL;
    if (isNil(cbToString)) {
        ffiExtInit();
        cbToString = obj(newNative(nativeVStructToString));
    }
    return cbToString;
}
