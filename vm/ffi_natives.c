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

static void ffiAddField(CField *fields, int *count, Str *name, Value typeSpec) {
    if (*count == 64) fail("ffi.struct: too many fields");
    fields[*count].name = name;
    fields[*count].type = ctypeOf(typeSpec);
    fields[*count].offset = 0;
    (*count)++;
}

// ffi.struct(spec): a new struct ctype, from a list of {name, type} tables.
NAT_PUB(nativeFfiStruct) {
    ctInitBuiltins();
    CField fields[64];
    int nfields = 0;
    Table *spec = checkTab(ARG(0), "ffi.struct expects a list of {name, type} tables");
    int len = (int)tabLen(spec);
    for (int i = 1; i <= len; i++) {
        Table *entry = checkTab(tabGet(spec, num(i)), "ffi.struct: entries must be {name, type} tables");
        Str *name = checkStr(tabGet(entry, num(1)), "ffi.struct: a field name must be a string");
        ffiAddField(fields, &nfields, name, tabGet(entry, num(2)));
    }

    // C layout rules: each field aligned to its type, the struct to the max.
    uint32_t offset = 0, align = 1;
    for (int i = 0; i < nfields; i++) {
        uint32_t fieldAlign = fields[i].type->align;
        offset = (offset + fieldAlign - 1) & ~(fieldAlign - 1);
        fields[i].offset = offset;
        offset += fields[i].type->size;
        if (fieldAlign > align) align = fieldAlign;
    }

    CType *structType = gcAllocZeroed(sizeof(CType), O_CT);
    structType->ct = CT_STRUCT;
    structType->nfields = (uint16_t)nfields;
    structType->align = align;
    structType->size = (offset + align - 1) & ~(align - 1);
    structType->base = NULL;
    structType->sig = NULL;
    structType->fields = malloc((size_t)(nfields ? nfields : 1) * sizeof(CField));
    if (!structType->fields) fail("out of memory");
    memcpy(structType->fields, fields, (size_t)nfields * sizeof(CField));
    RET(0, obj(structType));
    return 1;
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
        cdata->ct->ct != CT_FN)
        fail("ffi.gc: invalid C type");
    Value fin = ARG(1);
    if (!isNil(fin) && !isKind(fin, O_CLO) && !isKind(fin, O_NAT) && !isKind(fin, O_FFN))
        fail("ffi.gc: the finalizer must be a function or nil");
    gcSet(&cdata->fin, fin);
    RET(0, ARG(0));
    return 1;
}

// ffi.copy(dst, src, len): a raw memcpy through pointers.
NAT_PUB(nativeFfiCopy) {
    void *dst = valueToPtr(ARG(0));
    void *src = valueToPtr(ARG(1));
    size_t len = (size_t)toNum(ARG(2), "ffi.copy expects a length");
    if (!dst || !src) fail("ffi.copy cannot use a null pointer");
    memcpy(dst, src, len);
    RET(0, ARG(0));
    return 1;
}

// ffi.fill(dst, len, byte?): a raw memset through a pointer.
NAT_PUB(nativeFfiFill) {
    void *dst = valueToPtr(ARG(0));
    size_t len = (size_t)toNum(ARG(1), "ffi.fill expects a length");
    int byte = isNil(ARG(2)) ? 0 : (int)toNum(ARG(2), "ffi.fill expects a byte");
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

// ffi.string(ptr, len?): raw memory as an lj string; without len, up to the
// first NUL.
NAT_PUB(nativeFfiString) {
    Value v = ARG(0);
    if (isKind(v, O_STR)) { RET(0, v); return 1; }
    const char *p = valueToPtr(v);
    if (!p) { RET(0, NIL); return 1; }
    uint32_t len = isNil(ARG(1))
        ? (uint32_t)strlen(p)
        : (uint32_t)toNum(ARG(1), "ffi.string expects a length");
    RET(0, newStr(p, len));
    return 1;
}
