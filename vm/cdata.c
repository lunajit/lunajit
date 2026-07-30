#include <stdio.h>
#include <string.h>

#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "strings.h"

static const struct { const char *name; uint8_t ct; uint32_t size, align; } CT_DEFS[] = {
    { "f32", CT_F32, 4, 4 }, { "f64", CT_F64, 8, 8 },
    { "i8",  CT_I8,  1, 1 }, { "u8",  CT_U8,  1, 1 },
    { "i16", CT_I16, 2, 2 }, { "u16", CT_U16, 2, 2 },
    { "i32", CT_I32, 4, 4 }, { "u32", CT_U32, 4, 4 },
    { "i64", CT_I64, 8, 8 }, { "u64", CT_U64, 8, 8 },
    { "ptr", CT_PTR, 8, 8 }, { "void", CT_VOID, 0, 1 },
    // Signature-only types: valid in ffi.fn, not constructible.
    { "str", CT_STR, 8, 8 }, { "bool", CT_BOOL, 1, 1 },
};
#define NCT ((int)(sizeof CT_DEFS / sizeof *CT_DEFS))

static CType ctBuiltins[NCT];
static bool ctInit;
Value ctypeMetaTab = NIL;

void ctInitBuiltins(void) {
    if (ctInit) return;
    ctInit = true;
    for (int i = 0; i < NCT; i++) {
        ctBuiltins[i].kind = O_CT;
        ctBuiltins[i].ct = CT_DEFS[i].ct;
        ctBuiltins[i].nfields = 0;
        ctBuiltins[i].size = CT_DEFS[i].size;
        ctBuiltins[i].align = CT_DEFS[i].align;
        // Interned strings are rooted by the intern table.
        ctBuiltins[i].tname = asObj(str(CT_DEFS[i].name));
        ctBuiltins[i].fields = NULL;
    }
}

const CType *ctypeByName(const char *name) {
    ctInitBuiltins();
    for (int i = 0; i < NCT; i++)
        if (!strcmp(name, CT_DEFS[i].name)) return &ctBuiltins[i];
    char msg[128];
    snprintf(msg, sizeof msg, "ffi: unknown type '%s'", name);
    fail(msg);
    return NULL;
}

// True when `name` names a built-in type; used to tell ffi.ptr("u8") (a
// refined type) from ffi.ptr("hello") (a string value cast to a pointer).
bool ctypeNameExists(const char *name) {
    ctInitBuiltins();
    for (int i = 0; i < NCT; i++)
        if (!strcmp(name, CT_DEFS[i].name)) return true;
    return false;
}

const CType *ctypeOf(Value v) {
    if (isKind(v, O_CT)) return asObj(v);
    fail("ffi: a type must be a ctype (ffi.u64, ffi.ptr, ...)");
    return NULL;
}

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
    case CT_PTR: { void *x; memcpy(&x, p, 8); return (double)(uintptr_t)x; }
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
    default:     { int64_t v = x; memcpy(p, &v, 8); break; }  // i64/u64
    }
}

void scalarStore(uint8_t *p, int ct, double d) {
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
    case CT_PTR: { void *x = (void *)(uintptr_t)(uint64_t)(int64_t)d; memcpy(p, &x, 8); break; }
    default: break;
    }
}

Value newCdata(const CType *ct) {
    size_t sz = ct->size < 8 ? 8 : ct->size;
    CData *c = gcAlloc(sizeof(CData) + sz, O_CD);
    c->ct = ct;
    c->fin = NIL;
    return obj(c);
}

Value newPtrCdata(void *p) {
    ctInitBuiltins();
    Value v = newCdata(&ctBuiltins[CT_PTR]);
    memcpy(((CData *)asObj(v))->data, &p, 8);
    return v;
}

void *valueToPtr(Value v) {
    if (isNil(v)) return NULL;
    if (isKind(v, O_STR)) return ((Str *)asObj(v))->data;
    if (isKind(v, O_CD)) {
        CData *c = asObj(v);
        if (c->ct->ct == CT_PTR) { void *p; memcpy(&p, c->data, 8); return p; }
        return c->data;
    }
    return (void *)(uintptr_t)toInt(v, "ffi: a pointer must be a string, cdata, number or nil");
}

bool cdataGet(CData *c, Value k, Value *out) {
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

bool cdataSet(CData *c, Value k, Value v) {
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

// The type of an arithmetic result: the cdata operand's type; with two cdata
// operands, the one with the higher rank (floats outrank ints, then size).
static const CType *cdataResultType(Value x, Value y) {
    CData *cx = isKind(x, O_CD) ? asObj(x) : NULL;
    CData *cy = isKind(y, O_CD) ? asObj(y) : NULL;
    if (!cx) return cy->ct;
    if (!cy) return cx->ct;
    int rx = (cx->ct->ct <= CT_F64 ? 100 : 0) + (int)cx->ct->size;
    int ry = (cy->ct->ct <= CT_F64 ? 100 : 0) + (int)cy->ct->size;
    return rx >= ry ? cx->ct : cy->ct;
}

Value arithResult(Value xv, Value yv, double res) {
    if (!isKind(xv, O_CD) && !isKind(yv, O_CD)) return num(res);
    const CType *ct = cdataResultType(xv, yv);
    Value v = newCdata(ct);
    scalarStore(((CData *)asObj(v))->data, ct->ct, res);
    return v;
}

Value bitResult(Value xv, Value yv, int64_t res) {
    if (!isKind(xv, O_CD) && !isKind(yv, O_CD)) return num((double)res);
    const CType *ct = cdataResultType(xv, yv);
    if (ct->ct == CT_F32 || ct->ct == CT_F64) fail("attempt to perform bitwise op on a float cdata");
    Value v = newCdata(ct);
    scalarStoreI64(((CData *)asObj(v))->data, ct->ct, res);
    return v;
}

void cdataInit(CData *c, Value v) {
    if (c->ct->ct == CT_PTR) {
        void *p = valueToPtr(v);
        memcpy(c->data, &p, 8);
        return;
    }
    if (isKind(v, O_CD)) {
        CData *s = asObj(v);
        if (s->ct->ct == CT_STRUCT)
            fail("ffi: cannot convert this cdata to a number");
        scalarStore(c->data, c->ct->ct, scalarLoad(s->data, s->ct->ct));
        return;
    }
    scalarStore(c->data, c->ct->ct, toNum(v, "ffi: a number expected"));
}
