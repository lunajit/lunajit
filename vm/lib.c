// lj — the C natives; openLibs builds the primitive table, the stdlib publishes what is public.
//
// Phase-5 RBO vm table (private to the opt image; src/opt owns the optimizer, this file its
// natives).  The opt image (LJ_IMG_OPT, entry src/opt/init.lua) is loaded lazily on the first
// tierUp with LJ_TIER >= 1, receives vm as its chunk argument and calls vm.onhot(handler).
//   code/hints(fn)->u32[] 1-based; k(fn)->K[1..nk]; cfb(fn)->Value[1..ncallsites]
//   proto(fn|proto)->{numparams,isvararg,framesize,nupvals,uvdesc,nested,lines,cols,name,chunk,ncode,nk,recompiles}
//   rbo(fn)->nil|{code,map,hint,xk,osr,framesize,deopts,prev}
//   install(fn,code,map,hint,xk,framesize,osr)->true|false,err (also accepts PLAN's order
//   install(fn,code,map,xk,osr,framesize)); hint may be nil
//   natives=[native Value -> id 0..9]; jit=false; onhot(fn); log(s) writes s+"\n" to stderr;
//   layout and rt are empty until phase 6; mcode is absent until phase 6.
// XK is 0-based (XK[0]=nil; the Lua xk array supplies XK[1..]); map/osr/xk/framesize encoding is
// in src/ops.lua.  install validates modes/ranges (RBO ops allowed), map length==code length,
// normal map entries<ncode, XK kinds per op, framesize>=Proto.framesize and <=250, then moves the
// old Rbo to rboOld.  tierUp calls handler(fn,pc) under pcall with G.tierBusy=1 and sets PF_NOOPT
// on error; LJ_JITLOG logs "rbo ok/fail <chunk>:<line> [reason]" and
// "deopt <chunk>:<line> rbopc=<n>"; 32 deopts clear p->rbo, bump recompiles and set
// p->hot = threshold << recompiles; 3 recompiles set PF_NOOPT.
#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"

// Old fixed native result bound; now only a local buffer size (nativeRetCap is authoritative).
#define LJ_NRET 256

// ---- phase 5: the private vm table used by the RBO image -----------------

Value ljTypeStrs[7];
Value ljObjTypeName[O_CDV + 1];

static Value u32Array(const uint32_t *a, uint32_t n) {
    Table *t = newTablePrealloc(n, 0);
    for (uint32_t i = 0; i < n; i++) tabSet(t, num(i + 1), num(a[i]));
    return obj(t);
}

static Value valueArray(const Value *a, uint32_t n) {
    Table *t = newTablePrealloc(n, 0);
    for (uint32_t i = 0; i < n; i++) tabSet(t, num(i + 1), a[i]);
    return obj(t);
}

static Closure *argClosure(Value v, const char *what) {
    if (!isKind(v, O_CLO)) fail(what);
    return (Closure *)asObj(v);
}

static Proto *argProto(Value v, const char *what) {
    if (isKind(v, O_CLO)) return ((Closure *)asObj(v))->p;
    if (isKind(v, O_PRO)) return (Proto *)asObj(v);
    fail(what);
}

static Value protoNested(Proto *p);

static Value protoTable(Proto *p) {
    Table *t = newTablePrealloc(12, 0);
    tabSet(t, str("numparams"), num(p->numparams));
    tabSet(t, str("isvararg"), num(p->isvararg));
    tabSet(t, str("framesize"), num(p->framesize));
    tabSet(t, str("nupvals"), num(p->nupvals));
    tabSet(t, str("nk"), num(p->nk));
    tabSet(t, str("ncode"), num(p->ncode));
    tabSet(t, str("recompiles"), num(p->recompiles));
    tabSet(t, str("nested"), p->k ? (Value)protoNested(p) : obj(newTable()));
    Value uv = NIL;
    if (p->uvdesc && p->nupvals) {
        Table *ut = newTablePrealloc(p->nupvals, 0);
        for (uint32_t i = 0; i < p->nupvals; i++) tabSet(ut, num(i + 1), num(p->uvdesc[i]));
        uv = obj(ut);
    }
    tabSet(t, str("uvdesc"), uv);
    Value lines = NIL, cols = NIL;
    if (p->lines && p->ncode) {
        Table *lt = newTablePrealloc(p->ncode, 0), *ct = newTablePrealloc(p->ncode, 0);
        for (uint32_t i = 0; i < p->ncode; i++) {
            tabSet(lt, num(i + 1), num(p->lines[i]));
            tabSet(ct, num(i + 1), num(p->cols ? p->cols[i] : 0));
        }
        lines = obj(lt);
        cols = obj(ct);
    }
    tabSet(t, str("lines"), lines);
    tabSet(t, str("cols"), cols);
    tabSet(t, str("name"), p->name ? obj(p->name) : NIL);
    tabSet(t, str("chunk"), p->name ? obj(p->name) : NIL);
    return obj(t);
}

static Value protoNested(Proto *p) {
    Table *t = newTablePrealloc(p->nk, 0);
    uint32_t n = 0;
    for (uint32_t i = 1; i <= p->nk; i++)
        if (isKind(p->k[i], O_PRO)) tabSet(t, num(++n), p->k[i]);
    return obj(t);
}

static Value rboTable(Proto *p) {
    Rbo *r = p->rbo;
    if (!r) return NIL;
    Table *t = newTablePrealloc(10, 0);
    tabSet(t, str("code"), u32Array(r->code, r->ncode));
    tabSet(t, str("map"), u32Array(r->map, r->ncode));
    tabSet(t, str("hint"), u32Array(r->hint, r->ncode));
    tabSet(t, str("xk"), r->nxk > 1 ? valueArray(r->xk + 1, r->nxk - 1) : obj(newTable()));
    tabSet(t, str("osr"), r->osr ? u32Array(r->osr, r->nosr * 2) : obj(newTable()));
    tabSet(t, str("framesize"), num(r->framesize));
    tabSet(t, str("deopts"), num(r->deopts));
    tabSet(t, str("prev"), r->prev ? TRUE : FALSE);
    return obj(t);
}

NAT(nativeVmCode) {
    Proto *p = argClosure(ARG(0), "vm.code expects a function")->p;
    RET(0, u32Array(p->code, p->ncode));
    return 1;
}

NAT(nativeVmHints) {
    Proto *p = argClosure(ARG(0), "vm.hints expects a function")->p;
    RET(0, u32Array(p->hint, p->ncode));
    return 1;
}

NAT(nativeVmK) {
    Proto *p = argClosure(ARG(0), "vm.k expects a function")->p;
    RET(0, p->nk ? valueArray(p->k + 1, p->nk) : obj(newTable()));
    return 1;
}

NAT(nativeVmCfb) {
    Proto *p = argClosure(ARG(0), "vm.cfb expects a function")->p;
    RET(0, p->ncallsites ? valueArray(p->cfb, p->ncallsites) : obj(newTable()));
    return 1;
}

NAT(nativeVmProto) {
    RET(0, protoTable(argProto(ARG(0), "vm.proto expects a function or proto")));
    return 1;
}

NAT(nativeVmRbo) {
    RET(0, rboTable(argClosure(ARG(0), "vm.rbo expects a function")->p));
    return 1;
}

// Return false, err for a rejected RBO without unwinding the optimizer.
static int installBad(Value *ret, const char *msg) {
    RET(0, FALSE);
    RET(1, newStr(msg, (uint32_t)strlen(msg)));
    return 2;
}

static uint32_t installLen(Value v, uint32_t limit, const char *what, char *msg, size_t cap) {
    if (!isKind(v, O_TAB)) { snprintf(msg, cap, "%s is not an array", what); return UINT32_MAX; }
    double n = tabLen((Table *)asObj(v));
    if (!(n >= 0.0) || n > (double)limit) { snprintf(msg, cap, "%s length out of range", what); return UINT32_MAX; }
    return (uint32_t)n;
}

NAT(nativeVmInstall) {
    Closure *cl = NULL;
    Proto *p = NULL;
    uint32_t ncode = 0, framesize = 0, nosr = 0;
    uint32_t *code = NULL, *map = NULL, *hint = NULL, *osr = NULL;
    Value *xk = NULL;
    Rbo *nr = NULL;
    char msg[160];
    msg[0] = 0;
    if (!isKind(ARG(0), O_CLO)) return installBad(ret, "vm.install expects a function");
    cl = (Closure *)asObj(ARG(0));
    p = cl->p;
    // Primary order: fn, code, map, hint, xk, framesize, osr.  PLAN's shorter
    // order (fn, code, map, xk, osr, framesize) is also accepted.
    Value hintA = NIL, xkA, osrA, fsA;
    if (nargs >= 7) {
        hintA = ARG(3);
        xkA = ARG(4);
        fsA = ARG(5);
        osrA = ARG(6);
    } else {
        xkA = ARG(3);
        osrA = ARG(4);
        fsA = ARG(5);
    }
    if (!isNum(fsA)) return installBad(ret, "vm.install framesize must be a number");
    double fdv = asNum(fsA);
    if (!(fdv >= 1.0 && fdv <= 250.0) || (double)(uint32_t)fdv != fdv)
        return installBad(ret, "vm.install framesize out of range");
    framesize = (uint32_t)fdv;
    if (framesize < p->framesize) return installBad(ret, "vm.install framesize below proto frame");
    ncode = installLen(ARG(1), 1u << 20, "vm.install code", msg, sizeof msg);
    if (ncode == UINT32_MAX) return installBad(ret, msg);
    if (ncode == 0) return installBad(ret, "vm.install empty code");
    uint32_t mlen = installLen(ARG(2), 1u << 20, "vm.install map", msg, sizeof msg);
    if (mlen == UINT32_MAX) return installBad(ret, msg);
    if (mlen != ncode) return installBad(ret, "vm.install map length mismatch");
    uint32_t hlen = 0;
    if (isNil(hintA)) hlen = ncode;
    else {
        hlen = installLen(hintA, 1u << 20, "vm.install hint", msg, sizeof msg);
        if (hlen == UINT32_MAX) return installBad(ret, msg);
        if (hlen != ncode) return installBad(ret, "vm.install hint length mismatch");
    }
    uint32_t xlen = 0;
    if (!isNil(xkA)) {
        if (!isKind(xkA, O_TAB)) return installBad(ret, "vm.install xk is not an array");
        double dn = tabLen((Table *)asObj(xkA));
        if (dn < 0 || dn > (double)(1u << 20)) return installBad(ret, "vm.install xk length");
        xlen = (uint32_t)dn;
    }
    if (!isNil(osrA)) {
        uint32_t olen = installLen(osrA, 1u << 20, "vm.install osr", msg, sizeof msg);
        if (olen == UINT32_MAX) return installBad(ret, msg);
        if (olen & 1) return installBad(ret, "vm.install osr must hold pairs");
        nosr = olen / 2;
    }
    code = malloc((size_t)ncode * sizeof *code);
    map = malloc((size_t)ncode * sizeof *map);
    hint = calloc(ncode, sizeof *hint);
    nr = calloc(1, sizeof *nr);
    xk = calloc((size_t)xlen + 1, sizeof *xk);
    if (nosr) osr = malloc((size_t)nosr * 2 * sizeof *osr);
    if (!code || !map || !hint || !nr || !xk || (nosr && !osr)) {
        snprintf(msg, sizeof msg, "out of memory");
        goto reject;
    }
    Table *ctab = (Table *)asObj(ARG(1)), *mtab = (Table *)asObj(ARG(2));
    for (uint32_t i = 0; i < ncode; i++) {
        Value cv = tabGet(ctab, num(i + 1)), mv = tabGet(mtab, num(i + 1));
        if (!isNum(cv) || !(asNum(cv) >= 0 && asNum(cv) <= 4294967295.0) ||
            (double)(uint32_t)asNum(cv) != asNum(cv)) {
            snprintf(msg, sizeof msg, "vm.install code[%u] is not a u32", i + 1);
            goto reject;
        }
        code[i] = (uint32_t)asNum(cv);
        if (!isNum(mv) || !(asNum(mv) >= 0 && asNum(mv) <= 4294967295.0) ||
            (double)(uint32_t)asNum(mv) != asNum(mv)) {
            snprintf(msg, sizeof msg, "vm.install map[%u] is not a u32", i + 1);
            goto reject;
        }
        map[i] = (uint32_t)asNum(mv);
    }
    if (!isNil(hintA)) {
        Table *ht = (Table *)asObj(hintA);
        for (uint32_t i = 0; i < ncode; i++) {
            Value hv = tabGet(ht, num(i + 1));
            if (!isNum(hv) || !(asNum(hv) >= 0 && asNum(hv) <= 4294967295.0) ||
                (double)(uint32_t)asNum(hv) != asNum(hv)) {
                snprintf(msg, sizeof msg, "vm.install hint[%u] is not a u32", i + 1);
                goto reject;
            }
            hint[i] = (uint32_t)asNum(hv);
        }
    }
    xk[0] = NIL;
    if (xlen) {
        Table *xt = (Table *)asObj(xkA);
        for (uint32_t i = 1; i <= xlen; i++) xk[i] = tabGet(xt, num(i));
    }
    if (nosr) {
        Table *ot = (Table *)asObj(osrA);
        uint32_t prevBase = 0, prevRbo = 0;
        for (uint32_t i = 0; i < nosr; i++) {
            Value bv = tabGet(ot, num(i * 2 + 1)), rv = tabGet(ot, num(i * 2 + 2));
            if (!isNum(bv) || !isNum(rv) || asNum(bv) < 0 || asNum(rv) < 0 ||
                asNum(bv) >= (double)ncode || asNum(rv) >= (double)ncode ||
                (double)(uint32_t)asNum(bv) != asNum(bv) ||
                (double)(uint32_t)asNum(rv) != asNum(rv) ||
                (i && ((uint32_t)asNum(bv) <= prevBase || (uint32_t)asNum(rv) <= prevRbo))) {
                snprintf(msg, sizeof msg, "vm.install bad osr pair %u", i + 1);
                goto reject;
            }
            prevBase = (uint32_t)asNum(bv);
            prevRbo = (uint32_t)asNum(rv);
            osr[i * 2] = prevBase;
            osr[i * 2 + 1] = prevRbo;
        }
    }
    nr->code = code;
    nr->map = map;
    nr->hint = hint;
    nr->ncode = ncode;
    nr->xk = xk;
    nr->nxk = xlen + 1;
    nr->osr = osr;
    nr->nosr = nosr;
    nr->framesize = framesize;
    if (verifyRbo(p, nr, msg, sizeof msg) < 0) goto reject;
    code = NULL; map = NULL; hint = NULL; xk = NULL; osr = NULL;
    Rbo *old = p->rbo;
    if (old) {
        old->prev = p->rboOld;
        p->rboOld = old;
    }
    p->rbo = nr;
    nr = NULL;
    RET(0, TRUE);
    return 1;
reject:
    free(code); free(map); free(hint); free(xk); free(osr); free(nr);
    return installBad(ret, msg[0] ? msg : "vm.install rejected");
}

NAT(nativeVmOnhot) {
    (void)ret;
    G.optHook = ARG(0);
    return 0;
}

NAT(nativeVmLog) {
    (void)ret;
    Str *s = checkStr(ARG(0), "vm.log expects a string");
    G.optLog = obj(s);
    fwrite(s->data, 1, s->len, stderr);
    fputc('\n', stderr);
    return 0;
}

// Intrinsic recognition: callers prove the callee syntactically; the handler
// checks identity again before skipping the CALL machinery.
int ljRboIntrinsic(int id, Value *args, int nargs, Value *ret) {
    switch (id) {
    case 0: {  // string.byte(s, i)
        if (nargs < 1 || !isKind(args[0], O_STR)) return -1;
        if (nargs > 1 && !isNil(args[1]) && !isNum(args[1])) return -1;
        Str *s = (Str *)asObj(args[0]);
        double i = nargs > 1 && !isNil(args[1]) ? asNum(args[1]) : 1;
        if (!(i >= -2147483648.0 && i <= 2147483648.0)) return -1;
        if (i < 0) i += s->len + 1;
        if (!(i >= 1 && i <= s->len)) { ret[0] = NIL; return 1; }
        ret[0] = num((uint8_t)s->data[(uint32_t)i - 1]);
        return 1;
    }
    case 1: case 2: case 3: {  // math.floor/ceil/sqrt
        if (nargs < 1 || !isNum(args[0])) return -1;
        double x = asNum(args[0]);
        ret[0] = num(id == 1 ? floor(x) : id == 2 ? ceil(x) : sqrt(x));
        return 1;
    }
    case 4: {  // math.abs
        if (nargs < 1 || !isNum(args[0])) return -1;
        double x = asNum(args[0]);
        ret[0] = num(x < 0 ? -x : x);
        return 1;
    }
    case 5: case 6: {  // math.min/max(x, y)
        if (nargs != 2 || !isNum(args[0]) || !isNum(args[1])) return -1;
        double x = asNum(args[0]), y = asNum(args[1]);
        ret[0] = num(id == 5 ? (y < x ? y : x) : (y > x ? y : x));
        return 1;
    }
    case 7:  // type(v)
        if (nargs < 1) return -1;
        ret[0] = ljTypeName(args[0]);
        return 1;
    case 8: {  // string.sub(s, i, j)
        if (nargs < 1 || !isKind(args[0], O_STR)) return -1;
        if (nargs > 1 && !isNil(args[1]) && !isNum(args[1])) return -1;
        if (nargs > 2 && !isNil(args[2]) && !isNum(args[2])) return -1;
        Str *s = (Str *)asObj(args[0]);
        double len = s->len;
        double i = nargs > 1 && !isNil(args[1]) ? asNum(args[1]) : 1;
        double j = nargs > 2 && !isNil(args[2]) ? asNum(args[2]) : -1;
        if (!(i >= -2147483648.0 && i <= 2147483648.0) ||
            !(j >= -2147483648.0 && j <= 2147483648.0)) return -1;
        if (i < 0) i += len + 1;
        if (j < 0) j += len + 1;
        if (i < 1) i = 1;
        if (j > len) j = len;
        ret[0] = j < i ? newStr("", 0)
                       : newStr(s->data + (uint32_t)i - 1, (uint32_t)(j - i + 1));
        return 1;
    }
    case 9: {  // select('#', ...)
        if (nargs < 1 || !isKind(args[0], O_STR)) return -1;
        Str *s = (Str *)asObj(args[0]);
        if (s->len != 1 || s->data[0] != '#') return -1;
        ret[0] = num((double)(nargs - 1));
        return 1;
    }
    default: return -1;
    }
}

// The value -> id map for intrinsic identity (also captured in G.intrFns).
void ljBuildNatives(Value vm) {
    if (!isKind(vm, O_TAB) || !isKind(G.globals, O_TAB)) return;
    Table *vmt = (Table *)asObj(vm);
    Table *nats = newTable();
    tabSet(vmt, str("natives"), obj(nats));
    Table *gl = (Table *)asObj(G.globals);
    Value sv = tabGet(gl, str("string")), mv = tabGet(gl, str("math"));
    Table *st = isKind(sv, O_TAB) ? (Table *)asObj(sv) : NULL;
    Table *mt = isKind(mv, O_TAB) ? (Table *)asObj(mv) : NULL;
    Value fns[10];
    fns[0] = st ? tabGet(st, str("byte")) : NIL;
    fns[1] = mt ? tabGet(mt, str("floor")) : NIL;
    fns[2] = mt ? tabGet(mt, str("ceil")) : NIL;
    fns[3] = mt ? tabGet(mt, str("sqrt")) : NIL;
    fns[4] = mt ? tabGet(mt, str("abs")) : NIL;
    fns[5] = mt ? tabGet(mt, str("min")) : NIL;
    fns[6] = mt ? tabGet(mt, str("max")) : NIL;
    fns[7] = tabGet(gl, str("type"));
    fns[8] = st ? tabGet(st, str("sub")) : NIL;
    fns[9] = tabGet(gl, str("select"));
    for (int i = 0; i < 10; i++) {
        G.intrFns[i] = fns[i];
        if (!isNil(fns[i])) tabSet(nats, fns[i], num(i));
    }
}

Value ljOpenVmTable(void) {
    Table *vm = newTablePrealloc(12, 0);
    tabSet(vm, str("code"), obj(newNative(nativeVmCode)));
    tabSet(vm, str("hints"), obj(newNative(nativeVmHints)));
    tabSet(vm, str("k"), obj(newNative(nativeVmK)));
    tabSet(vm, str("cfb"), obj(newNative(nativeVmCfb)));
    tabSet(vm, str("proto"), obj(newNative(nativeVmProto)));
    tabSet(vm, str("rbo"), obj(newNative(nativeVmRbo)));
    tabSet(vm, str("install"), obj(newNative(nativeVmInstall)));
    tabSet(vm, str("onhot"), obj(newNative(nativeVmOnhot)));
    tabSet(vm, str("log"), obj(newNative(nativeVmLog)));
    tabSet(vm, str("natives"), obj(newTable()));
    tabSet(vm, str("jit"), FALSE);
    tabSet(vm, str("layout"), obj(newTable()));
    tabSet(vm, str("rt"), obj(newTable()));
    G.vmTable = obj(vm);
    return G.vmTable;
}

NAT(nativeType) {
    RET(0, ljTypeName(ARG(0)));
    return 1;
}
NativeFn ljTypeNativeFn = nativeType;

NAT(nativeRawget) {
    Table *t = checkTab(ARG(0), "rawget expects a table");
    RET(0, tabGet(t, ARG(1)));
    return 1;
}
NAT(nativeRawset) {
    Table *t = checkTab(ARG(0), "rawset expects a table");
    tabSet(t, ARG(1), ARG(2));
    RET(0, obj(t));
    return 1;
}
NAT(nativeRawlen) {
    Value v = ARG(0);
    RET(0, num(isKind(v, O_STR) ? ((Str *)asObj(v))->len
                               : tabLen(checkTab(v, "rawlen expects a table or string"))));
    return 1;
}
NAT(nativeRawequal) {
    Value x = ARG(0), y = ARG(1);
    RET(0, boo(isNum(x) && isNum(y) ? asNum(x) == asNum(y) : x == y));
    return 1;
}

NAT(nativeTostring) {
    Value v = ARG(0);
    Value handler = getmeta(v, MM_TOSTRING);
    if (!isFalsy(handler)) {
        Value arg = v, res = NIL;
        call(handler, &arg, 1, &res, 1);
        RET(0, res);
        return 1;
    }
    if (isKind(v, O_STR)) { RET(0, v); return 1; }
    char buf[32];
    uint32_t len;
    const char *s = toStr(v, buf, &len);
    RET(0, newStr(s, len));
    return 1;
}

NAT(nativeTonumber) {
    Value v = ARG(0);
    double base = isNil(ARG(1)) ? 10 : toNum(ARG(1), "tonumber base must be a number");
    if (base != 10) {
        Str *s = checkStr(v, "tonumber with a base expects a string");
        char *end;
        long l = strtol(s->data, &end, (int)base);
        RET(0, (end != s->data && *end == 0) ? num((double)l) : NIL);
        return 1;
    }
    double d;
    RET(0, coerce(v, &d) ? num(d) : NIL);
    return 1;
}

// next(t, k): array part, then hash slots, skipping nil-valued entries.
NAT(nativeNext) {
    Table *t = checkTab(ARG(0), "next expects a table");
    Value k = ARG(1);
    uint32_t at = 0;
    if (!isNil(k)) {
        double d = isNum(k) ? asNum(k) : 0;
        uint32_t ai = (uint32_t)d;
        if (ai >= 1 && (double)ai == d && ai <= t->asize) {
            at = ai;
        } else {
            if (!t->node) { RET(0, NIL); return 1; }
            uint32_t slot = (uint32_t)(findNode(t->node, t->hmask, normKey(k)) - t->node) + 1;
            for (; slot <= t->hmask; slot++) {
                Node *n = &t->node[slot];
                if (isNil(n->key) || isNil(n->val)) continue;
                RET(0, n->key);
                RET(1, n->val);
                return 2;
            }
            RET(0, NIL);
            return 1;
        }
    }
    for (; at < t->asize; at++) {
        if (isNil(t->arr[at])) continue;
        RET(0, num(at + 1));
        RET(1, t->arr[at]);
        return 2;
    }
    if (t->node) {
        for (uint32_t slot = 0; slot <= t->hmask; slot++) {
            Node *n = &t->node[slot];
            if (isNil(n->key) || isNil(n->val)) continue;
            RET(0, n->key);
            RET(1, n->val);
            return 2;
        }
    }
    RET(0, NIL);
    return 1;
}

NAT(nativeSetmetatable) {
    Table *t = checkTab(ARG(0), "setmetatable expects a table");
    if (t->tflags & TB_FROZEN) fail("attempt to set a metatable on a frozen table");
    Value meta = ARG(1);
    t->meta = isNil(meta) ? NULL : checkTab(meta, "metatable must be a table or nil");
    gcBarrier(&t->head, meta);
    RET(0, obj(t));
    return 1;
}

NAT(nativeGetmetatable) {
    Value v = ARG(0);
    Table *meta = isKind(v, O_TAB) ? ((Table *)asObj(v))->meta : NULL;
    RET(0, meta ? obj(meta) : NIL);
    return 1;
}

// error(message, level): the thrown value is passed through unchanged, which is
// the VM's long-standing contract (pcall returns exactly what was raised).  The
// level argument is accepted for compatibility and ignored; source positions
// are carried by the traceback, not by rewriting caller-visible messages.
NAT(nativeError) {
    (void)ret;
    throwValue(ARG(0));
    return 0;
}

NAT(nativePcall) {
    if (nargs < 1) fail("pcall expects a function");
    Value fn = args[0];
    int callNargs = nargs - 1;

    int capacity = G.nativeRetCap;
    if (capacity < 2) fail("too many results");
    int innerCap = capacity - 1;

    jmp_buf jb, *prev = G.errJmp;
    Value *savedTop = G.top;
    int savedFrames = G.nframes;
    int savedDepth = G.callDepth;
    size_t savedScratch = ljScratchDepth();
    G.errJmp = &jb;
    if (setjmp(jb)) {
        G.errJmp = prev;
        closeUpvals(savedTop);
        G.top = savedTop;
        G.nframes = savedFrames;
        G.frame = savedFrames ? &G.frames[savedFrames - 1] : NULL;
        G.callDepth = savedDepth;
        ljScratchRestore(savedScratch);
        RET(0, FALSE);
        RET(1, G.errValue);
        return 2;
    }
    callDepthEnter();
    int got = callBound(fn, args + 1, callNargs, ret + 1, -1, innerCap);
    callDepthLeave();
    G.errJmp = prev;
    ljScratchRestore(savedScratch);
    RET(0, TRUE);
    return got + 1;
}

NAT(nativeUnpack) {
    Table *t = checkTab(ARG(0), "unpack expects a table");
    double i = isNil(ARG(1)) ? 1 : toNum(ARG(1), "unpack index must be a number");
    double j = isNil(ARG(2)) ? tabLen(t) : toNum(ARG(2), "unpack index must be a number");
    int cap = G.nativeRetCap;
    if (cap < 0) cap = 0;
    int got = 0;
    for (; i <= j; i++) {
        if (got >= cap) fail("too many results");
        RET(got++, tabGet(t, num(i)));
    }
    return got;
}

NAT(nativeSelect) {
    if (nargs < 1) fail("select expects an index");
    Value iv = args[0];
    if (isKind(iv, O_STR) && ((Str *)asObj(iv))->len == 1 &&
        ((Str *)asObj(iv))->data[0] == '#') {
        RET(0, num((double)(nargs - 1)));
        return 1;
    }
    double d = toNum(iv, "select index must be a number");
    int n = nargs - 1;
    if (d < 0) d = (double)n + d + 1;
    if (d < 1 || d > (double)n + 1) fail("select index out of range");
    int first = (int)d;
    int count = n - first + 1;
    if (count < 0) count = 0;
    if (count > G.nativeRetCap) fail("too many results");
    for (int i = 0; i < count; i++) RET(i, args[first + i]);
    return count;
}

static inline double argNum(Value v, const char *what) {
    return isNum(v) ? asNum(v) : toNum(v, what);
}

NAT(nativeStringSub) {
    Str *s = checkStr(ARG(0), "string.sub expects a string");
    double len = s->len;
    double i = isNil(ARG(1)) ? 1 : argNum(ARG(1), "string.sub expects a number");
    double j = isNil(ARG(2)) ? -1 : argNum(ARG(2), "string.sub expects a number");
    if (i < 0) i = len + i + 1;
    if (j < 0) j = len + j + 1;
    if (i < 1) i = 1;
    if (j > len) j = len;
    RET(0, j < i ? newStr("", 0) : newStr(s->data + (int)i - 1, (uint32_t)(j - i + 1)));
    return 1;
}

NAT(nativeStringByte) {

    Str *s = checkStr(ARG(0), "string.byte expects a string");
    double i = isNil(ARG(1)) ? 1 : argNum(ARG(1), "string.byte expects a number");
    double j = isNil(ARG(2)) ? i : argNum(ARG(2), "string.byte expects a number");
    if (i < 0) i = s->len + i + 1;
    if (j < 0) j = s->len + j + 1;
    if (i < 1) i = 1;
    if (j > s->len) j = s->len;
    int cap = G.nativeRetCap;
    if (cap < 0) cap = 0;
    int got = 0;
    for (; i <= j; i++) {
        if (got >= cap) fail("too many results");
        RET(got++, num((uint8_t)s->data[(int)i - 1]));
    }
    return got;
}

NAT(nativeStringChar) {
    char buf[LJ_NRET];
    int len = nargs > LJ_NRET ? LJ_NRET : nargs;
    for (int i = 0; i < len; i++) buf[i] = (char)(int)toNum(args[i], "string.char expects numbers");
    RET(0, newStr(buf, (uint32_t)len));
    return 1;
}

static double floorMod(double a, double b) { return a - floor(a / b) * b; }

static double concatIndex(Value v) {
    double d;
    if (!coerce(v, &d)) fail("table.concat index expects a number");
    return floorMod(d - floorMod(d, 1), 4294967296);
}

static void concatAppend(char **buf, uint64_t *len, uint64_t *cap, const char *src, uint32_t n) {
    if (*len + n > *cap) {
        uint64_t next = *cap;
        while (next < *len + n) next *= 2;
        char *grown = realloc(*buf, (size_t)next);
        if (!grown) fail("out of memory");
        *buf = grown;
        *cap = next;
    }
    memcpy(*buf + *len, src, n);
    *len += n;
}

// Pattern scans for the Lua matcher; class ranges arrive packed as byte pairs.
static int packedMatch(const uint8_t *r, uint32_t pairs, uint8_t b, int negated) {
    int hit = 0;
    for (uint32_t i = 0; i < pairs * 2; i += 2)
        if (b >= r[i] && b <= r[i + 1]) { hit = 1; break; }
    return negated ? !hit : hit;
}
static const char *findBytes(const char *h, size_t hn, const char *n, size_t nn) {
    if (!nn) return h;
    if (nn > hn) return NULL;
    const char *p = h, *end = h + hn;
    while ((size_t)(end - p) >= nn) {
        p = memchr(p, (unsigned char)n[0], (size_t)(end - p) - nn + 1);
        if (!p) return NULL;
        if (nn == 1 || memcmp(p + 1, n + 1, nn - 1) == 0) return p;
        p++;
    }
    return NULL;
}
static uint32_t runLength(const uint8_t *d, uint32_t len, uint32_t from,
                          int quant, int neg, const uint8_t *r, uint32_t pairs) {
    uint32_t i = from;
    while (i <= len && packedMatch(r, pairs, d[i - 1], neg)) i++;
    if (quant == 3 && i == from) return 0;
    return i - from;
}
// First match of one item at or after `from`; 0 when there is none.
static int scanItem(const uint8_t *d, uint32_t len, uint32_t from, int quant,
                    int neg, const uint8_t *r, uint32_t pairs, int anchored,
                    uint32_t *f, uint32_t *t) {
    uint32_t pos = from;
    for (;;) {
        if (quant == 2 || quant == 3) {
            uint32_t n = runLength(d, len, pos, quant, neg, r, pairs);
            if (quant == 3 && n == 0) {
                if (anchored) return 0;
                if (++pos > len) return 0;
                continue;
            }
            *f = pos; *t = pos + n - 1; return 1;
        }
        if (pos > len) return 0;
        if (packedMatch(r, pairs, d[pos - 1], neg)) { *f = *t = pos; return 1; }
        if (anchored) return 0;
        pos++;
    }
}
static int scanMode(const char *m, uint32_t len) {
    static const char *const names[] = {
        "plain", "run", "pos", "str", "gmatch", "gsubitem", "gsubliteral"
    };
    for (int i = 0; i < 7; i++)
        if (strlen(names[i]) == len && memcmp(m, names[i], len) == 0) return i;
    return -1;
}
NAT(nativeStringScan) {
    if (!isKind(ARG(0), O_STR)) fail("string._scan: a mode string expected");
    Str *m = asObj(ARG(0));
    int mode = scanMode(m->data, m->len);
    if (mode == 4 && nargs == 6) {                       // gmatch token
        Str *s = checkStr(ARG(1), "string.gmatch expects a string");
        uint32_t from = (uint32_t)argNum(ARG(2), "string.gmatch expects a number");
        int quant = (int)argNum(ARG(3), "string.gmatch expects a number");
        int neg = (int)argNum(ARG(4), "string.gmatch expects a number");
        Str *packed = checkStr(ARG(5), "string._scan expects ranges");
        if (from < 1) from = 1;
        if (from > s->len + 1) return 0;
        uint32_t f, t;
        if (!scanItem((const uint8_t *)s->data, s->len, from, quant, neg,
                      (const uint8_t *)packed->data, packed->len / 2, 0, &f, &t))
            return 0;
        RET(0, newStr(s->data + f - 1, t >= f ? t - f + 1 : 0));
        RET(1, num(t >= f ? (double)t + 1 : (double)f + 1));
        return 2;
    }
    if (mode == 0 && nargs == 4) {                       // plain
        Str *s = checkStr(ARG(1), "string.find expects a string");
        Str *p = checkStr(ARG(2), "string.find expects a string");
        double init = argNum(ARG(3), "string.find expects a number");
        if (!(init >= 1)) init = 1;
        if (!(init <= (double)s->len + 1)) return 0;
        uint32_t i = (uint32_t)init;
        if (!p->len) { RET(0, num(i)); RET(1, num((double)i - 1)); return 2; }
        if (p->len > s->len - i + 1) return 0;
        const char *base = s->data + i - 1;
        const char *hit = findBytes(base, s->len - i + 1, p->data, p->len);
        if (!hit) return 0;
        double from = (double)i + (double)(hit - base);
        RET(0, num(from));
        RET(1, num(from + (double)p->len - 1));
        return 2;
    }
    if (mode == 1 && nargs == 6) {                       // run at a position
        Str *s = checkStr(ARG(1), "string._scan expects a string");
        uint32_t from = (uint32_t)argNum(ARG(2), "string._scan expects a number");
        int quant = (int)argNum(ARG(3), "string._scan expects a number");
        int neg = (int)argNum(ARG(4), "string._scan expects a number");
        Str *packed = checkStr(ARG(5), "string._scan expects ranges");
        if (from < 1) from = 1;
        uint32_t n = 0;
        if (from <= s->len + 1)
            n = runLength((const uint8_t *)s->data, s->len, from, quant, neg,
                          (const uint8_t *)packed->data, packed->len / 2);
        if (quant == 3 && n == 0) return 0;
        RET(0, num(from));
        RET(1, num((double)(from + n) - 1));
        return 2;
    }
    if ((mode == 2 || mode == 3) && nargs == 7) {        // find position / text
        Str *s = checkStr(ARG(1), "string._scan expects a string");
        uint32_t from = (uint32_t)argNum(ARG(2), "string._scan expects a number");
        int quant = (int)argNum(ARG(3), "string._scan expects a number");
        int neg = (int)argNum(ARG(4), "string._scan expects a number");
        Str *packed = checkStr(ARG(5), "string._scan expects ranges");
        int anchored = (int)argNum(ARG(6), "string._scan expects a number");
        if (from < 1) from = 1;
        uint32_t f, t;
        if (!scanItem((const uint8_t *)s->data, s->len, from, quant, neg,
                      (const uint8_t *)packed->data, packed->len / 2, anchored, &f, &t))
            return 0;
        if (mode == 3) {
            RET(0, newStr(s->data + f - 1, t >= f ? t - f + 1 : 0));
            return 1;
        }
        RET(0, num(f));
        RET(1, num(t));
        return 2;
    }
    if (mode == 5 && nargs == 7) {                       // gsub, one byte item
        Str *s = checkStr(ARG(1), "string.gsub expects a string");
        Str *rep = checkStr(ARG(2), "string.gsub expects a string");
        Str *packed = checkStr(ARG(3), "string._scan expects ranges");
        int neg = (int)argNum(ARG(4), "string._scan expects a number");
        int anchored = (int)argNum(ARG(5), "string._scan expects a number");
        double limit = argNum(ARG(6), "string.gsub expects a number");
        if (limit == 0) { RET(0, obj(s)); RET(1, num(0)); return 2; }
        const uint8_t *d = (const uint8_t *)s->data, *r = (const uint8_t *)packed->data;
        uint32_t pairs = packed->len / 2, len = s->len;
        uint64_t outLen = 0, cap = (uint64_t)len + 16;
        char *out = malloc((size_t)cap);
        if (!out) fail("out of memory");
        uint32_t count = 0, pos = 1;
        while (pos <= len) {
            if ((double)count == limit) break;
            if (packedMatch(r, pairs, d[pos - 1], neg)) {
                if (rep->len) concatAppend(&out, &outLen, &cap, rep->data, rep->len);
                count++;
            } else if (anchored) break;
            else concatAppend(&out, &outLen, &cap, s->data + pos - 1, 1);
            pos++;
        }
        if (pos <= len) concatAppend(&out, &outLen, &cap, s->data + pos - 1, len - pos + 1);
        if (outLen > 0xFFFFFFFFu) fail("out of memory");
        Value result = newStr(out, (uint32_t)outLen);
        free(out);
        RET(0, result);
        RET(1, num((double)count));
        return 2;
    }
    if (mode == 6 && nargs == 5) {                       // gsub, literal
        Str *s = checkStr(ARG(1), "string.gsub expects a string");
        Str *lit = checkStr(ARG(2), "string.gsub expects a string");
        Str *rep = checkStr(ARG(3), "string.gsub expects a string");
        double limit = argNum(ARG(4), "string.gsub expects a number");
        if (!lit->len) fail("string._scan: empty literal");
        if (limit == 0) { RET(0, obj(s)); RET(1, num(0)); return 2; }
        uint64_t outLen = 0, cap = (uint64_t)s->len + 16;
        char *out = malloc((size_t)cap);
        if (!out) fail("out of memory");
        uint32_t count = 0, last = 1, scan = 1;
        while ((double)count != limit && scan <= s->len + 1 && lit->len <= s->len - scan + 1) {
            const char *base = s->data + scan - 1;
            const char *hit = findBytes(base, s->len - scan + 1, lit->data, lit->len);
            if (!hit) break;
            uint32_t from = scan + (uint32_t)(hit - base), to = from + lit->len - 1;
            if (from > last) concatAppend(&out, &outLen, &cap, s->data + last - 1, from - last);
            if (rep->len) concatAppend(&out, &outLen, &cap, rep->data, rep->len);
            count++; last = to + 1; scan = last;
        }
        if (last <= s->len) concatAppend(&out, &outLen, &cap, s->data + last - 1, s->len - last + 1);
        if (outLen > 0xFFFFFFFFu) fail("out of memory");
        Value result = newStr(out, (uint32_t)outLen);
        free(out);
        RET(0, result);
        RET(1, num((double)count));
        return 2;
    }
    fail("string._scan: bad mode or argument count");
    return 0;
}

NAT(nativeTableConcat) {
    Table *t = checkTab(ARG(0), "table.concat expects a table");
    char sepBuf[32];
    const char *separator = "";
    uint32_t separatorLength = 0;
    Value sep = ARG(1);
    if (isKind(sep, O_STR)) {
        Str *s = (Str *)asObj(sep);
        separator = s->data;
        separatorLength = s->len;
    } else if (!isNil(sep)) {
        separator = toStr(sep, sepBuf, &separatorLength);
    }

    double first = isNil(ARG(2)) ? 1 : concatIndex(ARG(2));
    double last = isNil(ARG(3)) ? tabLen(t) : concatIndex(ARG(3));

    uint64_t length = 0, capacity = 64;
    char *out = malloc((size_t)capacity);
    if (!out) fail("out of memory");
    char elemBuf[32];
    Value v;
    if (first >= 1 && last >= first && last <= (double)t->asize &&
        first == floor(first) && last == floor(last)) {
        uint32_t i = (uint32_t)first, end = (uint32_t)last;
        for (; i <= end; i++) {
            if (i != (uint32_t)first && separatorLength)
                concatAppend(&out, &length, &capacity, separator, separatorLength);
            v = t->arr[i - 1];
            const char *elem;
            uint32_t elemLength;
            if (isKind(v, O_STR)) {
                Str *s = (Str *)asObj(v);
                elem = s->data;
                elemLength = s->len;
            } else {
                elem = toStr(v, elemBuf, &elemLength);
                if (elemLength >= (uint32_t)sizeof elemBuf) elemLength = sizeof elemBuf - 1;
            }
            concatAppend(&out, &length, &capacity, elem, elemLength);
        }
    } else {
        double index = first;
        if (!(first > last)) {
            for (;;) {
                if (index != first && separatorLength)
                    concatAppend(&out, &length, &capacity, separator, separatorLength);
                v = tabGet(t, num(index));
                const char *elem;
                uint32_t elemLength;
                if (isKind(v, O_STR)) {
                    Str *s = (Str *)asObj(v);
                    elem = s->data;
                    elemLength = s->len;
                } else {
                    elem = toStr(v, elemBuf, &elemLength);
                    if (elemLength >= (uint32_t)sizeof elemBuf) elemLength = sizeof elemBuf - 1;
                }
                concatAppend(&out, &length, &capacity, elem, elemLength);
                index += 1;
                if (!(index <= last)) break;
            }
        }
    }
    if (length > 0xFFFFFFFFu) fail("out of memory");
    Value result = newStr(out, (uint32_t)length);
    free(out);
    RET(0, result);
    return 1;
}

NAT(nativeTableNew) {
    double arrayHint = isNil(ARG(0)) ? 0 : toNum(ARG(0), "table.new expects a number");
    double hashHint = isNil(ARG(1)) ? 0 : toNum(ARG(1), "table.new expects a number");
    RET(0, obj(newTablePrealloc(arrayHint > 0 ? (uint32_t)arrayHint : 0,
                                hashHint > 0 ? (uint32_t)hashHint : 0)));
    return 1;
}

NAT(nativeTableClone) {
    Table *t = checkTab(ARG(0), "table.clone expects a table");
    Table *copy = newTablePrealloc(t->asize, 0);
    if (t->asize) {
        memcpy(copy->arr, t->arr, t->asize * sizeof(Value));
        copy->asize = t->asize;
    }
    if (t->node) {
        for (uint32_t i = 0; i <= t->hmask; i++) {
            if (isNil(t->node[i].key) || isNil(t->node[i].val)) continue;
            tabSet(copy, t->node[i].key, t->node[i].val);
        }
    }
    copy->meta = t->meta;
    RET(0, obj(copy));
    return 1;
}

NAT(nativeTableSeal) {
    Table *t = checkTab(ARG(0), "table.seal expects a table");
    t->tflags |= TB_SEALED;
    RET(0, obj(t));
    return 1;
}

NAT(nativeTableFreeze) {
    Table *t = checkTab(ARG(0), "table.freeze expects a table");
    t->tflags |= TB_FROZEN;
    RET(0, obj(t));
    return 1;
}

NAT(nativeCollectGarbage) {
    Value opt = ARG(0);
    const char *what = "collect";
    if (!isNil(opt)) what = checkStr(opt, "collectgarbage expects a string")->data;
    if (strcmp(what, "collect") == 0) { gcCollect(); RET(0, num(0)); return 1; }
    if (strcmp(what, "count") == 0) {
        RET(0, num((double)gcTotalBytes() / 1024.0));
        return 1;
    }
    if (strcmp(what, "step") == 0) { gcCollect(); RET(0, TRUE); return 1; }
    fail("collectgarbage: invalid option");
}

// setIntrinsic(name, fn): the VM's recognition hooks for ISNEXT/ITERI.
NAT(nativeSetIntrinsic) {
    (void)ret;
    Str *name = checkStr(ARG(0), "setIntrinsic expects a string");
    if (strcmp(name->data, "ipairsAux") == 0) {
        G.ipairsAux = ARG(1);
        return 0;
    }
    if (strcmp(name->data, "next") == 0) {
        G.nextFn = ARG(1);
        return 0;
    }
    fail("setIntrinsic: unknown name");
}

static const struct { const char *lib, *name; NativeFn fn; } NATIVES[] = {
    { NULL, "type", nativeType },
    { NULL, "rawget", nativeRawget },
    { NULL, "rawset", nativeRawset },
    { NULL, "rawlen", nativeRawlen },
    { NULL, "rawequal", nativeRawequal },
    { NULL, "rawtostring", nativeTostring },
    { NULL, "tonumber", nativeTonumber },
    { NULL, "next", nativeNext },
    { NULL, "setmetatable", nativeSetmetatable },
    { NULL, "getmetatable", nativeGetmetatable },
    { NULL, "error", nativeError },
    { NULL, "pcall", nativePcall },
    { NULL, "unpack", nativeUnpack },
    { NULL, "select", nativeSelect },
    { NULL, "setIntrinsic", nativeSetIntrinsic },
    { "string", "sub", nativeStringSub },
    { NULL, "_scan", nativeStringScan },
    { "string", "byte", nativeStringByte },
    { "string", "char", nativeStringChar },
    { "table", "concat", nativeTableConcat },
    { "table", "new", nativeTableNew },
    { "table", "clone", nativeTableClone },
    { "table", "seal", nativeTableSeal },
    { "table", "freeze", nativeTableFreeze },
    { NULL, "collectgarbage", nativeCollectGarbage },
    { NULL, "load", nativeLoad },
    { NULL, "loadbc", nativeLoadBc },
    { "ffi", "lib", nativeFfiLib },
    { "ffi", "copy", nativeFfiCopy },
    { "ffi", "fill", nativeFfiFill },
    { "ffi", "fn", nativeFfiFn },
    { "ffi", "struct", nativeFfiStruct },
    { "ffi", "union", nativeFfiUnion },
    { "ffi", "array", nativeFfiArray },
    { "ffi", "gc", nativeFfiGc },
    { "ffi", "sizeof", nativeFfiSizeof },
    { "ffi", "alignof", nativeFfiAlignof },
    { "ffi", "offsetof", nativeFfiOffsetof },
    { "ffi", "typeof", nativeFfiTypeof },
    { "ffi", "string", nativeFfiString },
    { "ffi", "addr", nativeFfiAddr },
};

Value openLibs(void) {
    initMeta();
    strInternOOM();

    static const char *typeNames[7] = {
        "nil", "number", "boolean", "string", "table", "cdata", "function"
    };
    for (int i = 0; i < 7; i++) {
        ljTypeStrs[i] = str(typeNames[i]);
        gcRoot(&ljTypeStrs[i]);
    }
    for (int k = 0; k <= O_CDV; k++) ljObjTypeName[k] = ljTypeStrs[6];
    ljObjTypeName[O_STR] = ljTypeStrs[3];
    ljObjTypeName[O_TAB] = ljTypeStrs[4];
    ljObjTypeName[O_CD] = ljTypeStrs[5];
    ljObjTypeName[O_CDV] = ljTypeStrs[5];
    ljObjTypeName[O_CT] = ljTypeStrs[5];

    Table *ctypeMeta = newTable();
    Native *constructor = newNative(nativeNewCdata);
    tabSet(ctypeMeta, str("__call"), obj(constructor));
    ctypeMetaTab = obj(ctypeMeta);
    gcRoot(&ctypeMetaTab);
    ctInitBuiltins();

    Table *prims = newTable();
    for (size_t i = 0; i < sizeof NATIVES / sizeof *NATIVES; i++) {
        Native *fn = newNative(NATIVES[i].fn);
        Table *dst = prims;
        Value key;
        if (NATIVES[i].lib) {
            key = str(NATIVES[i].lib);
            Value lib = tabGet(prims, key);
            if (!isKind(lib, O_TAB)) { lib = obj(newTable()); tabSet(prims, key, lib); }
            dst = (Table *)asObj(lib);
        }
        key = str(NATIVES[i].name);
        tabSet(dst, key, obj(fn));
        if (!NATIVES[i].lib && !strcmp(NATIVES[i].name, "next")) G.nextFn = obj(fn);
    }
    Value ffiLib = tabGet(prims, str("ffi"));
    for (int i = 0; i < ctBuiltinCount(); i++)
        tabSet((Table *)asObj(ffiLib), str(ctBuiltinName(i)), obj((void *)ctBuiltin(i)));

#if LJ_OS_WINDOWS
    Value osName = str("windows");
#elif LJ_OS_MACOS
    Value osName = str("macos");
#elif LJ_OS_ANDROID
    Value osName = str("android");
#elif LJ_OS_WASI
    Value osName = str("wasi");
#else
    Value osName = str("linux");
#endif
    tabSet((Table *)asObj(ffiLib), str("os"), osName);

#if LJ_ARCH_X86_64
    Value arch = str("x86_64");
#elif LJ_ARCH_AARCH64
    Value arch = str("aarch64");
#elif LJ_ARCH_RISCV64
    Value arch = str("riscv64");
#else
    Value arch = str("wasm32");
#endif
    tabSet((Table *)asObj(ffiLib), str("arch"), arch);
    ljOpenVmTable();
    return obj(prims);
}
