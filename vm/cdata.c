// lj — cdata payload access and cdata arithmetic.
//
// The type registry and cdata allocation live in ctype.c.

#include <string.h>

#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "strings.h"
#include "tables.h"

// The payload width of a pointer/str cdata: 8 on LP64, 4 on wasm32.  Payloads
// are always allocated at least 8 bytes, so a 4-byte write leaves the rest
// zeroed rather than reading the previous owner's bytes.
#define PTR_BYTES (sizeof(void *))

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
    case CT_U64: { uint64_t x = (uint64_t)d; memcpy(p, &x, 8); break; }
    case CT_PTR: { void *x = (void *)(uintptr_t)(uint64_t)d; memcpy(p, &x, PTR_BYTES); break; }
    default: break;
    }
}

void *valueToPtr(Value v) {
    if (isNil(v)) return NULL;
    if (isKind(v, O_STR)) return ((Str *)asObj(v))->data;
    if (isKind(v, O_CD)) {
        CData *c = asObj(v);
        if (c->ct->ct == CT_PTR) { void *p; memcpy(&p, c->data, PTR_BYTES); return p; }
        return c->data;
    }
    return (void *)(uintptr_t)toInt(v, "ffi: a pointer must be a string, cdata, number or nil");
}

// The payload at p as a Value: numbers for scalars, a fresh ptr cdata for
// pointers, a copy for nested structs.
static Value elemLoad(const CType *t, const uint8_t *p) {
    if (t->ct == CT_STRUCT) {
        Value sub = newCdata(t);
        memcpy(((CData *)asObj(sub))->data, p, t->size);
        return sub;
    }
    if (t->ct == CT_PTR) {
        void *ptr;
        memcpy(&ptr, p, PTR_BYTES);
        return newPtrCdata(ptr);
    }
    return num(scalarLoad(p, t->ct));
}

// Resolves a cdata access to the payload address and type it names, or NULL
// when the key is not one.  p[i] on a refined pointer is the i-th element of
// the pointed-to type, with C's pointer arithmetic and C's (lack of) bounds
// checking; a struct takes an interned field name.
static inline const CType *cdataTarget(CData *c, Value k, uint8_t **out) {
    if (c->ct->ct == CT_PTR && c->ct->base && isNum(k)) {
        const CType *t = c->ct->base;
        void *ptr;
        memcpy(&ptr, c->data, PTR_BYTES);
        *out = (uint8_t *)ptr + (int64_t)asNum(k) * (int64_t)t->size;
        return t;
    }
    if (c->ct->ct != CT_STRUCT || !isKind(k, O_STR)) return NULL;
    Str *name = asObj(k);
    for (int i = 0; i < c->ct->nfields; i++) {
        CField *f = &c->ct->fields[i];
        if (f->name != name) continue;   // interned strings: pointer compare
        *out = (uint8_t *)c->data + f->offset;
        return f->type;
    }
    return NULL;
}

bool cdataGet(CData *c, Value k, Value *out) {
    uint8_t *p;
    const CType *t = cdataTarget(c, k, &p);
    if (!t) return false;
    *out = elemLoad(t, p);
    return true;
}

// Stores v into the payload at p, with the same shape rules as elemLoad.
static void elemStore(const CType *t, uint8_t *p, Value v) {
    if (t->ct == CT_STRUCT) {
        if (!isKind(v, O_CD) || ((CData *)asObj(v))->ct != t)
            fail("ffi: incompatible struct field assignment");
        memcpy(p, ((CData *)asObj(v))->data, t->size);
    } else if (t->ct == CT_PTR) {
        void *ptr = valueToPtr(v);
        memcpy(p, &ptr, PTR_BYTES);
    } else {
        scalarStore(p, t->ct, toNum(v, "ffi: a number expected for this field"));
    }
}

bool cdataSet(CData *c, Value k, Value v) {
    uint8_t *p;
    const CType *t = cdataTarget(c, k, &p);
    if (!t) return false;
    elemStore(t, p, v);
    return true;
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

// The arithmetic opcodes (ARITH group) the pointer paths care about.  The
// interpreter passes i[0] - ADD (see the ARITH macro); unary minus passes
// ARITH_UNM.  Any other op on a pointer falls through to the scalar path.

Value arithResult(Value xv, Value yv, int op, double res) {
    // The difference of two pointers is a small integer offset, unlike each
    // address itself, so return it as a Lua number without losing ASLR bits.
    // This also lets Lua-side FFI wrappers turn a libc result pointer into an
    // index without inspecting VM object layouts.
    CData *px = isKind(xv, O_CD) ? asObj(xv) : NULL;
    CData *py = isKind(yv, O_CD) ? asObj(yv) : NULL;
    if (op == ARITH_SUB && px && py && px->ct->ct == CT_PTR && py->ct->ct == CT_PTR) {
        uintptr_t x, y;
        memcpy(&x, px->data, PTR_BYTES);
        memcpy(&y, py->data, PTR_BYTES);
        return num((double)((intptr_t)x - (intptr_t)y));
    }
    // Pointer arithmetic must not pass through `res`: a double cannot retain
    // the low bits of an ASLR address. Keep the pointer payload exact and
    // apply the numeric offset directly.  Only + and - shift a pointer; the
    // other arithmetic ops on a pointer fall through to the scalar path.
    CData *p = px;
    Value offset = yv;
    if (!p || p->ct->ct != CT_PTR) {
        p = isKind(yv, O_CD) ? asObj(yv) : NULL;
        offset = xv;
    }
    if (p && p->ct->ct == CT_PTR && (op == ARITH_ADD || op == ARITH_SUB) && isNum(offset)) {
        uintptr_t raw;
        memcpy(&raw, p->data, PTR_BYTES);
        int64_t scale = p->ct->base ? (int64_t)p->ct->base->size : 1;
        int64_t off = (int64_t)asNum(offset) * scale;
        if (op == ARITH_SUB) off = -off;
        raw += (uintptr_t)off;
        Value v = newCdata(p->ct);
        memcpy(((CData *)asObj(v))->data, &raw, PTR_BYTES);
        return v;
    }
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
        // ffi.u64 is also used to carry raw pointers for the JIT. Preserve
        // its bits rather than converting the address through a double.
        if (isKind(v, O_CD) && ((CData *)asObj(v))->ct->ct == CT_U64) {
            memcpy(c->data, ((CData *)asObj(v))->data, PTR_BYTES);
            return;
        }
        void *p = valueToPtr(v);
        memcpy(c->data, &p, PTR_BYTES);
        return;
    }
    if (isKind(v, O_CD)) {
        CData *s = asObj(v);
        if (s->ct->ct == CT_STRUCT)
            fail("ffi: cannot convert this cdata to a number");
        // Preserve all address bits when a pointer becomes ffi.u64. Lua
        // numbers cannot represent arbitrary 64-bit virtual addresses.
        if (c->ct->ct == CT_U64 && s->ct->ct == CT_PTR) {
            memcpy(c->data, s->data, PTR_BYTES);
            return;
        }
        scalarStore(c->data, c->ct->ct, scalarLoad(s->data, s->ct->ct));
        return;
    }
    scalarStore(c->data, c->ct->ct, toNum(v, "ffi: a number expected"));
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
