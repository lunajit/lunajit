// lj — the C natives behind the stdlib.
//
// Natives read their arguments before writing results, because `ret` may
// overlap `args`.  They return at most NRET values.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "ffi.h"
#include "gc.h"
#include "interp.h"
#include "jitruntime.h"
#include "meta.h"
#include "natives.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

#define NAT(name) static int name(Value *args, int nargs, Value *ret)
#define ARG(i) ((i) < nargs ? args[i] : NIL)
#define RET(i, v) ret[i] = (v)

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
NAT(nativeRawequal) { RET(0, boo(ARG(0) == ARG(1))); return 1; }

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
    Table *copy = newTable();
    if (t->alen) {
        uint32_t cap = 1;
        while (cap < t->alen) cap *= 2;
        Value *arr = malloc(cap * sizeof(Value));
        if (!arr) fail("out of memory");
        gcSideAlloc((size_t)cap * sizeof(Value));
        memcpy(arr, t->arr, t->alen * sizeof(Value));
        for (uint32_t i = t->alen; i < cap; i++) arr[i] = NIL;
        copy->arr = arr;
        copy->acap = cap;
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

Value toBytecode(Value src, Value name, Value *err) {
    Str *s = asObj(src);
    if (s->len >= 4 && !memcmp(s->data, "ljb2", 4)) return src;
    // Loading the compiler here, rather than at startup, is what lets a program
    // that only ever loads .ljbc skip it.
    loadCompilerBundle();
    if (isNil(compilerFn)) { *err = str("not an lj bytecode chunk"); return NIL; }
    Value args[2] = { src, name }, out[2] = { NIL, NIL };
    // The compiler's helpers must not recursively become hot while they compile
    // this chunk.
    jitCompiling++;
    call(compilerFn, args, 2, out, 2);
    jitCompiling--;
    if (!isKind(out[0], O_STR)) {
        *err = isNil(out[1]) ? str("compilation failed") : out[1];
        return NIL;
    }
    return out[0];
}

NAT(nativeLoad) {
    checkStr(ARG(0), "load expects a string");
    Value err = NIL;
    Value bc = toBytecode(ARG(0), ARG(1), &err);
    if (isNil(bc)) { RET(0, NIL); RET(1, err); return 2; }
    // Rooted for the whole load: readProto allocates while reading the image out
    // of this string, which is reachable only through a C local until the
    // closure is returned.
    gcPushRoot(asObj(bc));
    Str *bytes = asObj(bc);
    Reader rd = { (const uint8_t *)bytes->data + 4, (const uint8_t *)bytes->data + bytes->len };
    Proto *proto = readProto(&rd);
    // readProto roots the proto only until it returns, and neither newClosure
    // nor tagProto's walk of the constants may collect it before it is owned.
    gcPushRoot(proto);
    Closure *cl = newClosure(proto);
    tagProto(proto, "=(load)");
    gcPopRoot();
    gcPopRoot();   // the bytecode string
    RET(0, obj(cl));
    return 1;
}

static int nativeFfiBind(Value *args, int nargs, Value *ret);

// ffi.lib(name?, defs?): opens a library and returns a table of bound functions.
NAT(nativeFfiLib) {
    Value name = ARG(0);
    int handle = ffiOpen(isNil(name) ? NULL : checkStr(name, "ffi.lib expects a library name")->data);

    Table *lib = newTable();
    Value key = str("__h");
    tabSet(lib, key, num(handle));
    Native *bind = gcAlloc(sizeof(Native), O_NAT);
    bind->fn = nativeFfiBind;
    key = str("bind");
    tabSet(lib, key, obj(bind));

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
NAT(nativeFfiFn) {
    Table *argTypes = isNil(ARG(0)) ? NULL : checkTab(ARG(0), "ffi.fn args must be a table");
    int nparams = argTypes ? (int)tabLen(argTypes) : 0;
    if (nparams > 255) fail("ffi.fn: too many arguments");
    CType *ctype = gcAllocZeroed(sizeof(CType), O_CT);
    ctype->ct = CT_FN;
    ctype->nfields = (uint16_t)nparams;
    ctype->size = 8;
    ctype->align = 8;
    ctype->fields = NULL;
    ctype->base = NULL;
    ctype->sig = malloc((size_t)nparams + 1);
    if (!ctype->sig) fail("out of memory");
    ctype->sig[0] = (uint8_t)ffiTypeSpec(ARG(1));
    for (int i = 0; i < nparams; i++)
        ctype->sig[i + 1] = (uint8_t)ffiTypeSpec(tabGet(argTypes, num(i + 1)));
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
NAT(nativeFfiStruct) {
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
NAT(nativeNewCdata) {
    if (!isKind(ARG(0), O_CT)) fail("attempt to call a non-ctype value");
    const CType *ctype = asObj(ARG(0));
    Value init = ARG(1);
    if (ctype->ct == CT_VOID || ctype->ct == CT_STR || ctype->ct == CT_BOOL)
        fail("ffi: this type is only valid in function signatures");
    if (ctype->ct == CT_FN) {
        void *code = valueToPtr(init);
        if (!code) fail("ffi: a function type expects a code pointer");
        FFun *fn = gcAllocZeroed(sizeof(FFun) + ctype->nfields, O_FFN);
        fn->fn = code;
        fn->ret = ctype->sig[0];
        fn->nargs = ctype->nfields;
        memcpy(fn->args, ctype->sig + 1, ctype->nfields);
        RET(0, obj(fn));
        return 1;
    }
    if (ctype->ct == CT_PTR) {
        if (nargs == 1) { RET(0, ARG(0)); return 1; }   // ffi.ptr() is ffi.ptr
        if (isKind(init, O_CT)) {
            // ffi.ptr(ffi.u8) is a pointer to u8.
            CType *refined = gcAllocZeroed(sizeof(CType), O_CT);
            refined->ct = CT_PTR;
            refined->size = 8;
            refined->align = 8;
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
        if (isKind(init, O_CD) && ((CData *)asObj(init))->ct == ctype) {
            memcpy(cdata->data, ((CData *)asObj(init))->data, ctype->size);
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
NAT(nativeFfiGc) {
    if (!isKind(ARG(0), O_CD)) fail("ffi.gc expects a cdata");
    CData *cdata = asObj(ARG(0));
    Value fin = ARG(1);
    if (!isNil(fin) && !isKind(fin, O_CLO) && !isKind(fin, O_NAT) && !isKind(fin, O_FFN))
        fail("ffi.gc: the finalizer must be a function or nil");
    gcSet(&cdata->fin, fin);
    RET(0, ARG(0));
    return 1;
}

// ffi.copy(dst, src, len): a raw memcpy through pointers.
NAT(nativeFfiCopy) {
    void *dst = valueToPtr(ARG(0));
    void *src = valueToPtr(ARG(1));
    size_t len = (size_t)toNum(ARG(2), "ffi.copy expects a length");
    if (!dst || !src) fail("ffi.copy cannot use a null pointer");
    memcpy(dst, src, len);
    RET(0, ARG(0));
    return 1;
}

// ffi.fill(dst, len, byte?): a raw memset through a pointer.
NAT(nativeFfiFill) {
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
NAT(nativeFfiAddr) {
    if (!isObj(ARG(0))) fail("ffi.addr expects an object");
    RET(0, newPtrCdata(asObj(ARG(0))));
    return 1;
}

// ffi.jitbind(fn, fallback): marks a struct cdata as a JIT-compiled function and
// stores the interpreted closure it falls back to.  The first cdata bound
// registers its struct type.
NAT(nativeJitBind) {
    if (!isKind(ARG(0), O_CD)) fail("ffi.jitbind expects a struct cdata");
    CData *cdata = asObj(ARG(0));
    if (cdata->ct->ct != CT_STRUCT || cdata->ct->size < sizeof(Jit))
        fail("ffi.jitbind expects the jit function struct (code, fallback, consts, calls, bails)");
    if (!isKind(ARG(1), O_CLO)) fail("ffi.jitbind expects a closure as the fallback");
    if (!jitType) jitType = cdata->ct;
    else if (cdata->ct != jitType)
        fail("ffi.jitbind: a different struct type is already registered as the jit type");
    ((Jit *)cdata->data)->fallback = ARG(1);
    RET(0, ARG(0));
    return 1;
}

// jit.rt(): the VM helper addresses generated code calls, baked into the machine
// code it emits.
NAT(nativeJitRt) {
    (void)args; (void)nargs;
    Table *rt = newTable();
    tabSet(rt, str("gettab"), newPtrCdata((void *)jitRtGettab));
    tabSet(rt, str("settab"), newPtrCdata((void *)jitRtSettab));
    tabSet(rt, str("newtab"), newPtrCdata((void *)jitRtNewtab));
    tabSet(rt, str("concat"), newPtrCdata((void *)jitRtConcat));
    tabSet(rt, str("len"), newPtrCdata((void *)jitRtLen));
    tabSet(rt, str("pow"), newPtrCdata((void *)jitRtPow));
    tabSet(rt, str("globals"), newPtrCdata((void *)jitRtGlobals));
    // The interned metamethod names: generated code looks up __index itself.
    tabSet(rt, str("mmname"), newPtrCdata((void *)mmName));
    // A live flag, not a copy: generated code's direct self-call checks it.
    tabSet(rt, str("profenabled"), newPtrCdata((void *)&profEnabled));
    tabSet(rt, str("str"), newPtrCdata((void *)newStr));
    tabSet(rt, str("call"), newPtrCdata((void *)jitRtCall));
    tabSet(rt, str("vararg"), newPtrCdata((void *)jitRtVararg));
    tabSet(rt, str("vpack"), newPtrCdata((void *)jitRtVarargPack));
    tabSet(rt, str("setlist"), newPtrCdata((void *)jitRtSetlist));
    tabSet(rt, str("setlistk"), newPtrCdata((void *)jitRtSetlistK));
    tabSet(rt, str("newrec"), newPtrCdata((void *)jitRtNewrec));
    tabSet(rt, str("closure"), newPtrCdata((void *)jitRtClosure));
    tabSet(rt, str("close"), newPtrCdata((void *)jitRtClose));
    tabSet(rt, str("ptrbox"), newPtrCdata((void *)jitRtPtrbox));
    tabSet(rt, str("strbox"), newPtrCdata((void *)jitRtStrbox));
    RET(0, obj(rt));
    return 1;
}

// jit.missing: __index of the jit table, which the bundle fills in on demand.
NAT(nativeJitIndex) {
    loadJitBundle();
    Value jitLib = tabGet(asObj(globals), str("jit"));
    RET(0, isKind(jitLib, O_TAB) ? tabGet(asObj(jitLib), ARG(1)) : NIL);
    return 1;
}

NAT(nativeJitOn) { (void)args; (void)nargs; (void)ret; jitSetEnabled(1); return 0; }
NAT(nativeJitOff) {
    (void)ret;
    if (nargs > 0 && isKind(ARG(0), O_CLO)) {
        // Blacklists one function: the compiled code and the hot counter are
        // shared by every closure of its proto.
        Proto *proto = ((Closure *)asObj(ARG(0)))->proto;
        proto->jit = FALSE;
        proto->region = FALSE;
        proto->region2 = FALSE;
        return 0;
    }
    jitSetEnabled(0);
    return 0;
}

// loadbc(src, name?): like load, but returns the ljbc image.
NAT(nativeLoadBc) {
    checkStr(ARG(0), "loadbc expects a string");
    Value err = NIL;
    Value bc = toBytecode(ARG(0), ARG(1), &err);
    if (isNil(bc)) { RET(0, NIL); RET(1, err); return 2; }
    RET(0, bc);
    return 1;
}

NAT(nativeFfiSizeof) {
    (void)nargs;
    Value v = ARG(0);
    if (isKind(v, O_CT)) { RET(0, num(((CType *)asObj(v))->size)); return 1; }
    if (isKind(v, O_CD)) { RET(0, num(((CData *)asObj(v))->ct->size)); return 1; }
    fail("ffi.sizeof expects a ctype or cdata");
    return 0;
}

// ffi.string(ptr, len?): raw memory as an lj string; without len, up to the
// first NUL.
NAT(nativeFfiString) {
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
    Native *constructor = gcAlloc(sizeof(Native), O_NAT);
    constructor->fn = nativeNewCdata;
    tabSet(ctypeMeta, str("__call"), obj(constructor));
    ctypeMetaTab = obj(ctypeMeta);
    gcRoot(&ctypeMetaTab);
    ctInitBuiltins();

    Table *prims = newTable();
    for (size_t i = 0; i < sizeof NATIVES / sizeof *NATIVES; i++) {
        Native *fn = gcAlloc(sizeof(Native), O_NAT);
        fn->fn = NATIVES[i].fn;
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
        Native *index = gcAlloc(sizeof(Native), O_NAT);
        index->fn = nativeJitIndex;
        tabSet(jitMeta, str("__index"), obj(index));
        ((Table *)asObj(jitLib))->meta = jitMeta;   // a metatable, not a `__metatable` field
    }

    Value ffiLib = tabGet(prims, str("ffi"));
    for (int i = 0; i < ctBuiltinCount(); i++)
        tabSet(asObj(ffiLib), str(ctBuiltinName(i)), obj((void *)ctBuiltin(i)));

#if defined(_WIN32)
    Value os = str("windows");
#elif defined(__APPLE__)
    Value os = str("macos");
#else
    Value os = str("linux");
#endif
    tabSet(asObj(ffiLib), str("os"), os);
    return obj(prims);
}
