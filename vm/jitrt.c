// lj — the helper calls generated code makes back into the VM.
//
// The call marshalling helpers live in jitcall.c; closures in closure.c.

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "ffi.h"
#include "interp.h"
#include "jitruntime.h"
#include "meta.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

#define PROF_RT(kind) do { if (profEnabled) profRt(kind); } while (0)

bool getByteCdata(Value t, Value k, Value *out) {
    if (!isKind(t, O_CD) || !isNum(k)) return false;
    CData *cdata = asObj(t);
    if (cdata->ct->ct != CT_PTR || !cdata->ct->base || cdata->ct->base->ct != CT_U8) return false;
    double d = asNum(k);
    // Reject NaN, negative and out-of-range keys before the cast: the cast is
    // undefined for them, and no byte index can reach that far.
    if (!(d >= 0 && d < 9007199254740992.0)) return false;
    int64_t i = (int64_t)d;
    if ((double)i != d) return false;
    void *p;
    memcpy(&p, cdata->data, sizeof p);   // 4 bytes on wasm32, 8 on LP64
    *out = num((double)((uint8_t *)p)[i]);
    return true;
}

Value jitRtGettab(Value t, Value k) {
    PROF_RT(RT_GETTAB);
    Value v;
    if (getTabFast(t, k, &v)) return v;
    return tableIndex(t, k);
}

void jitRtSettab(Value t, Value k, Value v) {
    PROF_RT(RT_SETTAB);
    if (!setTabFast(t, k, v)) newindex(t, k, v);
}

Value jitRtNewtab(int arraySize, int hashSize) {
    PROF_RT(RT_NEWTAB);
    return obj(newTablePrealloc((uint32_t)arraySize, (uint32_t)hashSize));
}

Value jitRtConcat(Value x, Value y) {
    PROF_RT(RT_CONCAT);
    char xbuf[32], ybuf[32];
    uint32_t xlen, ylen;
    if ((!isNum(x) && !isKind(x, O_STR) && !isKind(x, O_CD)) ||
        (!isNum(y) && !isKind(y, O_STR) && !isKind(y, O_CD)))
        return metaBin(MM_CONCAT, x, y, "attempt to concatenate a non-string value");
    const char *xs = toStr(x, xbuf, &xlen), *ys = toStr(y, ybuf, &ylen);
    // The common short concatenation builds in a stack buffer.
    char small[64];
    char *buf = xlen + ylen + 1 <= sizeof small ? small : malloc(xlen + ylen + 1);
    if (!buf) fail("out of memory");
    memcpy(buf, xs, xlen);
    memcpy(buf + xlen, ys, ylen);
    Value v = newStr(buf, xlen + ylen);
    if (buf != small) free(buf);
    return v;
}

Value jitRtGlobals(void) { PROF_RT(RT_GLOBALS); return globals; }

// The same libm pow the interpreter's ARITH macro calls, so results are
// bit-identical.  Bare f64, not a Value helper: generated code calls it with its
// operands already in xmm registers.
double jitRtPow(double x, double y) { PROF_RT(RT_POW); return pow(x, y); }

Value jitRtLen(Value x) {
    PROF_RT(RT_LEN);
    Value handler = getmeta(x, MM_LEN);
    if (!isNil(handler)) return call1(handler, x, x);
    if (isKind(x, O_STR)) return num(((Str *)asObj(x))->len);
    if (isKind(x, O_TAB)) return num(tabLen(asObj(x)));
    fail("attempt to get length of a non-string/table value");
    return NIL;   // unreachable: fail longjmps
}

int jitRtVararg(Value *slotA, const Value *va, int nva) {
    PROF_RT(RT_VARARG);
    if (nva < 0) nva = 0;
    for (int j = 0; j < nva; j++) slotA[-j] = va[j];
    return nva;
}

Value jitRtVarargPack(const Value *va, int nva) {
    PROF_RT(RT_VPACK);
    if (nva < 0) nva = 0;
    Table *table = newTable();
    for (int j = 0; j < nva; j++) tabSet(table, num(j + 1), va[j]);
    tabSet(table, newStr("n", 1), num(nva));
    return obj(table);
}

Value jitRtNewrec(Value fn, const Value *vals, int n, const Value *names) {
    PROF_RT(RT_NEWREC);
    // The values sit above the record slot and descend.
    return newRecord(fn, vals, -1, n, names);
}

Value jitRtSetlistK(Value t, const Value *src, int count) {
    PROF_RT(RT_SETLIST);
    tabSetListPrefix(asObj(t), src, count, -1);
    return NIL;
}

void jitRtSetlist(Value t, Value idx, const Value *slotB, int count) {
    PROF_RT(RT_SETLIST);
    if (!isKind(t, O_TAB)) fail("attempt to index a non-table value");
    Table *table = asObj(t);
    double base = asNum(idx);
    for (int j = 0; j < count; j++) tabSet(table, num(base + j), slotB[-j]);
}

// The F_PTR and F_STR cases of callForeign, for inlined foreign calls.
Value jitRtPtrbox(void *p) { PROF_RT(RT_PTRBOX); return boxPtr(p); }
Value jitRtStrbox(const char *p) { PROF_RT(RT_STRBOX); return boxStr(p); }

// The F_I64/F_U64 cases of callForeign, for inlined foreign calls: the target
// hands back the exact bit pattern, so box it through the same scalar helper
// the interpreter uses.  Routing it through a double (the old inline
// conversion) loses every bit above 2^53.
Value jitRtBoxI64(uint64_t bits) { return newScalarCdataCached(CT_I64, bits); }
Value jitRtBoxU64(uint64_t bits) { return newScalarCdataCached(CT_U64, bits); }

// A pointer field/element read keeps its refined pointee type, unlike the
// generic F_PTR return box (jitRtPtrbox).
Value jitRtPtrBoxOf(const CType *ct, void *p) { return newPtrCdataOf(ct, p); }
