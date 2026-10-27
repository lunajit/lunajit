// lj — the ffi natives: library/function binding, ctype construction, and raw
// memory helpers.

#include <stdlib.h>
#include <string.h>

#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "ffi.h"
#include "gc.h"
#include "natives.h"
#include "natives_internal.h"
#include "platform.h"
#include "strings.h"
#include "tables.h"

static int nativeFfiBind(Value *args, int nargs, Value *ret);

// ffi.lib(name?, defs?): opens a library and returns a table of bound functions.
NAT_PUB(nativeFfiLib) {
    Value name = ARG(0);
    int handle = ffiOpen(isNil(name) ? NULL : checkStr(name, "ffi.lib expects a library name")->data);

    Table *lib = newTable();
    Value key = str("__h");
    tabSet(lib, key, num(handle));
    key = str("bind");
    tabSet(lib, key, obj(newNative(nativeFfiBind)));

    Value defs = ARG(1);
    if (!isNil(defs)) {
        Table *defsTable = checkTab(defs, "ffi.lib defs must be a table");
        for (uint32_t i = 0; i < defsTable->cap; i++) {
            Slot slot = defsTable->slots[i];
            if (isKind(slot.key, O_STR) && (isKind(slot.val, O_TAB) || isKind(slot.val, O_CT)))
                ffiDefInto(ffiHandles[handle], lib, slot.key, slot.val);
        }
    }
    RET(0, obj(lib));
    return 1;
}

NAT(nativeFfiBind) {
    (void)nargs;
    Table *lib = checkTab(ARG(0), "bind must be called as lib:bind(name, args, ret)");
    Value handleValue = tabGet(lib, str("__h"));
    if (!isNum(handleValue)) fail("ffi: bind on something that is not an ffi library");
    Str *name = checkStr(ARG(1), "ffi: bind expects a function name");
    Table *argTypes = isNil(ARG(2)) ? NULL : checkTab(ARG(2), "ffi: bind args must be a table");
    Value fn = ffiBind(ffiHandles[(int)asNum(handleValue)], name->data, argTypes, ARG(3));
    tabSet(lib, ARG(1), fn);
    RET(0, fn);
    return 1;
}

// ffi.fn(args, ret?): a function-pointer type.  Calling it with a code pointer
// returns a callable function, which is how JIT-compiled code becomes callable.
NAT_PUB(nativeFfiFn) {
    Table *argTypes = isNil(ARG(0)) ? NULL : checkTab(ARG(0), "ffi.fn args must be a table");
    int nparams = argTypes ? (int)tabLen(argTypes) : 0;
    if (nparams > 255) fail("ffi.fn: too many arguments");
    CType *ctype = gcAllocZeroed(sizeof(CType), O_CT);
    ctype->ct = CT_FN;
    ctype->nfields = (uint16_t)nparams;
    ctype->size = sizeof(void *);   // a wasm function pointer is a table index
    ctype->align = sizeof(void *);
    ctype->fields = NULL;
    ctype->base = NULL;
    ctype->sig = malloc((size_t)nparams + 1);
    if (!ctype->sig) fail("out of memory");
    sigFromTable(ARG(1), argTypes, ctype->sig);
    RET(0, obj(ctype));
    return 1;
}

// Collects the {name, type} list shared by ffi.struct and ffi.union.  `fn` is
// the Lua-visible constructor name, used only in error messages.
static void aggregateFields(Table *spec, const char *fn, CField *fields,
                            int *count) {
    char msg[128];
    int len = (int)tabLen(spec);
    for (int i = 1; i <= len; i++) {
        snprintf(msg, sizeof msg, "%s: entries must be {name, type} tables", fn);
        Table *entry = checkTab(tabGet(spec, num(i)), msg);
        snprintf(msg, sizeof msg, "%s: a field name must be a string", fn);
        Str *name = checkStr(tabGet(entry, num(1)), msg);
        if (*count == 64) {
            snprintf(msg, sizeof msg, "%s: too many fields", fn);
            fail(msg);
        }
        fields[*count].name = name;
        fields[*count].type = ctypeOf(tabGet(entry, num(2)));
        fields[*count].offset = 0;
        (*count)++;
    }
}

// ffi.struct(spec): a struct ctype, from a list of {name, type} tables.
// ffi.union(spec): the same input, with every field at offset 0.
static Value newAggregate(Value specValue, int kind) {
    ctInitBuiltins();
    const char *fn = kind == CT_UNION ? "ffi.union" : "ffi.struct";
    char msg[128];
    snprintf(msg, sizeof msg, "%s expects a list of {name, type} tables", fn);
    Table *spec = checkTab(specValue, msg);

    CField fields[64];
    int nfields = 0;
    aggregateFields(spec, fn, fields, &nfields);

    uint32_t align = 1, size = 0;
    if (kind == CT_UNION) {
        // Every member starts at 0; the union is as large as its largest
        // member and as aligned as its most-aligned member.
        for (int i = 0; i < nfields; i++) {
            fields[i].offset = 0;
            if (fields[i].type->size > size) size = fields[i].type->size;
            if (fields[i].type->align > align) align = fields[i].type->align;
        }
    } else {
        // C layout rules: each field aligned to its type, the struct to the max.
        uint32_t offset = 0;
        for (int i = 0; i < nfields; i++) {
            uint32_t fieldAlign = fields[i].type->align;
            offset = (offset + fieldAlign - 1) & ~(fieldAlign - 1);
            fields[i].offset = offset;
            offset += fields[i].type->size;
            if (fieldAlign > align) align = fieldAlign;
        }
        size = offset;
    }
    size = (size + align - 1) & ~(align - 1);

    CType *type = gcAllocZeroed(sizeof(CType), O_CT);
    type->ct = (uint8_t)kind;
    type->nfields = (uint16_t)nfields;
    type->align = align;
    type->size = size;
    type->base = NULL;
    type->sig = NULL;
    type->n = 0;
    type->fields = malloc((size_t)(nfields ? nfields : 1) * sizeof(CField));
    if (!type->fields) fail("out of memory");
    memcpy(type->fields, fields, (size_t)nfields * sizeof(CField));
    return obj(type);
}

NAT_PUB(nativeFfiStruct) {
    RET(0, newAggregate(ARG(0), CT_STRUCT));
    return 1;
}

NAT_PUB(nativeFfiUnion) {
    RET(0, newAggregate(ARG(0), CT_UNION));
    return 1;
}

// ffi.arraytype(base, n): a fixed T[n] ctype.  The count lives in the type, so
// no cdata array carries a runtime length field.  VLA forms are rejected.
NAT_PUB(nativeFfiArrayType) {
    (void)nargs;
    const CType *base = ctypeOf(ARG(0));
    if (base->ct == CT_VOID || base->ct == CT_FN || base->ct == CT_STR)
        fail("ffi.arraytype: an array element type must be a C object type");
    if (base->size == 0)
        fail("ffi.arraytype: an array element type must have a size");

    Value count = ARG(1);
    uint32_t n;
    if (isNil(count)) {
        fail("ffi.arraytype expects an element count");   // no VLA in this slice
    } else if (isNum(count)) {
        double d = asNum(count);
        if (d != d) fail("ffi.arraytype expects an integer element count");
        if (d < 0) fail("ffi.arraytype: a negative element count");
        if (d > 4294967295.0) fail("ffi.arraytype: array is too large");
        n = (uint32_t)d;
        if ((double)n != d) fail("ffi.arraytype expects an integer element count");
    } else if (isCdata(count)) {
        const CType *t = cdataType(count);
        if (!t || !ctIsInt(t->ct))
            fail("ffi.arraytype expects an element count");
        if (ctIsUnsigned(t->ct)) {
            uint64_t u = scalarLoadU64(cdataPtr(count), t->ct);
            if (u > UINT32_MAX) fail("ffi.arraytype: array is too large");
            n = (uint32_t)u;
        } else {
            int64_t i = scalarLoadI64(cdataPtr(count), t->ct);
            if (i < 0) fail("ffi.arraytype: a negative element count");
            if ((uint64_t)i > UINT32_MAX) fail("ffi.arraytype: array is too large");
            n = (uint32_t)i;
        }
    } else {
        fail("ffi.arraytype expects an element count");
    }
    if (base->size && n > UINT32_MAX / base->size)
        fail("ffi.arraytype: array is too large");

    CType *type = gcAllocZeroed(sizeof(CType), O_CT);
    type->ct = CT_ARRAY;
    type->nfields = 0;
    type->size = (uint32_t)(n * base->size);
    type->align = base->align;
    type->base = base;
    type->sig = NULL;
    type->fields = NULL;
    type->n = n;
    RET(0, obj(type));
    return 1;
}

// One array initializer entry: `oneBased` is the Lua table key (1-based, the
// LuaJIT sequence form) and element `oneBased - 1` receives the value.  The
// element write itself uses cdataSet, so scalar conversions and aggregate
// write-through stay in one place.
static void initArrayEntry(CData *c, uint32_t oneBased, Value v) {
    if (oneBased < 1) fail("ffi: an array initializer index must be a positive integer");
    if (oneBased > c->ct->n) fail("ffi: too many array initializers");
    if (!cdataSet(c, num((double)(oneBased - 1)), v))
        fail("ffi: incompatible array element initializer");
}

// A table initializer fills a[0] from t[1], a[1] from t[2], ...; missing
// entries stay zero and excess entries are errors, as in LuaJIT.  Dense
// elements live in the table's array part; a sparse numeric key can sit in the
// hash part, so both are walked.  Non-numeric keys are not initializers.
static void initArrayFromTable(CData *c, Table *t) {
    for (uint32_t i = 0; i < t->alen; i++) {
        Value v = t->arr[i];
        if (!isNil(v)) initArrayEntry(c, i + 1, v);
    }
    for (uint32_t s = 0; s < t->cap; s++) {
        Value k = t->slots[s].key, v = t->slots[s].val;
        if (isNil(k) || isNil(v) || !isNum(k)) continue;
        double d = asNum(k);
        if (d != d || d < 1 || d > 4294967295.0 || (double)(uint32_t)d != d)
            fail("ffi: an array initializer index must be a positive integer");
        initArrayEntry(c, (uint32_t)d, v);
    }
}

// A union table initializer names one field, like a struct's; a positional
// entry has no field to name and is an error rather than a dropped write.
static void initUnionFromTable(CData *c, Table *t) {
    for (uint32_t i = 0; i < t->alen; i++)
        if (!isNil(t->arr[i])) fail("ffi: unknown union field in constructor");
    for (uint32_t s = 0; s < t->cap; s++) {
        Value k = t->slots[s].key, v = t->slots[s].val;
        if (isNil(k) || isNil(v)) continue;
        if (!cdataSet(c, k, v)) fail("ffi: unknown union field in constructor");
    }
}

// The __call behind every ctype.
NAT_PUB(nativeNewCdata) {
    if (!isKind(ARG(0), O_CT)) fail("attempt to call a non-ctype value");
    const CType *ctype = asObj(ARG(0));
    Value init = ARG(1);
    if (ctype->ct == CT_VOID || ctype->ct == CT_STR || ctype->ct == CT_BOOL)
        fail("ffi: this type is only valid in function signatures");
    if (ctype->ct == CT_FN) {
#if LJ_ARCH_WASM32
        // A wasm function pointer is a table index, not an address a call can
        // be dispatched through; the F_FN/table-index path is the follow-up
        // work in PLAN.md §6.2.  Fail at the bind site instead of treating the
        // index as a registry entry.
        (void)init;
        fail("ffi: calling a function pointer is not available on wasm");
#else
        void *code = valueToPtr(init);
        if (!code) fail("ffi: a function type expects a code pointer");
        FFun *fn = newFFun(code, ctype->sig, ctype->nfields);
        RET(0, obj(fn));
        return 1;
#endif
    }
    if (ctype->ct == CT_PTR) {
        if (nargs == 1) { RET(0, ARG(0)); return 1; }   // ffi.ptr() is ffi.ptr
        if (isKind(init, O_CT)) {
            // ffi.ptr(ffi.u8) is a pointer to u8.
            CType *refined = gcAllocZeroed(sizeof(CType), O_CT);
            refined->ct = CT_PTR;
            refined->size = sizeof(void *);
            refined->align = sizeof(void *);
            refined->fields = NULL;
            refined->sig = NULL;
            refined->base = ctypeOf(init);
            RET(0, obj(refined));
            return 1;
        }
    }
    Value cdataValue = newCdata(ctype);
    CData *cdata = asObj(cdataValue);
    if (ctype->ct == CT_STRUCT) {
        if (isNil(init)) { RET(0, cdataValue); return 1; }
        const uint8_t *src = cdataBytes(init, ctype);
        if (src) {
            memcpy(cdata->data, src, ctype->size);
            RET(0, cdataValue);
            return 1;
        }
        Table *fields = checkTab(init, "a struct constructor expects a table or cdata");
        for (uint32_t i = 0; i < fields->alen; i++) {
            if (isNil(fields->arr[i])) continue;
            if (!cdataSet(cdata, num(i + 1), fields->arr[i]))
                fail("ffi: unknown struct field in constructor");
        }
        for (uint32_t i = 0; i < fields->cap; i++) {
            if (isNil(fields->slots[i].key) || isNil(fields->slots[i].val)) continue;
            if (!cdataSet(cdata, fields->slots[i].key, fields->slots[i].val))
                fail("ffi: unknown struct field in constructor");
        }
        RET(0, cdataValue);
        return 1;
    }
    if (ctype->ct == CT_ARRAY) {
        // The payload is already zeroed; the initializer only fills elements.
        if (isNil(init)) { RET(0, cdataValue); return 1; }
        if (isKind(init, O_STR)) {
            const CType *base = ctype->base;
            if (base->ct != CT_I8 && base->ct != CT_U8)
                fail("ffi: only a byte array can be initialized from a string");
            Str *s = asObj(init);
            uint32_t n = s->len < ctype->n ? s->len : ctype->n;
            if (n) memcpy(cdata->data, s->data, n);
            RET(0, cdataValue);
            return 1;
        }
        const uint8_t *src = cdataCopySource(init, ctype);
        if (src) {
            memcpy(cdata->data, src, ctype->size);
            RET(0, cdataValue);
            return 1;
        }
        if (isKind(init, O_TAB)) {
            initArrayFromTable(cdata, asObj(init));
            RET(0, cdataValue);
            return 1;
        }
        fail("ffi: an array constructor expects a table, string or cdata");
    }
    if (ctype->ct == CT_UNION) {
        if (isNil(init)) { RET(0, cdataValue); return 1; }
        const uint8_t *src = cdataCopySource(init, ctype);
        if (src) {
            memcpy(cdata->data, src, ctype->size);
            RET(0, cdataValue);
            return 1;
        }
        Table *fields = checkTab(init, "ffi: a union constructor expects a table or cdata");
        initUnionFromTable(cdata, fields);
        RET(0, cdataValue);
        return 1;
    }
    if (!isNil(init)) cdataInit(cdata, init);
    RET(0, cdataValue);
    return 1;
}

// ffi.gc(cdata, finalizer or nil): arms or disarms a finalizer, which runs
// deferred and receives the cdata.
NAT_PUB(nativeFfiGc) {
    if (!isKind(ARG(0), O_CD)) fail("ffi.gc expects a cdata");
    CData *cdata = asObj(ARG(0));
    // LuaJIT only allows finalizers on pointer/aggregate/function-pointer
    // cdata.  In particular, numeric scalars are immutable and shared by the
    // scalar-return cache, so a finalizer there would be wrong.
    if (cdata->ct->ct != CT_PTR && cdata->ct->ct != CT_STRUCT &&
        cdata->ct->ct != CT_UNION && cdata->ct->ct != CT_ARRAY &&
        cdata->ct->ct != CT_FN)
        fail("ffi.gc: invalid C type");
    Value fin = ARG(1);
    if (!isNil(fin) && !isKind(fin, O_CLO) && !isKind(fin, O_NAT) && !isKind(fin, O_FFN))
        fail("ffi.gc: the finalizer must be a function or nil");
    gcSet(&cdata->fin, fin);
    RET(0, ARG(0));
    return 1;
}

// Byte lengths from Lua are exact integers in [0, MAX_FFI_LENGTH].  A plain
// cast of a negative, NaN or fractional double to size_t/uint32_t is
// undefined or implementation-defined and can turn -1 into SIZE_MAX; fail
// closed before the conversion.  2^31-1 keeps the length exactly representable
// and inside ffi.string's uint32_t result size on every target.
#define MAX_FFI_LENGTH ((double)0x7fffffffu)

static size_t lengthArg(Value v, const char *what) {
    // The plain-number case is the hot path for ffi.copy/ffi.fill: avoid the
    // generic coercion dispatch unless the value actually needs it.
    double d = isNum(v) ? asNum(v) : toNum(v, what);
    if (!(d >= 0 && d <= MAX_FFI_LENGTH) || (double)(uint32_t)d != d) fail(what);
    return (size_t)d;
}

// The byte for ffi.fill's memset: converting NaN, infinity or an out-of-int
// double is undefined, so reject those and keep the historical truncation of
// representable values.
static int byteArg(Value v, const char *what) {
    double d = isNum(v) ? asNum(v) : toNum(v, what);
    if (!(d >= -2147483648.0 && d <= 2147483647.0)) fail(what);
    return (int)d;
}

// ffi.copy(dst, src, len): a raw memcpy through pointers.
NAT_PUB(nativeFfiCopy) {
    void *dst = valueToPtr(ARG(0));
    void *src = valueToPtr(ARG(1));
    size_t len = lengthArg(ARG(2), "ffi.copy expects a length");
    if (!dst || !src) fail("ffi.copy cannot use a null pointer");
    memcpy(dst, src, len);
    RET(0, ARG(0));
    return 1;
}

// ffi.fill(dst, len, byte?): a raw memset through a pointer.
NAT_PUB(nativeFfiFill) {
    void *dst = valueToPtr(ARG(0));
    size_t len = lengthArg(ARG(1), "ffi.fill expects a length");
    int byte = isNil(ARG(2)) ? 0 : byteArg(ARG(2), "ffi.fill expects a byte");
    if (!dst) fail("ffi.fill cannot use a null pointer");
    memset(dst, byte, len);
    RET(0, ARG(0));
    return 1;
}

// ffi.addr(x): the address of a heap object as a pointer cdata.  The JIT reads
// bound foreign functions through it.
NAT_PUB(nativeFfiAddr) {
    if (!isObj(ARG(0))) fail("ffi.addr expects an object");
    RET(0, newPtrCdata(asObj(ARG(0))));
    return 1;
}

NAT_PUB(nativeFfiSizeof) {
    (void)nargs;
    Value v = ARG(0);
    if (isKind(v, O_CT)) { RET(0, num(((CType *)asObj(v))->size)); return 1; }
    const CType *t = cdataType(v);
    if (t) { RET(0, num(t->size)); return 1; }
    fail("ffi.sizeof expects a ctype or cdata");
    return 0;
}

#if LJ_FFI_COMPAT
// ffi._ctypeof(v): the VM CType behind a ctype, cdata, cdata reference or
// bound foreign function.  A bound function's signature bytes are the only
// description it carries, so the compat front-end gets a fresh CT_FN ctype
// (the low-level + side buffer is owned and freed by the collector).
NAT_PUB(nativeFfiCTypeof) {
    Value v = ARG(0);
    if (isKind(v, O_CT)) { RET(0, v); return 1; }
    const CType *t = cdataType(v);
    if (t) { RET(0, obj((void *)t)); return 1; }
    if (isKind(v, O_FFN)) {
        FFun *f = asObj(v);
        uint8_t retType = f->ret;
        uint16_t nparams = f->nargs;
        CType *ct = gcAllocZeroed(sizeof(CType), O_CT);
        ct->ct = CT_FN;
        ct->nfields = nparams;
        ct->size = sizeof(void *);
        ct->align = sizeof(void *);
        ct->fields = NULL;
        ct->base = NULL;
        ct->n = 0;
        ct->sig = malloc((size_t)nparams + 1);
        if (!ct->sig) fail("out of memory");
        ct->sig[0] = retType;
        if (nparams) memcpy(ct->sig + 1, f->args, nparams);
        RET(0, obj(ct));
        return 1;
    }
    fail("ffi._ctypeof expects a ctype, cdata or bound function");
    return 0;
}

// ffi._ctypeinfo(ct): a Lua table view of a ctype.  `kind` is the CT_* number
// from vm/value.h, `base` a ctype or nil, `n` the fixed array count, and
// `nfields` the struct/union field or function-argument count.
NAT_PUB(nativeFfiCTypeInfo) {
    const CType *t = ctypeOf(ARG(0));
    uint8_t kind = t->ct;
    double size = t->size, align = t->align, n = t->n, nfields = t->nfields;
    const CType *base = t->base;
    Table *out = newTable();
    tabSet(out, str("kind"), num(kind));
    tabSet(out, str("size"), num(size));
    tabSet(out, str("align"), num(align));
    tabSet(out, str("base"), base ? obj((void *)base) : NIL);
    tabSet(out, str("n"), num(n));
    tabSet(out, str("nfields"), num(nfields));
    RET(0, obj(out));
    return 1;
}

// ffi._fieldoffset(ct, name): a struct/union field's byte offset, or nil when
// the field does not exist.  Field-name strings are interned, so identity is
// the lookup.
NAT_PUB(nativeFfiFieldOffset) {
    const CType *t = ctypeOf(ARG(0));
    if (t->ct != CT_STRUCT && t->ct != CT_UNION)
        fail("ffi._fieldoffset expects a struct or union ctype");
    Str *name = checkStr(ARG(1), "ffi._fieldoffset expects a field name");
    for (uint16_t i = 0; i < t->nfields; i++) {
        if (t->fields[i].name == name) {
            RET(0, num(t->fields[i].offset));
            return 1;
        }
    }
    RET(0, NIL);
    return 1;
}
#endif

// ffi.string(ptr, len?): raw memory as an lj string; without len, up to the
// first NUL.
NAT_PUB(nativeFfiString) {
    Value v = ARG(0);
    if (isKind(v, O_STR)) { RET(0, v); return 1; }
    const char *p = valueToPtr(v);
    if (!p) { RET(0, NIL); return 1; }
    uint32_t len = isNil(ARG(1))
        ? (uint32_t)strlen(p)
        : (uint32_t)lengthArg(ARG(1), "ffi.string expects a length");
    RET(0, newStr(p, len));
    return 1;
}
