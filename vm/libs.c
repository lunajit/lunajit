// lj — the core natives, the primitive table, and its setup.
//
// The ffi and jit natives live in ffi_natives.c and jit_natives.c; load and
// loadbc in load.c.  Every native is registered in one table here.

#include <stdlib.h>
#include <string.h>

#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "interp.h"
#include "meta.h"
#include "natives.h"
#include "natives_internal.h"
#include "platform.h"
#include "strings.h"
#include "tables.h"
#include "value.h"

// The seven result strings are interned and immortal, so cache them once.
static Value typeStrs[7];
static bool typeStrsReady;

NAT(nativeType) {
    if (!typeStrsReady) {
        typeStrsReady = true;
        typeStrs[0] = newStr("nil", 3);
        typeStrs[1] = newStr("number", 6);
        typeStrs[2] = newStr("boolean", 7);
        typeStrs[3] = newStr("string", 6);
        typeStrs[4] = newStr("table", 5);
        typeStrs[5] = newStr("cdata", 5);
        typeStrs[6] = newStr("function", 8);
    }
    int typeIndex;
    Value v = ARG(0);
    if (isNum(v)) typeIndex = 1;
    else if (v == TRUE || v == FALSE) typeIndex = 2;
    else if (isKind(v, O_STR)) typeIndex = 3;
    else if (isKind(v, O_TAB)) typeIndex = 4;
    else if (isKind(v, O_CD) || isKind(v, O_CT)) typeIndex = 5;
    else if (!isNil(v)) typeIndex = 6;
    else typeIndex = 0;
    RET(0, typeStrs[typeIndex]);
    return 1;
}

NAT(nativeRawget) { Table *t = checkTab(ARG(0), "rawget expects a table"); RET(0, tabGet(t, ARG(1))); return 1; }
NAT(nativeRawset) { Table *t = checkTab(ARG(0), "rawset expects a table"); tabSet(t, ARG(1), ARG(2)); RET(0, obj(t)); return 1; }
NAT(nativeRawlen) {
    Value v = ARG(0);
    RET(0, num(isKind(v, O_STR) ? ((Str *)asObj(v))->len
                               : tabLen(checkTab(v, "rawlen expects a table or string"))));
    return 1;
}
NAT(nativeRawequal) {
    Value x = ARG(0), y = ARG(1);
    // Same IEEE rule as ==: -0.0 equals 0.0 and NaN is unequal.  Everything
    // else keeps raw NaN-boxed identity (interned strings included).
    RET(0, boo(isNum(x) && isNum(y) ? asNum(x) == asNum(y) : x == y));
    return 1;
}

NAT(nativeTostring) {
    char buf[32];
    uint32_t len;
    const char *s = toStr(ARG(0), buf, &len);
    // A string argument is already its own string.
    if (isKind(ARG(0), O_STR)) { RET(0, ARG(0)); return 1; }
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

// next(t, k): walks the array part, then the hash slots, skipping keys whose
// value is nil.
NAT(nativeNext) {
    Table *t = checkTab(ARG(0), "next expects a table");
    Value k = ARG(1);
    uint32_t at = 0;
    if (!isNil(k)) {
        double d = isNum(k) ? asNum(k) : 0;
        uint32_t arrayIndex = (uint32_t)d;
        if (arrayIndex >= 1 && (double)arrayIndex == d && arrayIndex <= t->alen) {
            at = arrayIndex;   // resume after this array slot
        } else {
            if (!t->cap) { RET(0, NIL); return 1; }
            uint32_t slot = (uint32_t)(findSlot(t->slots, t->cap, normKey(k)) - t->slots) + 1;
            for (; slot < t->cap; slot++) {
                if (isNil(t->slots[slot].key) || isNil(t->slots[slot].val)) continue;
                RET(0, t->slots[slot].key);
                RET(1, t->slots[slot].val);
                return 2;
            }
            RET(0, NIL);
            return 1;
        }
    }
    for (; at < t->alen; at++) {
        if (isNil(t->arr[at])) continue;
        RET(0, num(at + 1));
        RET(1, t->arr[at]);
        return 2;
    }
    for (uint32_t slot = 0; slot < t->cap; slot++) {
        if (isNil(t->slots[slot].key) || isNil(t->slots[slot].val)) continue;
        RET(0, t->slots[slot].key);
        RET(1, t->slots[slot].val);
        return 2;
    }
    RET(0, NIL);
    return 1;
}

NAT(nativeSetmetatable) {
    Table *t = checkTab(ARG(0), "setmetatable expects a table");
    if (t->flags & TB_FROZEN) fail("attempt to set a metatable on a frozen table");
    Value meta = ARG(1);
    t->meta = isNil(meta) ? NULL : checkTab(meta, "metatable must be a table or nil");
    RET(0, obj(t));
    return 1;
}

NAT(nativeGetmetatable) {
    Value v = ARG(0);
    Table *meta = isKind(v, O_TAB) ? ((Table *)asObj(v))->meta : NULL;
    RET(0, meta ? obj(meta) : NIL);
    return 1;
}

NAT(nativeError) { (void)nargs; (void)ret; throwValue(ARG(0)); return 0; }

NAT(nativePcall) {
    if (nargs < 1) fail("pcall expects a function");
    Value fn = args[0];
    Value callArgs[REGS];
    int callNargs = nargs - 1;
    if (callNargs > REGS) fail("too many arguments");
    for (int i = 0; i < callNargs; i++) callArgs[i] = args[i + 1];

    jmp_buf jb, *prev = errJmp;
    size_t savedStack = stackTop;
    ErrFrame *savedFrames = errTop;
    errJmp = &jb;
    if (setjmp(jb)) {
        errJmp = prev;
        // The traceback frames the unwound frames pushed are dead too.
        errTop = savedFrames;
        // Frames above savedStack are abandoned rather than released: open
        // upvalues may still point into those slots, and a leak beats a
        // dangling pointer.
        stackTop = savedStack;
        RET(0, FALSE);
        RET(1, errValue);
        return 2;
    }
    int got = call(fn, callArgs, callNargs, ret + 1, NRET - 1);
    errJmp = prev;
    RET(0, TRUE);
    return got + 1;
}

NAT(nativeUnpack) {
    Table *t = checkTab(ARG(0), "unpack expects a table");
    double i = isNil(ARG(1)) ? 1 : toNum(ARG(1), "unpack index must be a number");
    double j = isNil(ARG(2)) ? tabLen(t) : toNum(ARG(2), "unpack index must be a number");
    int got = 0;
    for (; i <= j && got < NRET; i++) RET(got++, tabGet(t, num(i)));
    return got;
}

NAT(nativeStringSub) {
    Str *s = checkStr(ARG(0), "string.sub expects a string");
    double len = s->len;
    double i = isNil(ARG(1)) ? 1 : toNum(ARG(1), "string.sub expects a number");
    double j = isNil(ARG(2)) ? -1 : toNum(ARG(2), "string.sub expects a number");
    if (i < 0) i = len + i + 1;
    if (j < 0) j = len + j + 1;
    if (i < 1) i = 1;
    if (j > len) j = len;
    RET(0, j < i ? newStr("", 0) : newStr(s->data + (int)i - 1, (uint32_t)(j - i + 1)));
    return 1;
}

// string._scan(subject, from, quantifier, negated, lo, hi): one token of a
// single-range gmatch class scan.
//
// `from` is a 1-based position, `quantifier` is 2 ('*') or 3 ('+'), `negated`
// is 1 for a `[^...]` item, and lo..hi is the item's byte range.  Returns the
// matched substring and the position after it, or no values when the scan has
// run past the subject.  This is internal (never published): src/stdlib/match.lua
// hands it to gmatch, whose Lua version of this scan is the hottest loop in the
// `strings` benchmark.
//
// The '+' case with an empty run advances one byte and rescans, exactly like
// matcher.lua's singleItemScanner; '*' reports an empty match there and still
// advances one byte.
NAT(nativeStringScan) {
    Str *s = checkStr(ARG(0), "string.gmatch expects a string");
    double fromNum = toNum(ARG(1), "string.gmatch expects a number");
    int quantifier = (int)toNum(ARG(2), "string.gmatch expects a number");
    int negated = (int)toNum(ARG(3), "string.gmatch expects a number");
    uint8_t lo = (uint8_t)(int)toNum(ARG(4), "string.gmatch expects a number");
    uint8_t hi = (uint8_t)(int)toNum(ARG(5), "string.gmatch expects a number");
    uint32_t len = s->len;
    uint32_t pos = (uint32_t)fromNum;
    const uint8_t *data = (const uint8_t *)s->data;
    // Past the subject's end: nothing left to scan.  `len + 1` is still a
    // position '*' reports an empty match at.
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
        if (quantifier == 3 && run == 0) {
            pos = start + 1;
            continue;
        }
        // The same string string.sub(subject, start, i - 1) would produce.
        RET(0, newStr(s->data + (start - 1), run));
        // A non-empty run ends at i - 1, so the next scan resumes at i; an
        // empty one must advance by a byte to make progress.
        RET(1, num(run > 0 ? (double)i : (double)i + 1));
        return 2;
    }
    return 0;
}

NAT(nativeStringByte) {
    Str *s = checkStr(ARG(0), "string.byte expects a string");
    double i = isNil(ARG(1)) ? 1 : toNum(ARG(1), "string.byte expects a number");
    double j = isNil(ARG(2)) ? i : toNum(ARG(2), "string.byte expects a number");
    if (i < 0) i = s->len + i + 1;
    if (j < 0) j = s->len + j + 1;
    if (i < 1) i = 1;
    if (j > s->len) j = s->len;
    int got = 0;
    for (; i <= j && got < NRET; i++) RET(got++, num((uint8_t)s->data[(int)i - 1]));
    return got;
}

NAT(nativeStringChar) {
    char buf[NRET];
    int len = nargs > NRET ? NRET : nargs;
    for (int i = 0; i < len; i++) buf[i] = (char)(int)toNum(args[i], "string.char expects numbers");
    RET(0, newStr(buf, (uint32_t)len));
    return 1;
}

// table.new(n, h?): preallocates the array and hash parts.
NAT(nativeTableNew) {
    double arrayHint = isNil(ARG(0)) ? 0 : toNum(ARG(0), "table.new expects a number");
    double hashHint = isNil(ARG(1)) ? 0 : toNum(ARG(1), "table.new expects a number");
    RET(0, obj(newTablePrealloc(arrayHint > 0 ? (uint32_t)arrayHint : 0,
                                hashHint > 0 ? (uint32_t)hashHint : 0)));
    return 1;
}

// table.clone(t): a shallow copy, with the metatable.  Flags are not carried
// over, so cloning also thaws a sealed or frozen table.
NAT(nativeTableClone) {
    Table *t = checkTab(ARG(0), "table.clone expects a table");
    Table *copy = newTablePrealloc(t->alen, 0);
    if (t->alen) {
        memcpy(copy->arr, t->arr, t->alen * sizeof(Value));
        copy->alen = t->alen;
    }
    for (uint32_t i = 0; i < t->cap; i++) {
        if (isNil(t->slots[i].key) || isNil(t->slots[i].val)) continue;
        tabSet(copy, t->slots[i].key, t->slots[i].val);
    }
    copy->meta = t->meta;
    RET(0, obj(copy));
    return 1;
}

// table.seal(t): existing keys stay writable, no new key can be added.
NAT(nativeTableSeal) {
    Table *t = checkTab(ARG(0), "table.seal expects a table");
    t->flags |= TB_SEALED;
    RET(0, obj(t));
    return 1;
}

// table.freeze(t): every store fails, and setmetatable is refused.
NAT(nativeTableFreeze) {
    Table *t = checkTab(ARG(0), "table.freeze expects a table");
    t->flags |= TB_FROZEN;
    RET(0, obj(t));
    return 1;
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
    { "string", "sub", nativeStringSub },
    // Internal, and never published: src/stdlib/init.lua passes raw._scan to
    // the match module for gmatch's single-range scanner.
    { NULL, "_scan", nativeStringScan },
    { "string", "byte", nativeStringByte },
    { "string", "char", nativeStringChar },
    { "table", "new", nativeTableNew },
    { "table", "clone", nativeTableClone },
    { "table", "seal", nativeTableSeal },
    { "table", "freeze", nativeTableFreeze },
    { NULL, "load", nativeLoad },
    { NULL, "loadbc", nativeLoadBc },
    { "ffi", "lib", nativeFfiLib },
    { "ffi", "copy", nativeFfiCopy },
    { "ffi", "fill", nativeFfiFill },
    { "jit", "on", nativeJitOn },
    { "jit", "off", nativeJitOff },
    { "jit", "rt", nativeJitRt },
    { "ffi", "jitbind", nativeJitBind },
    { "ffi", "fn", nativeFfiFn },
    { "ffi", "struct", nativeFfiStruct },
    { "ffi", "gc", nativeFfiGc },
    { "ffi", "sizeof", nativeFfiSizeof },
    { "ffi", "string", nativeFfiString },
    { "ffi", "addr", nativeFfiAddr },
};

Value openLibs(void) {
    initMeta();

    Table *ctypeMeta = newTable();
    Native *constructor = newNative(nativeNewCdata);
    tabSet(ctypeMeta, str("__call"), obj(constructor));
    ctypeMetaTab = obj(ctypeMeta);
    gcRoot(&ctypeMetaTab);
    ctInitBuiltins();

    Table *prims = newTable();
    // Rooted explicitly: while the table is being filled its only reference is
    // this C local, and every constructor below can collect.  The conservative
    // C-stack scan finds a spilled local on the native targets but cannot see
    // a wasm engine local, so a wasm collection here swept the primitives
    // table and the next tabSet freed a garbage slots pointer (WASM lane
    // report).  This is necessary on every target, not only wasm.
    gcPushRoot(prims);
    for (size_t i = 0; i < sizeof NATIVES / sizeof *NATIVES; i++) {
        Native *fn = newNative(NATIVES[i].fn);
        Table *dst = prims;
        Value key;
        if (NATIVES[i].lib) {
            key = str(NATIVES[i].lib);
            Value lib = tabGet(prims, key);
            if (!isKind(lib, O_TAB)) { lib = obj(newTable()); tabSet(prims, key, lib); }
            dst = asObj(lib);
        }
        key = str(NATIVES[i].name);
        tabSet(dst, key, obj(fn));
    }

    // The jit table is a native table (on/off/rt) that the bundle adds to when
    // it loads; __index pulls it in, so `jit.iscompiled(f)` works whether or not
    // f ever compiled.
    Value jitLib = tabGet(prims, str("jit"));
    if (isKind(jitLib, O_TAB)) {
        Table *jitMeta = newTable();
        Native *index = newNative(nativeJitIndex);
        tabSet(jitMeta, str("__index"), obj(index));
        ((Table *)asObj(jitLib))->meta = jitMeta;   // a metatable, not a `__metatable` field
    }

    Value ffiLib = tabGet(prims, str("ffi"));
    for (int i = 0; i < ctBuiltinCount(); i++)
        tabSet(asObj(ffiLib), str(ctBuiltinName(i)), obj((void *)ctBuiltin(i)));

#if LJ_OS_WINDOWS
    Value os = str("windows");
#elif LJ_OS_MACOS
    Value os = str("macos");
#elif LJ_OS_ANDROID
    Value os = str("android");
#elif LJ_OS_WASI
    Value os = str("wasi");
#else
    Value os = str("linux");
#endif
    tabSet(asObj(ffiLib), str("os"), os);

    // The target architecture, for packages and tests that must branch on the
    // running VM rather than on the build host (LuaJIT's ffi.arch).  A test
    // that runs machine code or asserts a register model has to know whether
    // LJ_VM is the x86-64 binary or a cross-run AArch64 one.
#if LJ_ARCH_X86_64
    Value arch = str("x86_64");
#elif LJ_ARCH_AARCH64
    Value arch = str("aarch64");
#elif LJ_ARCH_RISCV64
    Value arch = str("riscv64");
#else
    Value arch = str("wasm32");
#endif
    tabSet(asObj(ffiLib), str("arch"), arch);
    gcPopRoot();
    return obj(prims);
}
