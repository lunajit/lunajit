// lj — the ctype registry.
//
// Builtin C types are immortal statics, so pointer equality is type identity;
// the payload operations on cdata live in cdata.c.

#include <string.h>

#include "cdata.h"
#include "error.h"
#include "gc.h"

static const struct { const char *name; uint8_t ct; uint32_t size, align; } CT_DEFS[] = {
    { "f32", CT_F32, 4, 4 }, { "f64", CT_F64, 8, 8 },
    { "i8",  CT_I8,  1, 1 }, { "u8",  CT_U8,  1, 1 },
    { "i16", CT_I16, 2, 2 }, { "u16", CT_U16, 2, 2 },
    { "i32", CT_I32, 4, 4 }, { "u32", CT_U32, 4, 4 },
    { "i64", CT_I64, 8, 8 }, { "u64", CT_U64, 8, 8 },
    // Pointers are linear-memory offsets on wasm32, so their width follows the
    // target, not the host that built the table.
    { "ptr", CT_PTR, sizeof(void *), sizeof(void *) }, { "void", CT_VOID, 0, 1 },
    // Signature-only types: valid in ffi.fn, not constructible.
    { "str", CT_STR, sizeof(void *), sizeof(void *) }, { "bool", CT_BOOL, 1, 1 },
};
#define NCT ((int)(sizeof CT_DEFS / sizeof *CT_DEFS))

static CType ctBuiltins[NCT];
static bool ctInit;
Value ctypeMetaTab = NIL;

void ctInitBuiltins(void) {
    if (ctInit) return;
    ctInit = true;
    for (int i = 0; i < NCT; i++) {
        ctBuiltins[i].gc.kind = O_CT;
        ctBuiltins[i].gc.flags = GCF_STATIC;
        ctBuiltins[i].ct = CT_DEFS[i].ct;
        ctBuiltins[i].nfields = 0;
        ctBuiltins[i].size = CT_DEFS[i].size;
        ctBuiltins[i].align = CT_DEFS[i].align;
        ctBuiltins[i].fields = NULL;
        ctBuiltins[i].n = 0;
    }
}

int ctBuiltinCount(void) { return NCT; }

const CType *ctBuiltin(int i) { ctInitBuiltins(); return &ctBuiltins[i]; }

const char *ctBuiltinName(int i) { return CT_DEFS[i].name; }

// A short label for tostring; not part of the type's identity.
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

Value newCdata(const CType *ct) {
    size_t sz = ct->size < 8 ? 8 : ct->size;
    // Zeroed twice over: the payload because ffi.new/ffi.array must return
    // initialized memory even when the constructor leaves fields untouched,
    // and the header because `fin` is a Value the collector follows — a
    // recycled slot would otherwise hand it the previous cdata's finalizer.
    CData *c = gcAllocZeroed(sizeof(CData) + sz, O_CD);
    c->ct = ct;
    c->fin = NIL;
    return obj(c);
}

Value newPtrCdata(void *p) {
    ctInitBuiltins();
    Value v = newCdata(&ctBuiltins[CT_PTR]);
    memcpy(((CData *)asObj(v))->data, &p, sizeof p);
    return v;
}
