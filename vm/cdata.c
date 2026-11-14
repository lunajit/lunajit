// lj — cdata payload access, cdata references and cdata arithmetic.
//
// The type registry and cdata allocation live in ctype.c.  Integer cdata is
// exact: every load/store of an i64/u64 payload keeps its 64 bits, and
// arithmetic follows the reference implementation's sticky 64-bit rules.  Only
// `tonumber` and the float conversion helpers are allowed to round through a
// double.

#include <limits.h>
#include <stdlib.h>
#include <string.h>

#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "platform.h"
#include "strings.h"
#include "tables.h"
#if LJ_HAS_FFI
#include "ffi.h"
#endif

// The payload width of a pointer/str cdata: 8 on LP64, 4 on wasm32.  Payloads
// are always allocated at least 8 bytes, so a 4-byte write leaves the rest
// zeroed rather than reading the previous owner's bytes.
#define PTR_BYTES (sizeof(void *))

#define I64_MIN_BITS 0x8000000000000000ULL

// ---------------------------------------------------------------------------
// Exact scalar payload access
// ---------------------------------------------------------------------------

double scalarLoad(const uint8_t *p, int ct) {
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
    case CT_PTR: { void *x; memcpy(&x, p, PTR_BYTES); return (double)(uintptr_t)x; }
    default: return 0;
    }
}

int64_t scalarLoadI64(const uint8_t *p, int ct) {
    switch (ct) {
    case CT_I8:  { int8_t x; memcpy(&x, p, 1); return x; }
    case CT_U8:  { uint8_t x; memcpy(&x, p, 1); return x; }
    case CT_I16: { int16_t x; memcpy(&x, p, 2); return x; }
    case CT_U16: { uint16_t x; memcpy(&x, p, 2); return x; }
    case CT_I32: { int32_t x; memcpy(&x, p, 4); return x; }
    case CT_U32: { uint32_t x; memcpy(&x, p, 4); return x; }
    case CT_I64: { int64_t x; memcpy(&x, p, 8); return x; }
    case CT_U64: { uint64_t x; memcpy(&x, p, 8); return (int64_t)x; }
    case CT_F32: case CT_F64: return ffiNumToI64(scalarLoad(p, ct));
    case CT_PTR: case CT_FN: {
        void *x; memcpy(&x, p, PTR_BYTES); return (int64_t)(intptr_t)x;
    }
    default: return 0;
    }
}

uint64_t scalarLoadU64(const uint8_t *p, int ct) {
    switch (ct) {
    case CT_I8:  { int8_t x; memcpy(&x, p, 1); return (uint64_t)(int64_t)x; }
    case CT_U8:  { uint8_t x; memcpy(&x, p, 1); return x; }
    case CT_I16: { int16_t x; memcpy(&x, p, 2); return (uint64_t)(int64_t)x; }
    case CT_U16: { uint16_t x; memcpy(&x, p, 2); return x; }
    case CT_I32: { int32_t x; memcpy(&x, p, 4); return (uint64_t)(int64_t)x; }
    case CT_U32: { uint32_t x; memcpy(&x, p, 4); return x; }
    case CT_I64: { int64_t x; memcpy(&x, p, 8); return (uint64_t)x; }
    case CT_U64: { uint64_t x; memcpy(&x, p, 8); return x; }
    case CT_F32: case CT_F64: return ffiNumToU64(scalarLoad(p, ct));
    case CT_PTR: case CT_FN: {
        void *x; memcpy(&x, p, PTR_BYTES); return (uint64_t)(uintptr_t)x;
    }
    default: return 0;
    }
}

void scalarStoreI64(uint8_t *p, int ct, int64_t x) {
    switch (ct) {
    case CT_I8:  { int8_t v = (int8_t)x; memcpy(p, &v, 1); break; }
    case CT_U8:  { uint8_t v = (uint8_t)(uint64_t)x; memcpy(p, &v, 1); break; }
    case CT_I16: { int16_t v = (int16_t)x; memcpy(p, &v, 2); break; }
    case CT_U16: { uint16_t v = (uint16_t)(uint64_t)x; memcpy(p, &v, 2); break; }
    case CT_I32: { int32_t v = (int32_t)x; memcpy(p, &v, 4); break; }
    case CT_U32: { uint32_t v = (uint32_t)(uint64_t)x; memcpy(p, &v, 4); break; }
    case CT_I64: case CT_U64: { int64_t v = x; memcpy(p, &v, 8); break; }
    case CT_PTR: case CT_FN: {
        void *v = (void *)(uintptr_t)(uint64_t)x; memcpy(p, &v, PTR_BYTES); break;
    }
    default: break;
    }
}

void scalarStoreU64(uint8_t *p, int ct, uint64_t x) {
    switch (ct) {
    case CT_I8:  { int8_t v = (int8_t)(uint64_t)x; memcpy(p, &v, 1); break; }
    case CT_U8:  { uint8_t v = (uint8_t)x; memcpy(p, &v, 1); break; }
    case CT_I16: { int16_t v = (int16_t)(uint64_t)x; memcpy(p, &v, 2); break; }
    case CT_U16: { uint16_t v = (uint16_t)x; memcpy(p, &v, 2); break; }
    case CT_I32: { int32_t v = (int32_t)(uint64_t)x; memcpy(p, &v, 4); break; }
    case CT_U32: { uint32_t v = (uint32_t)x; memcpy(p, &v, 4); break; }
    case CT_I64: case CT_U64: { uint64_t v = x; memcpy(p, &v, 8); break; }
    case CT_PTR: case CT_FN: {
        void *v = (void *)(uintptr_t)x; memcpy(p, &v, PTR_BYTES); break;
    }
    default: break;
    }
}

void scalarStore(uint8_t *p, int ct, double d) {
    switch (ct) {
    case CT_F32: { float x = (float)d; memcpy(p, &x, 4); break; }
    case CT_F64: { double x = d; memcpy(p, &x, 8); break; }
    case CT_I8:  { int8_t x = (int8_t)ffiNumToI64(d); memcpy(p, &x, 1); break; }
    case CT_U8:  { uint8_t x = (uint8_t)ffiNumToU64(d); memcpy(p, &x, 1); break; }
    case CT_I16: { int16_t x = (int16_t)ffiNumToI64(d); memcpy(p, &x, 2); break; }
    case CT_U16: { uint16_t x = (uint16_t)ffiNumToU64(d); memcpy(p, &x, 2); break; }
    case CT_I32: { int32_t x = (int32_t)ffiNumToI64(d); memcpy(p, &x, 4); break; }
    case CT_U32: { uint32_t x = (uint32_t)ffiNumToU64(d); memcpy(p, &x, 4); break; }
    case CT_I64: { int64_t x = ffiNumToI64(d); memcpy(p, &x, 8); break; }
    case CT_U64: { uint64_t x = ffiNumToU64(d); memcpy(p, &x, 8); break; }
    case CT_PTR: { void *x = (void *)(uintptr_t)ffiNumToU64(d); memcpy(p, &x, PTR_BYTES); break; }
    default: break;
    }
}

// The reference double→integer conversions.  Out-of-range and NaN become
// INT64_MIN; uint64 follows the reference wrap rules (negative values two's
// complement, values >= 2^64 wrapped by one 2^64 step).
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

// ---------------------------------------------------------------------------
// Object access
// ---------------------------------------------------------------------------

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

const uint8_t *cdataBytes(Value v, const CType *ct) {
    if (isKind(v, O_CD) && ((CData *)asObj(v))->ct == ct)
        return ((CData *)asObj(v))->data;
    if (isKind(v, O_CDV) && ((CDataRef *)asObj(v))->ct == ct)
        return ((CDataRef *)asObj(v))->ptr;
    return NULL;
}

// Array types are created per ffi.arraytype() call and are not canonicalized,
// so two arrays are the same C type when their element type and count match.
// Every other aggregate keeps pointer identity, matching the struct field copy
// rule that already existed.
static bool ctypeCompatible(const CType *a, const CType *b) {
    if (a == b) return true;
    if (!a || !b || a->ct != b->ct) return false;
    if (a->ct == CT_ARRAY)
        return a->n == b->n && ctypeCompatible(a->base, b->base);
    return false;
}

const uint8_t *cdataCopySource(Value v, const CType *ct) {
    const CType *vt = cdataType(v);
    if (!vt || !ctypeCompatible(vt, ct)) return NULL;
    return cdataPtr(v);
}

typedef struct {
    const CType *ct;
    uint8_t *data;
    Value owner;
    uint8_t flags;
} CDataView;

// Dispatches on the object kind.  meta.c hands us the object pointer as a
// CData*; an O_CDV has a different layout, so never trust the static type.
static bool cdataView(void *o, CDataView *view) {
    if (!o) return false;
    switch (((GCHead *)o)->kind) {
    case O_CD: {
        CData *c = o;
        view->ct = c->ct;
        view->data = c->data;
        view->owner = obj(c);
        view->flags = 0;
        return true;
    }
    case O_CDV: {
        CDataRef *r = o;
        view->ct = r->ct;
        view->data = r->ptr;
        view->owner = r->owner;
        view->flags = r->flags;
        return true;
    }
    default:
        return false;
    }
}

Value newCdataRef(const CType *ct, Value owner, uint8_t *ptr, uint8_t flags) {
    CDataRef *r = gcAllocZeroed(sizeof(CDataRef), O_CDV);
    r->ct = ct;
    r->owner = owner;
    r->ptr = ptr;
    r->flags = flags;
    return obj(r);
}

// ---------------------------------------------------------------------------
// Pointer conversion
// ---------------------------------------------------------------------------

static void *cdataToAddress(Value v) {
    const CType *t = cdataType(v);
    uint8_t *p = cdataPtr(v);
    if (!t || !p) return NULL;
    switch (t->ct) {
    case CT_PTR: case CT_FN: {
        void *x; memcpy(&x, p, PTR_BYTES); return x;
    }
    case CT_STRUCT: return p;
    case CT_ARRAY: case CT_UNION:
        // Arrays and unions decay to their storage's address, never to a
        // numeric value (the pointer-decay rule for aggregate arguments).
        return p;
    case CT_F32: case CT_F64:
        return (void *)(uintptr_t)ffiNumToU64(scalarLoad(p, t->ct));
    default:
        if (ctIsInt(t->ct))
            return (void *)(uintptr_t)scalarLoadU64(p, t->ct);
        return p;
    }
}

void *valueToPtr(Value v) {
    if (isNil(v)) return NULL;
    if (isKind(v, O_STR)) return ((Str *)asObj(v))->data;
    if (isKind(v, O_FFN)) return ((FFun *)asObj(v))->fn;
    if (isKind(v, O_CD)) {
        CData *c = asObj(v);
        if (c->ct->ct == CT_PTR) {
            void *p;
            memcpy(&p, c->data, PTR_BYTES);
            return p;
        }
        if (c->ct->ct == CT_STRUCT || c->ct->ct == CT_ARRAY ||
            c->ct->ct == CT_UNION)
            return c->data;
    }
    if (isCdata(v)) return cdataToAddress(v);
    return (void *)(uintptr_t)ffiNumToU64(toNum(
        v, "ffi: a pointer must be a string, cdata, number or nil"));
}

// ---------------------------------------------------------------------------
// Element load/store
// ---------------------------------------------------------------------------

static Value elemLoad(Value owner, const CType *t, const uint8_t *p) {
    switch (t->ct) {
    case CT_STRUCT:
    case CT_UNION:
        // A reference, not a copy: nested writes (`s.p.x = v`) and aliases
        // must see the same storage.
        return newCdataRef(t, owner, (uint8_t *)p, CDREF_FIELD);
    case CT_ARRAY:
        // An array inside a struct or another array: index it through this
        // view, so a[i][j] and s.a[i] reach the owning storage.
        return newCdataRef(t, owner, (uint8_t *)p, CDREF_ARRAY);
    case CT_PTR: {
        void *ptr;
        memcpy(&ptr, p, PTR_BYTES);
        return newPtrCdataOf(t, ptr);
    }
    case CT_FN: {
#if LJ_HAS_FFI && !LJ_ARCH_WASM32
        void *code;
        memcpy(&code, p, PTR_BYTES);
        if (!code) return NIL;
        if (!t->sig) fail("ffi: a function type has no signature");
        return obj(newFFun(code, t->sig, t->nfields));
#else
        fail("ffi: function pointers are not available in this build");
        return NIL;
#endif
    }
    case CT_I64:
    case CT_U64: {
        Value v = newCdata(t);
        memcpy(((CData *)asObj(v))->data, p, 8);
        return v;
    }
    case CT_VOID:
        fail("ffi: cannot read a void field");
        return NIL;
    case CT_STR:
        fail("ffi: a str field is not a C object type");
        return NIL;
    case CT_BOOL:
        return boo(*(const uint8_t *)p != 0);
    default:
        // A cdata float field can hold any NaN payload; canonicalise it before
        // it becomes a Value.
        return numCanonical(scalarLoad(p, t->ct));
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

// Exact bits for an integer store: integer cdata keeps its payload (sign
// extended for signed narrow types), pointer cdata uses the address, floating
// cdata converts through the double conversion.
static uint64_t valueToBits(Value v) {
    if (isCdata(v)) {
        const CType *t = cdataType(v);
        if (t->ct == CT_STRUCT || t->ct == CT_UNION ||
            t->ct == CT_ARRAY || t->ct == CT_VOID)
            fail("ffi: a number expected for this field");
        return scalarLoadU64(cdataPtr(v), t->ct);
    }
    if (isNum(v)) return ffiNumToU64(asNum(v));
    return ffiNumToU64(toNum(v, "ffi: a number expected for this field"));
}

static void elemStore(const CType *t, uint8_t *p, Value v) {
    switch (t->ct) {
    case CT_STRUCT: {
        const uint8_t *src = cdataBytes(v, t);
        if (!src) fail("ffi: incompatible struct field assignment");
        memcpy(p, src, t->size);
        return;
    }
    case CT_UNION: {
        // A union field holds an aggregate: whole-value assignment copies as
        // many bytes as the union occupies.  Its own field writes go through
        // cdataSet, not this path.
        const uint8_t *src = cdataCopySource(v, t);
        if (!src) fail("ffi: incompatible union field assignment");
        memcpy(p, src, t->size);
        return;
    }
    case CT_ARRAY: {
        // Arrays are assignable as a whole when element type and count match;
        // element writes use cdataSet on the array reference instead.
        const uint8_t *src = cdataCopySource(v, t);
        if (!src) fail("ffi: incompatible array field assignment");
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
            uint64_t bits = valueToBits(v);
            void *code = (void *)(uintptr_t)bits;
            memcpy(p, &code, PTR_BYTES);
            return;
        }
        fail("ffi: a function-pointer cdata expected for this field");
        return;
    }
    case CT_I64:
    case CT_U64:
        scalarStoreU64(p, t->ct, valueToBits(v));
        return;
    case CT_VOID:
        fail("ffi: cannot write a void field");
        return;
    case CT_BOOL: {
        uint8_t b;
        if (isCdata(v)) b = scalarLoadU64(cdataPtr(v), cdataType(v)->ct) != 0;
        else if (isNum(v)) b = asNum(v) != 0;
        else b = !isFalsy(v);
        p[0] = b;
        return;
    }
    case CT_STR:
        fail("ffi: a str field is not a C object type");
        return;
    default:
        if (isCdata(v) && ctIsInt(cdataType(v)->ct))
            scalarStoreI64(p, t->ct, scalarLoadI64(cdataPtr(v), cdataType(v)->ct));
        else
            scalarStore(p, t->ct, valueAsDouble(v));
        return;
    }
}

// ---------------------------------------------------------------------------
// Field / element resolution
// ---------------------------------------------------------------------------

// Shared by structs and unions: interned names make this a pointer compare.
static const CType *structField(const CType *st, Value k, uint8_t *base, uint8_t **out) {
    if (!isKind(k, O_STR)) return NULL;
    Str *name = asObj(k);
    for (int i = 0; i < st->nfields; i++) {
        CField *f = &st->fields[i];
        if (f->name != name) continue;   // interned strings: pointer compare
        *out = base + f->offset;
        return f->type;
    }
    return NULL;
}

// A pointer/array index accepts a Lua number or an integer cdata.
static bool integerIndex(Value k, int64_t *out) {
    if (isNum(k)) {
        double d = asNum(k);
        // A NaN or an infinity is not an address, and no double outside the
        // int64 range may be turned into one either: ffiNumToI64 maps all of
        // them to INT64_MIN, so a pointer index would walk to a wild address.
        // Finite in-range indexes keep the historical truncation.
        if (!(d >= -9223372036854775808.0 && d < 9223372036854775808.0))
            return false;
        *out = (int64_t)d;
        return true;
    }
    if (isCdata(k)) {
        const CType *t = cdataType(k);
        if (t && ctIsInt(t->ct)) {
            *out = scalarLoadI64(cdataPtr(k), t->ct);
            return true;
        }
    }
    return false;
}

// An array index is a Lua number or an integer cdata.  Release builds do not
// check bounds: a C array has no runtime length, and its type carries only the
// fixed count.  A non-integral or non-numeric key is a loud error, never a
// silent zero.
static int64_t arrayIndex(Value k) {
    if (isNum(k)) {
        double d = asNum(k);
        int64_t i = ffiNumToI64(d);
        if ((double)i != d) fail("ffi: an array index must be an integer");
        return i;
    }
    if (isCdata(k)) {
        const CType *t = cdataType(k);
        if (t && ctIsInt(t->ct)) return scalarLoadI64(cdataPtr(k), t->ct);
    }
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

// The element type/address a numeric pointer index names.  Element size must
// be known; a generic ffi.ptr has base == NULL and no element type.
static const CType *pointerElement(const CType *pt, const uint8_t *payload,
                                   int64_t index, uint8_t **out) {
    const CType *base = pt->base;
    if (!base) return NULL;
    if (base->size == 0)
        fail("ffi: pointer arithmetic on a type with no size");
    void *ptr;
    memcpy(&ptr, payload, PTR_BYTES);
    *out = (uint8_t *)ptr + index * (int64_t)base->size;
    return base;
}

static const CType *cdataTarget(void *o, Value k, uint8_t **out, Value *owner) {
    CDataView view;
    if (!cdataView(o, &view)) return NULL;
    *owner = view.owner;
    if (view.ct->ct == CT_ARRAY)
        return arrayElement(view.ct, view.data, arrayIndex(k), out);
    if (view.ct->ct == CT_PTR) {
        int64_t index;
        if (integerIndex(k, &index))
            return pointerElement(view.ct, view.data, index, out);
        const CType *base = view.ct->base;
        if (base && (base->ct == CT_STRUCT || base->ct == CT_UNION) &&
            isKind(k, O_STR)) {
            void *ptr;
            memcpy(&ptr, view.data, PTR_BYTES);
            return structField(base, k, (uint8_t *)ptr, out);
        }
        return NULL;
    }
    if (view.ct->ct == CT_STRUCT || view.ct->ct == CT_UNION)
        return structField(view.ct, k, view.data, out);
    return NULL;
}

bool cdataGet(CData *c, Value k, Value *out) {
    GCHead *o = &c->gc;
    // Owned struct/union fields are the hottest cdata access.  Go straight to
    // the field table instead of materializing the generic CDataView.
    if (o->kind == O_CD && (c->ct->ct == CT_STRUCT || c->ct->ct == CT_UNION) &&
        isKind(k, O_STR)) {
        uint8_t *p;
        const CType *t = structField(c->ct, k, c->data, &p);
        if (!t) return false;
        *out = elemLoad(obj(c), t, p);
        return true;
    }
    uint8_t *p;
    Value owner;
    const CType *t = cdataTarget(c, k, &p, &owner);
    if (!t) return false;
    *out = elemLoad(owner, t, p);
    return true;
}

bool cdataSet(CData *c, Value k, Value v) {
    GCHead *o = &c->gc;
    if (o->kind == O_CD && (c->ct->ct == CT_STRUCT || c->ct->ct == CT_UNION) &&
        isKind(k, O_STR)) {
        uint8_t *p;
        const CType *t = structField(c->ct, k, c->data, &p);
        if (!t) return false;
        elemStore(t, p, v);
        return true;
    }
    uint8_t *p;
    Value owner;
    const CType *t = cdataTarget(c, k, &p, &owner);
    if (!t) return false;
    if (o->kind == O_CDV && (((CDataRef *)c)->flags & CDREF_READONLY))
        fail("ffi: attempt to write a read-only reference");
    elemStore(t, p, v);
    return true;
}

// ---------------------------------------------------------------------------
// Construction / casts
// ---------------------------------------------------------------------------

// The builtin ctype for an F_*/CT_* scalar, by kind rather than table index.
// Builtins are immortal statics, so the lookup is cached once: newScalarCdata
// is on every exact integer arithmetic/boxing path.
static const CType *builtinCache[32];
static bool builtinCacheInit;
static const CType *builtinType(int ct) {
    if ((unsigned)ct >= sizeof builtinCache / sizeof builtinCache[0]) return NULL;
    if (!builtinCacheInit) {
        ctInitBuiltins();
        int n = ctBuiltinCount();
        for (int i = 0; i < n; i++) {
            const CType *t = ctBuiltin(i);
            if ((unsigned)t->ct < sizeof builtinCache / sizeof builtinCache[0])
                builtinCache[t->ct] = t;
        }
        builtinCacheInit = true;
    }
    return builtinCache[ct];
}

Value newScalarCdata(int ct, uint64_t bits) {
    const CType *t = builtinType(ct);
    if (!t) fail("ffi: no builtin type for this scalar");
    Value v = newCdata(t);
    scalarStoreU64(((CData *)asObj(v))->data, ct, bits);
    return v;
}

// Scalar cdata is immutable, and ffi.gc rejects numeric scalars (as the
// reference implementation does), so a bounded direct-mapped cache can serve
// repeated foreign returns without allocating.  This is the interim fast path
// until raw K_I64/K_U64 values can be materialized without a cdata object; it
// changes only object identity, which the reference implementation documents
// as unsuitable for cdata.
#define SCALAR_CACHE_SIZE 512u
typedef struct {
    uint64_t bits;
    int ct;
    Value v;
} ScalarCacheEntry;
static ScalarCacheEntry scalarCache[SCALAR_CACHE_SIZE];
static bool scalarCacheInit;

static void scalarCacheMark(void) {
    for (size_t i = 0; i < SCALAR_CACHE_SIZE; i++)
        if (scalarCache[i].v) gcMarkValue(scalarCache[i].v);
}

Value newScalarCdataCached(int ct, uint64_t bits) {
    if (ct != CT_I64 && ct != CT_U64) return newScalarCdata(ct, bits);
    if (!scalarCacheInit) {
        scalarCacheInit = true;
        gcAtMark(scalarCacheMark);
    }
    uint64_t h = bits ^ (bits >> 32) ^ ((uint64_t)ct * 0x9E3779B97F4A7C15ULL);
    ScalarCacheEntry *e = &scalarCache[(size_t)(h & (SCALAR_CACHE_SIZE - 1))];
    if (e->v && e->ct == ct && e->bits == bits) return e->v;
    Value v = newScalarCdata(ct, bits);
    e->bits = bits;
    e->ct = ct;
    e->v = v;
    return v;
}

Value newPtrCdataOf(const CType *ct, void *p) {
    Value v = newCdata(ct);
    memcpy(((CData *)asObj(v))->data, &p, PTR_BYTES);
    return v;
}

void cdataInit(CData *c, Value v) {
    const CType *t = c->ct;
    int ct = t->ct;
    if (ct == CT_PTR) {
        // ffi.u64 is also used to carry raw pointers; preserve its bits rather
        // than round-tripping the address through a double.
        if (isCdata(v)) {
            const CType *s = cdataType(v);
            if (s->ct == CT_U64 || s->ct == CT_I64 || s->ct == CT_PTR || s->ct == CT_FN) {
                memcpy(c->data, cdataPtr(v), PTR_BYTES);
                return;
            }
        }
        void *p = valueToPtr(v);
        memcpy(c->data, &p, PTR_BYTES);
        return;
    }
    if (ct == CT_F32 || ct == CT_F64) {
        scalarStore(c->data, ct, valueAsDouble(v));
        return;
    }
    if (ctIsInt(ct)) {
        // Integer strings are parsed exactly; routing them through toNum
        // would lose every bit above 2^53.
        if (isKind(v, O_STR)) {
            Str *s = asObj(v);
            char *end;
            if (ctIsUnsigned(ct)) {
                uint64_t u = strtoull(s->data, &end, 0);
                if (end == s->data || *end != 0) fail("ffi: a number expected");
                scalarStoreU64(c->data, ct, u);
            } else {
                int64_t i = strtoll(s->data, &end, 0);
                if (end == s->data || *end != 0) fail("ffi: a number expected");
                scalarStoreI64(c->data, ct, i);
            }
            return;
        }
        scalarStoreU64(c->data, ct, valueToBits(v));
        return;
    }
    if (ct == CT_BOOL) {
        c->data[0] = isFalsy(v) ? 0 : 1;
        return;
    }
    if (ct == CT_ARRAY || ct == CT_UNION) {
        const uint8_t *src = cdataCopySource(v, t);
        if (!src) fail("ffi: incompatible aggregate assignment");
        memcpy(c->data, src, t->size);
        return;
    }
    if (ct == CT_STRUCT)
        fail("ffi: cannot convert this cdata to a struct");
    fail("ffi: a number expected");
}

// ---------------------------------------------------------------------------
// Exact integer conversions
// ---------------------------------------------------------------------------

int64_t cdataToI64(Value v, const char *what) {
    if (isKind(v, O_CD)) {
        CData *c = asObj(v);
        if (c->ct->ct == CT_STRUCT || c->ct->ct == CT_UNION ||
            c->ct->ct == CT_ARRAY || c->ct->ct == CT_VOID) fail(what);
        return scalarLoadI64(c->data, c->ct->ct);
    }
    if (isCdata(v)) {
        const CType *t = cdataType(v);
        if (t->ct == CT_STRUCT || t->ct == CT_UNION ||
            t->ct == CT_ARRAY || t->ct == CT_VOID) fail(what);
        return scalarLoadI64(cdataPtr(v), t->ct);
    }
    if (isNum(v)) return ffiNumToI64(asNum(v));
    double d;
    if (coerce(v, &d)) return ffiNumToI64(d);
    fail(what);
    return 0;
}

uint64_t cdataToU64(Value v, const char *what) {
    if (isKind(v, O_CD)) {
        CData *c = asObj(v);
        if (c->ct->ct == CT_STRUCT || c->ct->ct == CT_UNION ||
            c->ct->ct == CT_ARRAY || c->ct->ct == CT_VOID) fail(what);
        return scalarLoadU64(c->data, c->ct->ct);
    }
    if (isCdata(v)) {
        const CType *t = cdataType(v);
        if (t->ct == CT_STRUCT || t->ct == CT_UNION ||
            t->ct == CT_ARRAY || t->ct == CT_VOID) fail(what);
        return scalarLoadU64(cdataPtr(v), t->ct);
    }
    if (isNum(v)) return ffiNumToU64(asNum(v));
    double d;
    if (coerce(v, &d)) return ffiNumToU64(d);
    fail(what);
    return 0;
}

// ---------------------------------------------------------------------------
// Comparison
// ---------------------------------------------------------------------------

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
    bool xc = isCdata(x), yc = isCdata(y);
    if (!xc && !yc) return -1;

    if ((xc && cdataIsPtr(x)) || (yc && cdataIsPtr(y))) {
        if (mode != CDATA_CMP_EQ) {
            if (xc && yc && cdataIsPtr(x) && cdataIsPtr(y)) {
                uintptr_t a = pointerAddress(x), b = pointerAddress(y);
                return mode == CDATA_CMP_LT ? a < b : a <= b;
            }
            return -1;   // pointer vs number/string/nil: error or metamethod
        }
        if (isNil(x) || isNil(y)) {
            Value p = isNil(x) ? y : x;
            return cdataIsPtr(p) && pointerAddress(p) == 0;
        }
        if (xc && yc && cdataIsPtr(x) && cdataIsPtr(y))
            return pointerAddress(x) == pointerAddress(y);
        return 0;   // a pointer is never equal to a number, string or aggregate
    }

    // Two references name the same object when their addresses match.
    if (mode == CDATA_CMP_EQ && isKind(x, O_CDV) && isKind(y, O_CDV)) {
        CDataRef *rx = asObj(x), *ry = asObj(y);
        return rx->ct == ry->ct && rx->ptr == ry->ptr;
    }

    bool xi = xc && cdataIsInt(x), yi = yc && cdataIsInt(y);
    if (!xi && !yi) return -1;   // floats and aggregates keep the old paths

    // Any other cdata kind is non-numeric for comparison purposes.  Equality
    // never raises: a cdata integer is simply unequal to a non-number.
    const CType *xt = xc ? cdataType(x) : NULL;
    const CType *yt = yc ? cdataType(y) : NULL;
    bool xnum = xc ? xi : isNum(x);
    bool ynum = yc ? yi : isNum(y);
    if (!xnum || !ynum) return mode == CDATA_CMP_EQ ? 0 : -1;

    bool uns = cdataIsUnsigned(x) || cdataIsUnsigned(y);
    uint64_t ux, uy;
    if (xc) ux = scalarLoadU64(cdataPtr(x), xt->ct);
    else ux = uns ? ffiNumToU64(asNum(x)) : (uint64_t)ffiNumToI64(asNum(x));
    if (yc) uy = scalarLoadU64(cdataPtr(y), yt->ct);
    else uy = uns ? ffiNumToU64(asNum(y)) : (uint64_t)ffiNumToI64(asNum(y));

    if (mode == CDATA_CMP_EQ) return ux == uy;
    if (uns) return mode == CDATA_CMP_LT ? ux < uy : ux <= uy;
    return mode == CDATA_CMP_LT ? (int64_t)ux < (int64_t)uy
                                : (int64_t)ux <= (int64_t)uy;
}

// ---------------------------------------------------------------------------
// Arithmetic and bitwise operations
// ---------------------------------------------------------------------------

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
    case ARITH_ADD + 2: r = a * b; break;              // MUL
    case ARITH_ADD + 3:                                 // DIV: C truncation
        if (uns) r = b ? a / b : I64_MIN_BITS;
        else r = (b && !(sa == INT64_MIN && sb == -1)) ? (uint64_t)(sa / sb)
                                                       : I64_MIN_BITS;
        break;
    case ARITH_ADD + 4: {                               // IDIV: floor division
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
    case ARITH_ADD + 5:                                 // MOD: C remainder
        if (!b) r = I64_MIN_BITS;
        else if (uns) r = a % b;
        else if (sa == INT64_MIN && sb == -1) r = 0;
        else r = (uint64_t)(sa % sb);
        break;
    case ARITH_ADD + 6:                                 // POW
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
    default:
        fail("ffi: unsupported integer arithmetic operation");
        return NIL;
    }
    return newScalarCdata(uns ? CT_U64 : CT_I64, r);
}

// The pointer payload/type of a cdata pointer value, including a reference
// whose type is a pointer.  Returns false for non-pointer values.
static bool pointerInfo(Value v, const CType **ct, uintptr_t *addr) {
    const CType *t = cdataType(v);
    if (!t || t->ct != CT_PTR) return false;
    *ct = t;
    *addr = pointerAddress(v);
    return true;
}

// Generic ffi.ptr has no base type and defines byte elements (the low-level
// API's documented extension).  A real `void *` or function pointer has no
// element size and is an error.
static int64_t pointerScale(const CType *ct) {
    const CType *base = ct->base;
    if (!base) return 1;
    if (base->ct == CT_VOID || base->ct == CT_FN || base->size == 0)
        fail("ffi: pointer arithmetic on a type with no size");
    return (int64_t)base->size;
}

static const CType *cdataResultType(Value x, Value y);

static bool integerOffset(Value v, int64_t *out) {
    if (isNum(v)) {
        *out = ffiNumToI64(asNum(v));
        return true;
    }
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
        // Pointer difference is an element count, never a byte count, for a
        // typed pointer.  The generic ffi.ptr keeps its byte semantics.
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
            int64_t scale = pointerScale(pct);
            int64_t delta = off * scale;
            if (op == ARITH_SUB) delta = -delta;
            raw += (uintptr_t)delta;
            return newPtrCdataOf(pct, (void *)raw);
        }
        if (xp && yp) fail("ffi: cannot add two pointers");
    }
    if (xp || yp) fail("ffi: invalid arithmetic on a pointer");

    // Sticky 64-bit integer cdata arithmetic.  A float cdata operand keeps the
    // existing double path (its result is a float cdata).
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

// The type of a float-cdata arithmetic result, preserved from the old
// behaviour: the higher-ranked operand type (floats outrank ints, then size).
static const CType *cdataResultType(Value x, Value y) {
    const CType *tx = cdataType(x), *ty = cdataType(y);
    if (!tx) return ty;
    if (!ty) return tx;
    int rx = (tx->ct <= CT_F64 ? 100 : 0) + (int)tx->size;
    int ry = (ty->ct <= CT_F64 ? 100 : 0) + (int)ty->size;
    return rx >= ry ? tx : ty;
}

// See cdata.h.  Both paths share the field lookup (cdataSet) so a record and
// a table initializer can never disagree about which fields exist or how a
// value converts.
Value newRecord(Value fn, const Value *vals, int stride, int n, const Value *names) {
    if (isKind(fn, O_CT) && ((CType *)asObj(fn))->ct == CT_STRUCT) {
        Value v = newCdata(asObj(fn));
        CData *c = asObj(v);
        for (int i = 0; i < n; i++) {
            if (!cdataSet(c, names[i], vals[i * stride]))
                fail("ffi: unknown struct field in constructor");
        }
        return v;
    }
    Table *t = newTablePrealloc(0, (uint32_t)(n > 0 ? n : 1));
    for (int i = 0; i < n; i++) tabSet(t, names[i], vals[i * stride]);
    return obj(t);
}
