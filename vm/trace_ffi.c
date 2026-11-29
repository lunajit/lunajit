// lj — trace-side FFI support: the record-time type/signature queries and the
// C helpers emitted IR calls into (PLAN.md §FFI "JIT").
//
// Everything here runs outside the traced loop except the helpers, whose
// calling convention is the trace backend's CALLS ABI: GC objects as raw
// pointers in GPRs, numbers in XMM, results in rax/xmm0.
#include <math.h>
#include <stdint.h>
#include <string.h>

#include "ffi.h"
#include "lj.h"

// ------------------------------------------------------------ record queries

// vm.ffinfo(f): the bound function's or function-pointer cdata's signature.
// Returns a table { ret, nargs, fn, cdata, args = {F_*...}, argct = {...} }
// where fn is the code address as a double (llv user addresses are < 2^48).
static Value ffiInfoTable(const uint8_t *sig, int nargs, const CType *fnct,
                          void *fn, int cdata) {
    Table *t = newTablePrealloc(0, 8);
    tabSet(t, str("ret"), num((double)sig[0]));
    tabSet(t, str("nargs"), num((double)nargs));
    tabSet(t, str("fn"), num(fn ? (double)(uintptr_t)fn : 0.0));
    tabSet(t, str("cdata"), boo(cdata != 0));
    Table *args = newTablePrealloc((uint32_t)(nargs > 0 ? nargs : 0), 0);
    Table *argct = newTablePrealloc((uint32_t)(nargs > 0 ? nargs : 0), 0);
    for (int i = 0; i < nargs; i++) {
        tabSet(args, num((double)i + 1), num((double)sig[i + 1]));
        Value ct = NIL;
        if (fnct && fnct->fields && fnct->fields[i].type)
            ct = obj((void *)fnct->fields[i].type);
        tabSet(argct, num((double)i + 1), ct);
    }
    tabSet(t, str("args"), obj(args));
    tabSet(t, str("argct"), obj(argct));
    return obj(t);
}

// The CT_FN of a callable cdata (a function type or a pointer to one).
static const CType *callableFn(const CType *ct) {
    if (!ct) return NULL;
    if (ct->ct == CT_FN) return ct;
    if (ct->ct == CT_PTR && ct->base && ct->base->ct == CT_FN) return ct->base;
    return NULL;
}

NAT(nativeFfiInfo) {
    Value v = ARG(0);
    if (isKind(v, O_FFN)) {
        FFun *f = (FFun *)asObj(v);
        RET(0, ffiInfoTable(f->fnct->sig, f->nargs, f->fnct, f->fn, 0));
        return 1;
    }
    const CType *ct = cdataType(v);
    const CType *fn = callableFn(ct);
    if (fn && fn->sig) {
        RET(0, ffiInfoTable(fn->sig, fn->nfields, fn, NULL, 1));
        return 1;
    }
    RET(0, NIL);
    return 1;
}

// vm.ctof(v): the ctype of a ctype, cdata, cdata ref or value struct.
NAT(nativeCtof) {
    Value v = ARG(0);
    if (isKind(v, O_CT)) { RET(0, v); return 1; }
    if (isKind(v, O_VSTRUCT)) {
        RET(0, obj((void *)((VStruct *)asObj(v))->ct));
        return 1;
    }
    const CType *ct = cdataType(v);
    RET(0, ct ? obj((void *)ct) : NIL);
    return 1;
}

NAT(nativeCtcode) {
    const CType *ct = ctypeOf(ARG(0));
    RET(0, num((double)ct->ct));
    return 1;
}

NAT(nativeCtsize) {
    const CType *ct = ctypeOf(ARG(0));
    RET(0, num((double)ct->size));
    return 1;
}

// vm.cfield(ct, name): offset and type of a constant field, or nil.  The field
// offsets are already the packed ones for a value struct.
NAT(nativeCfield) {
    const CType *ct = ctypeOf(ARG(0));
    if (!isKind(ARG(1), O_STR)) {
        RET(0, NIL);
        return 1;
    }
    Str *name = (Str *)asObj(ARG(1));
    for (int i = 0; i < ct->nfields; i++) {
        CField *f = &ct->fields[i];
        if (f->name != name) continue;
        RET(0, num((double)f->offset));
        RET(1, obj((void *)f->type));
        return 2;
    }
    RET(0, NIL);
    return 1;
}

// vm.celem(ct): element ctype and size of an array or pointer type.
NAT(nativeCelem) {
    const CType *ct = ctypeOf(ARG(0));
    if (ct->ct != CT_ARRAY && ct->ct != CT_PTR) {
        RET(0, NIL);
        return 1;
    }
    const CType *base = ct->base;
    RET(0, base ? obj((void *)base) : NIL);
    RET(1, num((double)(base ? base->size : 0)));
    return 2;
}

// vm.cdkind(v): 0 CData, 1 CDataRef, 2 VStruct, -1 otherwise.  The three
// layouts share `ct` at offset 8 and `data`/`ptr` at offset 24.
NAT(nativeCdkind) {
    Value v = ARG(0);
    if (isKind(v, O_CD)) { RET(0, num(0)); return 1; }
    if (isKind(v, O_CDV)) { RET(0, num(1)); return 1; }
    if (isKind(v, O_VSTRUCT)) { RET(0, num(2)); return 1; }
    RET(0, num(-1));
    return 1;
}

// vm.get(v, k): the record-time value of a cdata field/element or value
// struct field (the same lookup cdataGet/vstructGet performs).
NAT(nativeGet) {
    Value v = ARG(0), k = ARG(1), out = NIL;
    if (isKind(v, O_VSTRUCT)) {
        if (!vstructGet((VStruct *)asObj(v), k, &out)) { RET(0, NIL); return 1; }
    } else if (isCdata(v)) {
        if (!cdataGet((CData *)asObj(v), k, &out)) { RET(0, NIL); return 1; }
    } else { RET(0, NIL); return 1; }
    RET(0, out);
    return 1;
}

// vm.vscsize(ct): the natural C size of a value struct, for its pointer-arg
// marshalling temp.
NAT(nativeVscsize) {
    const CType *ct = ctypeOf(ARG(0));
    RET(0, num((double)ffiVsCSize(ct)));
    return 1;
}

// vm.proname(fn): the prototype's source name (a string), or nil.
NAT(nativeProname) {
    if (!isKind(ARG(0), O_CLO)) { RET(0, NIL); return 1; }
    Proto *p = ((Closure *)asObj(ARG(0)))->p;
    RET(0, p->name ? obj(p->name) : NIL);
    return 1;
}

// vm.ready(): true once the TRACE bundle has been fully installed.  The
// bundle's own construction runs under the interpreter with hot counters
// armed; no foreign call may be recorded during that bootstrap.
NAT(nativeReady) {
    RET(0, boo(!isNil(G.traceStart)));
    return 1;
}

// vm.cbfail(): the address of the callback-error flag byte, as a number.
NAT(nativeCbfail) {
    RET(0, num((double)(uintptr_t)ffiCbFlagRef()));
    return 1;
}

// --------------------------------------------------------------- helpers

// A cdata reference view into another object's C memory (an aggregate field or
// element read): keeps the owner alive, like cdataGet's elemLoad.
void *traceCdataRef(void *owner, void *ptr, CType *ct) {
    return asObj(newCdataRef(ct, obj(owner), (uint8_t *)ptr));
}

// A value-struct field view: `v` is the struct (or a view into one) and `off`
// the field's packed offset.  The view points at v->data + off and keeps the
// root owner alive.
void *traceVsField(void *vraw, CType *ct, uint32_t off) {
    VStruct *v = (VStruct *)vraw;
    Value root = isNil(v->owner) ? obj(v) : v->owner;
    VStruct *n = gcAllocZeroed(sizeof(VStruct), O_VSTRUCT);
    n->ct = ct;
    n->owner = root;
    n->data = v->data + off;
    return n;
}

// An owning zero-initialized value struct (constructor with no fields set yet).
void *traceVsNew(CType *ct) {
    VStruct *v = gcAllocZeroed(sizeof(VStruct) + ct->size, O_VSTRUCT);
    v->ct = ct;
    v->owner = NIL;
    v->data = (uint8_t *)(v + 1);
    return v;
}

// A pointer cdata exactly as elemLoad builds one for a pointer field (NULL is
// a null pointer cdata, not nil).
void *tracePtrOf(void *p, CType *ct) {
    return asObj(newPtrCdataOf(ct, p));
}

// The cdata for a pointer value (NULL boxes as nil, as boxPtr does).
void *traceBoxPtr(void *p, CType *ct) {
    return p ? asObj(newPtrCdataOf(ct, p)) : NULL;
}

// A borrowed char * as a Lua string (NULL as nil), as nativeFfiString does.
void *traceBoxStr(const char *p) {
    return p ? asObj(newStr(p, (uint32_t)strlen(p))) : NULL;
}

// Zero-initialized cdata of `ct` (a constructor's allocation).
void *traceCnew(CType *ct) {
    return asObj(newCdata(ct));
}

void *traceCnewI64(CType *ct, uint64_t bits) {
    return asObj(newScalarCdata(ct->ct, bits));
}

void *traceCnewPtr(CType *ct, void *p) {
    return asObj(newPtrCdataOf(ct, p));
}

// ffi.copy / ffi.fill bodies; the recorder has already screened the arguments
// (non-null, a valid length) with guards that exit to the interpreter, so the
// helper only has to do the work.
void traceFfiCopyH(void *dst, void *src, uint64_t n) {
    memcpy(dst, src, (size_t)n);
}

void traceFfiFillH(void *dst, uint64_t n, int32_t byte) {
    memset(dst, byte, (size_t)n);
}

// ffi.string(p [, len]); dlen < 0 scans to the NUL.
void *traceFfiString(void *p, double dlen) {
    if (!p) return NULL;
    uint32_t len;
    if (dlen < 0) len = (uint32_t)strlen((const char *)p);
    else {
        double d = dlen;
        if (!(d >= 0 && d <= 2147483647.0) || (double)(uint32_t)d != d) fail("ffi.string expects a length");
        len = (uint32_t)d;
    }
    return asObj(newStr((const char *)p, len));
}

// Exact uint64 -> double (the interpreter's scalarLoad unsigned class).
double traceU64ToNum(uint64_t u) {
    return (double)u;
}

// ffiNumToU64: the reference double-to-uint64 rules.
uint64_t traceNumToU64(double d) {
    return ffiNumToU64(d);
}

// ------------------------------------------------------ table installation

void traceFfiVmInit(Table *vm) {
#define FFINAT(name, fn) tabSet(vm, str(name), obj(newNative(fn)))
    FFINAT("ffinfo", nativeFfiInfo);
    FFINAT("ctof", nativeCtof);
    FFINAT("ctcode", nativeCtcode);
    FFINAT("ctsize", nativeCtsize);
    FFINAT("cfield", nativeCfield);
    FFINAT("celem", nativeCelem);
    FFINAT("cdkind", nativeCdkind);
    FFINAT("cbfail", nativeCbfail);
    FFINAT("proname", nativeProname);
    FFINAT("ready", nativeReady);
    FFINAT("get", nativeGet);
    FFINAT("vscsize", nativeVscsize);
#undef FFINAT
}

static Value addrPair(uint64_t a) {
    Table *t = newTablePrealloc(0, 2);
    tabSet(t, str("hi"), num((double)(a >> 32)));
    tabSet(t, str("lo"), num((double)(a & 0xFFFFFFFFu)));
    return obj(t);
}

void traceFfiCtxInit(Table *ctx) {
    Table *h = (Table *)asObj(tabGet(ctx, str("helpers")));
    if (!h) return;
#define FFIH(name, fn) tabSet(h, str(name), addrPair((uint64_t)(uintptr_t)&fn))
    FFIH("cdataRef", traceCdataRef);
    FFIH("vsField", traceVsField);
    FFIH("vsNew", traceVsNew);
    FFIH("boxPtr", traceBoxPtr);
    FFIH("ptrOf", tracePtrOf);
    FFIH("boxStr", traceBoxStr);
    FFIH("cnew", traceCnew);
    FFIH("cnewI64", traceCnewI64);
    FFIH("cnewPtr", traceCnewPtr);
    FFIH("ffiCopy", traceFfiCopyH);
    FFIH("ffiFill", traceFfiFillH);
    FFIH("ffiString", traceFfiString);
    FFIH("u64tonum", traceU64ToNum);
    FFIH("numtou64", traceNumToU64);
    FFIH("vsToC", ffiVsToC);
    FFIH("vsFromC", ffiVsFromC);
#undef FFIH
}
