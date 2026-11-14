// lj — the foreign function interface: ctypes, cdata, the natives behind the
// native API, and ffiCall().  See vm/ffi.h for the ctype/FFun contract; derived
// ctypes are interned in `ctRegistry`, a permanent GC root, so pointer
// equality is type identity.
#include <limits.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include "convert.h"
#include "error.h"
#include "ffi.h"
#include "gc.h"
#include "natives_internal.h"
#include "platform.h"
#include "strings.h"
#include "tables.h"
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
// Interned derived ctypes.  The table is a permanent GC root: every canonical
// ctype, and therefore every field name it holds, stays alive with it.
static Value ctRegistry = NIL;
void ctInitBuiltins(void) {
    if (ctInit) return;
    ctInit = true;
    for (int i = 0; i < NCT; i++) {
        ctBuiltins[i].kind = O_CT;
        ctBuiltins[i].ct = CT_DEFS[i].ct;
        ctBuiltins[i].nfields = 0;
        ctBuiltins[i].size = CT_DEFS[i].size, ctBuiltins[i].align = CT_DEFS[i].align;
        ctBuiltins[i].fields = NULL;
        ctBuiltins[i].n = 0;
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
    case CT_FN:
        return a->nfields == b->nfields && a->sig && b->sig &&
               memcmp(a->sig, b->sig, (size_t)a->nfields + 1) == 0;
    default: return false;
    }
}
static const CType *intern(CType *cand) {
    Table *r = registry();
    for (uint32_t i = 0; i < r->alen; i++) {
        const CType *have = asObj(r->arr[i]);
        if (sameType(have, cand)) {
            // The candidate is already a GC object: the sweep frees these
            // side buffers for every O_CT, so clear them before dropping the
            // reference or the next collection would free them again.
            free(cand->fields);
            free(cand->sig);
            cand->fields = NULL;
            cand->sig = NULL;
            return have;
        }
    }
    tabSet(r, num((double)r->alen + 1), obj(cand));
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
static const CType *ctFn(const uint8_t *sig, int nargs) {
    CType *t = newCType(CT_FN);
    t->nfields = (uint16_t)nargs;
    t->size = t->align = (uint32_t)sizeof(void *);
    t->sig = malloc((size_t)nargs + 1);
    if (!t->sig) fail("out of memory");
    memcpy(t->sig, sig, (size_t)nargs + 1);
    return intern(t);
}
// Payload shape per scalar ctype kind: byte width and integer signedness.
static const uint8_t CT_SIZE[CT_UNION + 1] = {
    [CT_F32] = 4, [CT_F64] = 8, [CT_I8] = 1, [CT_U8] = 1,
    [CT_I16] = 2, [CT_U16] = 2, [CT_I32] = 4, [CT_U32] = 4,
    [CT_I64] = 8, [CT_U64] = 8, [CT_PTR] = sizeof(void *),
    [CT_FN] = sizeof(void *), [CT_BOOL] = 1,
};
static const bool CT_SIGNED[CT_UNION + 1] = {
    [CT_I8] = true, [CT_I16] = true, [CT_I32] = true, [CT_I64] = true,
};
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
void scalarStoreI64(uint8_t *p, int ct, int64_t x) { scalarStoreU64(p, ct, (uint64_t)x); }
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
    default: return F_INT;
    }
}
static int sigFromTable(Value retSpec, Table *argsT, uint8_t *sig) {
    int nargs = argsT ? (int)tabLen(argsT) : 0;
    if (nargs > 255) fail("ffi: too many arguments");
    sig[0] = (uint8_t)ffiTypeSpec(retSpec);
    for (int i = 0; i < nargs; i++)
        sig[i + 1] = (uint8_t)ffiTypeSpec(tabGet(argsT, num(i + 1)));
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
static FFun *newFFun(void *fn, const uint8_t *sig, int nargs) {
    checkSig(sig, nargs);
    FFun *f = gcAllocZeroed(sizeof(FFun) + (size_t)nargs, O_FFN);
    f->fn = fn;
    f->ret = sig[0];
    f->nargs = (uint16_t)nargs;
    memcpy(f->args, sig + 1, (size_t)nargs);
    return f;
}
static Value boxPtr(void *p) { return p ? newPtrCdata(p) : NIL; }
static Value boxStr(const char *p) { return p ? newStr(p, (uint32_t)strlen(p)) : NIL; }
static void *openLib(const char *name) {
#if LJ_FFI_PORTABLE
    void *h = NULL;
    if (!name || !strcmp(name, "c")) h = dlopen(NULL, RTLD_LAZY | RTLD_GLOBAL);
    if (!h && name) {
        h = dlopen(name, RTLD_LAZY | RTLD_GLOBAL);
        if (!h && !strchr(name, '/') && !strchr(name, '.')) {
            static const char *FORMS[] = { "lib%s.so", "lib%s.dylib", "%s.dll" };
            char buf[256];
            for (int i = 0; i < 3 && !h; i++)
                h = dlopen((snprintf(buf, sizeof buf, FORMS[i], name), buf),
                           RTLD_LAZY | RTLD_GLOBAL);
        }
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
static Value ffiBindSig(void *h, const char *name, const uint8_t *sig, int nargs) {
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
    return obj(newFFun(sym, sig, nargs));
}
static Value ffiBind(void *h, const char *name, Table *argsT, Value retSpec) {
    uint8_t sig[256];
    int nargs = sigFromTable(retSpec, argsT, sig);
    return ffiBindSig(h, name, sig, nargs);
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
Value newCdataRef(const CType *ct, Value owner, uint8_t *ptr, uint8_t flags) {
    CDataRef *r = gcAllocZeroed(sizeof(CDataRef), O_CDV);
    r->ct = ct;
    r->owner = owner;
    r->ptr = ptr;
    r->flags = flags;
    return obj(r);
}
static bool cdataParts(Value v, const CType **tp, uint8_t **pp, Value *owner) {
    const CType *t = cdataType(v);
    if (!t) return false;
    *tp = t;
    *pp = cdataPtr(v);
    *owner = isKind(v, O_CDV) ? ((CDataRef *)asObj(v))->owner : v;
    return true;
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
    if (isCdata(v)) return cdataToAddress(v);
    return (void *)(uintptr_t)ffiNumToU64(toNum(
        v, "ffi: a pointer must be a string, cdata, number or nil"));
}
static Value elemLoad(Value owner, const CType *t, const uint8_t *p) {
    switch (t->ct) {
    case CT_STRUCT: case CT_UNION:
        return newCdataRef(t, owner, (uint8_t *)p, CDREF_FIELD);
    case CT_ARRAY:
        return newCdataRef(t, owner, (uint8_t *)p, CDREF_ARRAY);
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
        return obj(newFFun(code, t->sig, t->nfields));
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
static const uint8_t *cdataBytes(Value v, const CType *ct) {
    if (cdataType(v) == ct) return cdataPtr(v);
    return NULL;
}
static void elemStore(const CType *t, uint8_t *p, Value v) {
    switch (t->ct) {
    case CT_STRUCT: case CT_UNION: case CT_ARRAY: {
        const uint8_t *src = cdataBytes(v, t);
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
            scalarStoreI64(p, t->ct, scalarLoadI64(cdataPtr(v), cdataType(v)->ct));
        else
            scalarStore(p, t->ct, valueAsDouble(v));
        return;
    }
}
static const CType *structField(const CType *st, Value k, uint8_t *base, uint8_t **out) {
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
static bool indexValue(Value k, int64_t *out) {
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
static const CType *arrayElement(const CType *at, const uint8_t *data,
                                 int64_t index, uint8_t **out) {
    const CType *base = at->base;
    if (!base) fail("ffi: malformed array type");
    *out = (uint8_t *)data + index * (int64_t)base->size;
    return base;
}
static const CType *pointerElement(const CType *pt, const uint8_t *payload,
                                   int64_t index, uint8_t **out) {
    const CType *base = pt->base;
    if (!base) return NULL;
    if (base->size == 0) fail("ffi: pointer arithmetic on a type with no size");
    void *ptr;
    memcpy(&ptr, payload, PTR_BYTES);
    *out = (uint8_t *)ptr + index * (int64_t)base->size;
    return base;
}
static const CType *cdataTarget(const CType *ct, uint8_t *data, Value k, uint8_t **out) {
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
static const CType *directField(CData *c, Value k, uint8_t **p) {
    if (((Obj *)c)->kind != O_CD || !isKind(k, O_STR)) return NULL;
    if (c->ct->ct != CT_STRUCT && c->ct->ct != CT_UNION) return NULL;
    return structField(c->ct, k, c->data, p);
}
bool cdataGet(CData *c, Value k, Value *out) {
    uint8_t *p;
    const CType *t = directField(c, k, &p);
    if (t) { *out = elemLoad(obj(c), t, p); return true; }
    Value owner;
    if (!cdataParts(obj(c), &t, &p, &owner)) return false;
    const CType *field = cdataTarget(t, p, k, &p);
    if (!field) return false;
    *out = elemLoad(owner, field, p);
    return true;
}
bool cdataSet(CData *c, Value k, Value v) {
    uint8_t *p;
    const CType *t = directField(c, k, &p);
    if (t) { elemStore(t, p, v); return true; }
    Value owner;
    if (!cdataParts(obj(c), &t, &p, &owner)) return false;
    const CType *field = cdataTarget(t, p, k, &p);
    if (!field) return false;
    elemStore(field, p, v);
    return true;
}
void cdataInit(CData *c, Value v) {
    const CType *t = c->ct;
    if (t->ct == CT_STRUCT) fail("ffi: cannot convert this cdata to a struct");
    // Integer strings are parsed exactly; a double would lose bits above 2^53.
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
            scalarStoreI64(c->data, t->ct, i);
        }
        return;
    }
    elemStore(t, c->data, v);
}
static const uint8_t *scalarPayload(Value v, const CType **tp, const char *what) {
    const CType *t = cdataType(v);
    if (!t) return NULL;
    if (t->ct == CT_STRUCT || t->ct == CT_UNION ||
        t->ct == CT_ARRAY || t->ct == CT_VOID) fail(what);
    *tp = t;
    return cdataPtr(v);
}
int64_t cdataToI64(Value v, const char *what) {
    const CType *t;
    const uint8_t *p = scalarPayload(v, &t, what);
    if (p) return scalarLoadI64(p, t->ct);
    if (isNum(v)) return ffiNumToI64(asNum(v));
    double d;
    if (coerce(v, &d)) return ffiNumToI64(d);
    fail(what);
    return 0;
}
uint64_t cdataToU64(Value v, const char *what) {
    const CType *t;
    const uint8_t *p = scalarPayload(v, &t, what);
    if (p) return scalarLoadU64(p, t->ct);
    if (isNum(v)) return ffiNumToU64(asNum(v));
    double d;
    if (coerce(v, &d)) return ffiNumToU64(d);
    fail(what);
    return 0;
}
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
    // Two references name the same object when their addresses match.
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
    const char *fn = kind == CT_UNION ? "ffi.union" : "ffi.struct";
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
        fields[i - 1].offset = 0;
    }
    return obj((void *)ctAggregate(kind, fields, len));
}
NAT_PUB(nativeFfiStruct) {
    RET(0, aggregateFromSpec(ARG(0), CT_STRUCT));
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
    sigFromTable(ARG(1), argTypes, sig);
    RET(0, obj((void *)ctFn(sig, nparams)));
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
// Initializer walker; the three table constructors differ in one key conversion.
typedef bool (*EntryFn)(CData *c, Value k, Value v);
static void initFromTable(CData *c, Table *t, EntryFn fn) {
    for (uint32_t i = 0; i < t->alen; i++)
        if (!isNil(t->arr[i])) fn(c, num((double)i + 1), t->arr[i]);
    for (uint32_t i = 0; i < t->cap; i++) {
        Value k = t->slots[i].key, v = t->slots[i].val;
        if (!isNil(k) && !isNil(v)) fn(c, k, v);
    }
}
static bool structEntry(CData *c, Value k, Value v) {
    if (!cdataSet(c, k, v)) fail("ffi: unknown struct field in constructor");
    return true;
}
static bool unionEntry(CData *c, Value k, Value v) {
    if (!cdataSet(c, k, v)) fail("ffi: unknown union field in constructor");
    return true;
}
static bool arrayEntry(CData *c, Value k, Value v) {
    if (!isNum(k)) return true;               // non-numeric keys are not elements
    double d = asNum(k);
    if (d != d || d < 1 || d > 4294967295.0 || (double)(uint32_t)d != d)
        fail("ffi: an array initializer index must be a positive integer");
    if (d > (double)c->ct->n) fail("ffi: too many array initializers");
    if (!cdataSet(c, num(d - 1), v)) fail("ffi: incompatible array element initializer");
    return true;
}
static Value constructCdata(const CType *ctype, Value init, int hasInit) {
    if (ctype->ct == CT_FN) {
        void *code = valueToPtr(init);
        if (!code) fail("ffi: a function type expects a code pointer");
        return obj(newFFun(code, ctype->sig, ctype->nfields));
    }
    Value cdataValue = newCdata(ctype);
    CData *cdata = asObj(cdataValue);
    if (ctype->ct == CT_STRUCT || ctype->ct == CT_ARRAY || ctype->ct == CT_UNION) {
        if (!hasInit) return cdataValue;
        const uint8_t *src = cdataBytes(init, ctype);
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
            EntryFn fn = ctype->ct == CT_ARRAY ? arrayEntry
                       : ctype->ct == CT_UNION ? unionEntry : structEntry;
            initFromTable(cdata, asObj(init), fn);
            return cdataValue;
        }
        fail(ctype->ct == CT_ARRAY ? "ffi: an array constructor expects a table, string or cdata"
             : ctype->ct == CT_UNION ? "ffi: a union constructor expects a table or cdata"
             : "a struct constructor expects a table or cdata");
    }
    if (hasInit) cdataInit(cdata, init);
    return cdataValue;
}
NAT_PUB(nativeNewCdata) {
    if (!isKind(ARG(0), O_CT)) fail("attempt to call a non-ctype value");
    const CType *ctype = asObj(ARG(0));
    Value init = ARG(1);
    if (ctype->ct == CT_VOID || ctype->ct == CT_STR || ctype->ct == CT_BOOL)
        fail("ffi: this type is only valid in function signatures");
    if (ctype == builtinType(CT_PTR)) {
        if (nargs == 1) { RET(0, ARG(0)); return 1; }
        if (isKind(init, O_CT)) {
            RET(0, obj((void *)ctPtrTo(ctypeOf(init))));
            return 1;
        }
    }
    RET(0, constructCdata(ctype, init, nargs > 1));
    return 1;
}
NAT_PUB(nativeFfiTypeof) {
    Value v = ARG(0);
    if (isKind(v, O_CT)) { RET(0, v); return 1; }
    if (cdataType(v)) { RET(0, obj((void *)cdataType(v))); return 1; }
    if (isKind(v, O_FFN)) {
        FFun *f = asObj(v);
        uint8_t sig[256];
        memcpy(sig, &f->ret, 1);
        memcpy(sig + 1, f->args, f->nargs);
        RET(0, obj((void *)ctFn(sig, f->nargs)));
        return 1;
    }
    fail("ffi.typeof expects a ctype, cdata or bound function");
    return 0;
}
static const CType *layoutType(Value v, const char *what) {
    if (isKind(v, O_CT)) return asObj(v);
    const CType *t = cdataType(v);
    if (!t) fail(what);
    return t;
}
NAT_PUB(nativeFfiSizeof) {
    (void)nargs;
    RET(0, num(layoutType(ARG(0), "ffi.sizeof expects a ctype or cdata")->size));
    return 1;
}
NAT_PUB(nativeFfiAlignof) {
    (void)nargs;
    RET(0, num(layoutType(ARG(0), "ffi.alignof expects a ctype or cdata")->align));
    return 1;
}
NAT_PUB(nativeFfiOffsetof) {
    const CType *t = ctypeOf(ARG(0));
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
    gcSet(&cdata->fin, fin);
    RET(0, ARG(0));
    return 1;
}
// 2^31-1 keeps every length exactly representable and inside a Str's uint32_t.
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
        for (uint32_t i = 0; i < defsTable->cap; i++) {
            Slot slot = defsTable->slots[i];
            if (!isKind(slot.key, O_STR) ||
                !(isKind(slot.val, O_TAB) || isKind(slot.val, O_CT))) continue;
            if (!isKind(slot.val, O_CT) || ((CType *)asObj(slot.val))->ct != CT_FN)
                fail("ffi: a def must be a function type (ffi.fn)");
            CType *ct = asObj(slot.val);
            tabSet(lib, slot.key,
                   ffiBindSig(h, ((Str *)asObj(slot.key))->data, ct->sig, ct->nfields));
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
// One prototype for every call: six integer registers and eight FP registers,
// exactly SysV/AAPCS64/LP64D argument placement.  A double or float return is
// read through the matching prototype (the value comes back in xmm0).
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
int ffiCall(FFun *f, Value *args, int n, Value *ret) {
    if (n != (int)f->nargs) fail("ffi: wrong number of arguments");
    uint64_t ia[6] = { 0 };
    double da[8] = { 0 };
    int ni = 0, nd = 0;
    // newFFun rejected signatures that do not fit, so neither counter overflows.
    for (int i = 0; i < n; i++) {
        int type = f->args[i];
        if (type == F_F32 || type == F_DOUBLE) da[nd++] = fpArg(args[i], type);
        else ia[ni++] = intArg(args[i], type);
    }
#if !LJ_FFI_PORTABLE
    fail("ffi: foreign calls unsupported on this ABI");
    return 0;
#else
    union { uint64_t i; double d; float f; } r;
    switch (f->ret) {
    case F_DOUBLE: r.d = ((double (*)(FFI_PARAMS))f->fn)(FFI_ARGS); break;
    case F_F32: r.f = ((float (*)(FFI_PARAMS))f->fn)(FFI_ARGS); break;
    default: r.i = ((uint64_t (*)(FFI_PARAMS))f->fn)(FFI_ARGS); break;
    }
    if (f->ret == F_VOID) return 0;
    switch (f->ret) {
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
