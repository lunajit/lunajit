// lj — the core natives, the primitive table, and its setup.
//
// The ffi and jit natives live in ffi_natives.c and jit_natives.c; load and
// loadbc in load.c.  Every native is registered in one table here.

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "cdata.h"
#include "call.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "interp.h"
#include "meta.h"
#include "natives.h"
#include "natives_internal.h"
#include "platform.h"
#include "scratch.h"
#include "strings.h"
#include "tables.h"
#include "value.h"

// vm/natives_internal.h normally declares the public ffi natives, but these
// two are registered only here, so their prototypes live next to the table.
int nativeFfiArrayType(Value *args, int nargs, Value *ret);
int nativeFfiUnion(Value *args, int nargs, Value *ret);

// The collector's live-byte total (vm/gc_mark.c), for collectgarbage("count")
// and gcinfo.  Declared here rather than in gc.h: only these two natives need
// it.
size_t gcTotalBytes(void);

// vm/strings.c: interns the out-of-memory message early, so fail() can raise it
// without allocating.
void strInternOOM(void);

// The marshalling pool's nesting depth (vm/scratch_impl.h).  A throw out of a
// call longjmps past every scratchLeave it should have run, so pcall restores
// the depth it saw on entry; without that the pool's spill levels ratchet up on
// every caught error.
size_t scratchDepthSave(void);
void scratchDepthRestore(size_t depth);

// The seven result strings, interned once in openLibs and rooted there: the
// intern table is weak, so a static Value that the collector cannot see would
// be swept and the cached name would dangle.  Initialising them at start-up
// also removes a ready-check from every type() call -- the `type` benchmark
// makes two million of them.  Exported through vm/natives.h, where ljTypeName
// and the interpreter's folded type(v) paths read them inline.
Value ljTypeStrs[7];

// Object kind -> its name, copied from ljTypeStrs in openLibs.  Keyed by the
// kind byte the value already points at, so a type() of an object costs one
// load instead of kind -> index -> ljTypeStrs.  Strings, tables, cdata and
// ctypes have their own names; every other object kind (closure, native, proto,
// foreign function) is a "function".  The values are copies, so the names stay
// alive through the ljTypeStrs roots.
Value ljObjTypeName[O_UPV + 1];

NAT(nativeType) {
    RET(0, ljTypeName(ARG(0)));
    return 1;
}

// The address of the registered type() native, so a call site can check that
// the global it resolved is exactly this function before answering type(v)
// with ljTypeName.  The registration below names the same static function;
// there is no second definition that could drift from it.
NativeFn ljTypeNativeFn = nativeType;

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
    Value v = ARG(0);
    // __tostring used to be dispatched from src/stdlib/base.lua's Lua wrapper.
    // Moving it here routes it through call(), whose depth guard turns a
    // metamethod that calls tostring on itself into a catchable
    // "stack overflow" instead of a C-stack signal (P0-9), and it is the one
    // result of the metamethod, as in LuaJIT.
    Value handler = getmeta(v, MM_TOSTRING);
    if (!isFalsy(handler)) {
        Value arg = v, res = NIL;
        call(handler, &arg, 1, &res, 1);
        RET(0, res);
        return 1;
    }
    char buf[32];
    uint32_t len;
    const char *s = toStr(v, buf, &len);
    // A string argument is already its own string.
    if (isKind(v, O_STR)) { RET(0, v); return 1; }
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
    // An __index on _G can answer a global that has no entry of its own, so the
    // TYPEEQ cache must be dropped when the metatable changes.
    if (obj(t) == globals) globalsVersion++;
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
    int callNargs = nargs - 1;
    if (callNargs > REGS) fail("too many arguments");

    // The argument list goes in the marshalling pool, not a REGS-sized local:
    // every nested pcall would otherwise add 2 KB of C stack, and a chain deep
    // enough to matter is exactly the recursion the call-depth guard must catch
    // before the native stack runs out (P0-9).  The depth is restored on both
    // paths below.
    size_t savedScratch = scratchDepthSave();
    Scratch *argScratch = scratchEnter();
    Value *callArgs = argScratch->args;
    for (int i = 0; i < callNargs; i++) callArgs[i] = args[i + 1];

    // How many result slots this pcall's caller reserved.  The status takes
    // one, the callee gets the rest; the callee's values are filled in by
    // call() up to that capacity (P0-11).
    int capacity = nativeRetCap;
    if (capacity < 2) fail("too many results");
    int innerCap = capacity - 1;

    jmp_buf jb, *prev = errJmp;
    size_t savedStack = stackTop;
    ErrFrame *savedFrames = errTop;
    // The C-call guard and the compiled-frame upvalue registry have the same
    // problem: the unwind skips their normal bookkeeping.  Restore the depth
    // the protected call saw and close every machine-frame upvalue list
    // registered after this point (P0-5/P0-9).
    int savedDepth = callDepth;
    uint64_t savedJitOpens = jitOpenMark();
    uint64_t savedJitFrames = jitFrameMark();
    errJmp = &jb;
    if (setjmp(jb)) {
        errJmp = prev;
        // The traceback frames the unwound frames pushed are dead too.
        errTop = savedFrames;
        // Close the upvalues the abandoned frames still hold open.  They point
        // into slots that stackTop is about to give back, which the collector
        // stops scanning; leaving them open is the UAF P0-5 describes.
        closeUpvalsFrom(savedStack);
        jitOpenUnwind(savedJitOpens);
        // Machine frames entered after the boundary are abandoned; their
        // register ranges must stop being treated as live roots.
        jitFrameUnwind(savedJitFrames);
        stackTop = savedStack;
        scratchDepthRestore(savedScratch);
        callDepth = savedDepth;
        RET(0, FALSE);
        RET(1, errValue);
        return 2;
    }
    callDepthEnter();
    int got = call(fn, callArgs, callNargs, ret + 1, innerCap);
    callDepthLeave();
    errJmp = prev;
    scratchDepthRestore(savedScratch);
    RET(0, TRUE);
    return got + 1;
}

NAT(nativeUnpack) {
    Table *t = checkTab(ARG(0), "unpack expects a table");
    double i = isNil(ARG(1)) ? 1 : toNum(ARG(1), "unpack index must be a number");
    double j = isNil(ARG(2)) ? tabLen(t) : toNum(ARG(2), "unpack index must be a number");
    // The caller's frame decides how many results can exist here; no fixed
    // 64-value ceiling and no silent truncation (P0-11).
    int cap = nativeRetCap;
    if (cap < 0) cap = 0;
    int got = 0;
    for (; i <= j; i++) {
        if (got >= cap) fail("too many results");
        RET(got++, tabGet(t, num(i)));
    }
    return got;
}

// A number argument without the converter call: the matcher's scanner passes
// constants, so the common case is a plain number Value and toNum's coercion
// (numeric strings, cdata) only has to run for the unusual one.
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
    double fromNum = argNum(ARG(1), "string.gmatch expects a number");
    int quantifier = (int)argNum(ARG(2), "string.gmatch expects a number");
    int negated = (int)argNum(ARG(3), "string.gmatch expects a number");
    uint8_t lo = (uint8_t)(int)argNum(ARG(4), "string.gmatch expects a number");
    uint8_t hi = (uint8_t)(int)argNum(ARG(5), "string.gmatch expects a number");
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
    double i = isNil(ARG(1)) ? 1 : argNum(ARG(1), "string.byte expects a number");
    double j = isNil(ARG(2)) ? i : argNum(ARG(2), "string.byte expects a number");
    if (i < 0) i = s->len + i + 1;
    if (j < 0) j = s->len + j + 1;
    if (i < 1) i = 1;
    if (j > s->len) j = s->len;
    int cap = nativeRetCap;
    if (cap < 0) cap = 0;
    int got = 0;
    for (; i <= j; i++) {
        if (got >= cap) fail("too many results");
        RET(got++, num((uint8_t)s->data[(int)i - 1]));
    }
    return got;
}

NAT(nativeStringChar) {
    char buf[NRET];
    int len = nargs > NRET ? NRET : nargs;
    for (int i = 0; i < len; i++) buf[i] = (char)(int)toNum(args[i], "string.char expects numbers");
    RET(0, newStr(buf, (uint32_t)len));
    return 1;
}

// Lua's % for doubles: a - floor(a / b) * b, sign of the divisor.
static double floorMod(double a, double b) { return a - floor(a / b) * b; }

// The Lua `concatIndex` coercion: tonumber(value), then
// (value - value % 1) % 4294967296, so a negative or fractional index lands
// where the unsigned 32-bit cast put it.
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

// table.concat(elements, separator?, first?, last?): the range's values are
// read raw (a metatable's __index never runs) and rendered like rawtostring,
// then joined into one interned string.
//
// This used to be Lua in src/stdlib/table.lua, and half of the `strings`
// benchmark went through it: per element one native type() call to pick the
// rawtostring path and two ffi memcpy calls, each marshalling three arguments
// through a foreign call, plus a buffer metatable.  The whole join now runs
// here with one buffer, one toStr per non-string element, and one newStr.
NAT(nativeTableConcat) {
    Table *t = checkTab(ARG(0), "table.concat expects a table");

    // The separator is coerced once.  `separator ?? ""` means nil (or absent)
    // is the empty string; anything else that is not a string is rendered like
    // rawtostring did.
    char sepBuf[32];
    const char *separator = "";
    uint32_t separatorLength = 0;
    Value sep = ARG(1);
    if (isKind(sep, O_STR)) {
        Str *s = asObj(sep);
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
    // The same walk the interpreter's numeric for performs (vm/interp.c FPREP
    // and FLOOP), including its edge cases: the body is skipped only when the
    // initial `first > last` comparison holds, so a NaN bound still runs one
    // iteration, and the counter advances by one before the exit test.
    double index = first;
    if (!(first > last)) {
        for (;;) {
            if (index != first && separatorLength)
                concatAppend(&out, &length, &capacity, separator, separatorLength);
            Value v = tabGet(t, num(index));
            const char *elem;
            uint32_t elemLength;
            if (isKind(v, O_STR)) {
                Str *s = asObj(v);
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
    // A Str's length is 32 bits; the Lua buffer it replaces was bounded the
    // same way, by the allocation the realloc would have to satisfy.
    if (length > 0xFFFFFFFFu) fail("out of memory");
    Value result = newStr(out, (uint32_t)length);
    free(out);
    RET(0, result);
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

// collectgarbage(opt?): the collector's public control.  This collector is a
// stop-the-world mark-sweep without an incremental mode, so "step" performs one
// full collection and reports that a cycle finished; the reference
// implementation's "stop", "restart" and pause knobs have no equivalent and are
// rejected rather than silently ignored.  "count" is the live heap in
// kilobytes, the same number gcinfo reports.
NAT(nativeCollectGarbage) {
    Value opt = ARG(0);
    const char *what = "collect";
    if (!isNil(opt)) what = checkStr(opt, "collectgarbage expects a string")->data;
    if (strcmp(what, "collect") == 0) {
        gcCollect();
        RET(0, num(0));
        return 1;
    }
    if (strcmp(what, "count") == 0) {
        RET(0, num((double)gcTotalBytes() / 1024.0));
        return 1;
    }
    if (strcmp(what, "step") == 0) {
        gcCollect();
        RET(0, TRUE);
        return 1;
    }
    fail("collectgarbage: invalid option");
}

// gcinfo(): deprecated in Lua 5.1 but still present, in whole kilobytes.
NAT(nativeGcInfo) {
    (void)args; (void)nargs;
    RET(0, num((double)(gcTotalBytes() / 1024)));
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
    { "jit", "on", nativeJitOn },
    { "jit", "off", nativeJitOff },
    { "jit", "rt", nativeJitRt },
    { "ffi", "jitbind", nativeJitBind },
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
    // The collector's own out-of-memory error must be interned before the heap
    // can run out; after this, fail("out of memory") needs no allocation.
    strInternOOM();

    // The type() names, interned and rooted once: see typeStrs.
    static const struct { const char *name; uint8_t len; } typeNames[7] = {
        { "nil", 3 }, { "number", 6 }, { "boolean", 7 }, { "string", 6 },
        { "table", 5 }, { "cdata", 5 }, { "function", 8 },
    };
    for (int i = 0; i < 7; i++) {
        ljTypeStrs[i] = newStr(typeNames[i].name, typeNames[i].len);
        gcRoot(&ljTypeStrs[i]);
    }
    for (int k = 0; k <= O_UPV; k++) ljObjTypeName[k] = ljTypeStrs[6];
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
    // Rooted explicitly: while the table is being filled its only reference is
    // this C local, and every constructor below can collect.  The conservative
    // C-stack scan finds a spilled local on the native targets but cannot see
    // a wasm engine local, so a wasm collection here swept the primitives
    // table and the next tabSet freed a garbage slots pointer (WASM lane
    // report).  This is necessary on every target, not only wasm.
    gcPushRoot(prims);
    for (size_t i = 0; i < sizeof NATIVES / sizeof *NATIVES; i++) {
        Native *fn = newNative(NATIVES[i].fn);
        if (!strcmp(NATIVES[i].name, "pcall") || !strcmp(NATIVES[i].name, "unpack") ||
            !strcmp(NATIVES[i].name, "byte"))
            fn->flags |= NAT_RESULT_CAP;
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
    // The build's compatibility gate, so the Lua front-end loads its modules
    // only when the VM carries the matching introspection natives.
    tabSet(asObj(ffiLib), str("_compat_enabled"), boo(LJ_FFI_COMPAT));
    gcPopRoot();
    return obj(prims);
}
