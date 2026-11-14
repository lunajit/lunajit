// lj — the C natives behind the standard library.
//
// openLibs builds the primitive table passed to the stdlib chunk.  Nothing in
// it is published as a global by C; src/stdlib/init.lua decides what becomes
// public.  The ffi natives live in ffi_natives.c (phase 4 consolidates them).

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "cdata.h"
#include "lj.h"

// The old fixed native result bound; retained as a local buffer size, not a
// result limit (nativeRetCap states the real capacity at each call).
#define LJ_NRET 256

int nativeFfiUnion(Value *args, int nargs, Value *ret);
int nativeFfiArrayType(Value *args, int nargs, Value *ret);

Value ljTypeStrs[7];
Value ljObjTypeName[O_CDV + 1];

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

NAT(nativeStringScan) {
    Str *s = checkStr(ARG(0), "string.gmatch expects a string");
    double fromNum = argNum(ARG(1), "string.gmatch expects a number");
    int quantifier = (int)argNum(ARG(2), "string.gmatch expects a number");
    int negated = (int)argNum(ARG(3), "string.gmatch expects a number");
    uint8_t lo = (uint8_t)(int)argNum(ARG(4), "string.gmatch expects a number");
    uint8_t hi = (uint8_t)(int)argNum(ARG(5), "string.gmatch expects a number");
    uint32_t len = s->len;
    uint32_t pos = (uint32_t)fromNum;
    const uint8_t *data = (const uint8_t *)s->data;
    while (pos <= len + 1) {
        uint32_t start = pos, i = start;
        if (negated) {
            while (i <= len) {
                uint8_t b = data[i - 1];
                if (b >= lo && b <= hi) break;
                i++;
            }
        } else {
            while (i <= len) {
                uint8_t b = data[i - 1];
                if (b < lo || b > hi) break;
                i++;
            }
        }
        uint32_t run = i - start;
        if (quantifier == 3 && run == 0) { pos = start + 1; continue; }
        RET(0, newStr(s->data + (start - 1), run));
        RET(1, num(run > 0 ? (double)i : (double)i + 1));
        return 2;
    }
    return 0;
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
    double index = first;
    if (!(first > last)) {
        for (;;) {
            if (index != first && separatorLength)
                concatAppend(&out, &length, &capacity, separator, separatorLength);
            Value v = tabGet(t, num(index));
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

NAT(nativeGcInfo) {
    (void)args; (void)nargs;
    RET(0, num((double)(gcTotalBytes() / 1024)));
    return 1;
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
    { NULL, "gcinfo", nativeGcInfo },
    { NULL, "load", nativeLoad },
    { NULL, "loadbc", nativeLoadBc },
    { "ffi", "lib", nativeFfiLib },
    { "ffi", "copy", nativeFfiCopy },
    { "ffi", "fill", nativeFfiFill },
    { "ffi", "fn", nativeFfiFn },
    { "ffi", "struct", nativeFfiStruct },
    { "ffi", "union", nativeFfiUnion },
    { "ffi", "arraytype", nativeFfiArrayType },
    { "ffi", "gc", nativeFfiGc },
    { "ffi", "sizeof", nativeFfiSizeof },
    { "ffi", "string", nativeFfiString },
    { "ffi", "addr", nativeFfiAddr },
#if LJ_FFI_COMPAT
    { "ffi", "_ctypeof", nativeFfiCTypeof },
    { "ffi", "_ctypeinfo", nativeFfiCTypeInfo },
    { "ffi", "_fieldoffset", nativeFfiFieldOffset },
#endif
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
    gcPushRoot(prims);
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
    tabSet((Table *)asObj(ffiLib), str("_compat_enabled"), boo(LJ_FFI_COMPAT));
    gcPopRoot();
    return obj(prims);
}
