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
#include "meta.h"
#include "natives.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

#define NAT(name) static int name(Value *a, int n, Value *r)
#define ARG(i) ((i) < n ? a[i] : NIL)
#define RET(i, v) r[i] = (v)

// type(): the seven result strings are interned and immortal (the GC marks
// the intern table), so cache them once and return the same value every
// call — the interpreter's type(x) is the hot path the JIT compiles to a
// bit test over the tag, and re-interning "number"/"string"/... per call
// costs a hash + probe + memcmp each time.
static Value typeStrs[7];
static bool typeStrsInit;

NAT(natType) {
    if (!typeStrsInit) {
        typeStrsInit = true;
        typeStrs[0] = newStr("nil", 3);
        typeStrs[1] = newStr("number", 6);
        typeStrs[2] = newStr("boolean", 7);
        typeStrs[3] = newStr("string", 6);
        typeStrs[4] = newStr("table", 5);
        typeStrs[5] = newStr("cdata", 5);
        typeStrs[6] = newStr("function", 8);
    }
    int k;
    Value v = ARG(0);
    if (isNum(v)) k = 1;
    else if (v == TRUE || v == FALSE) k = 2;
    else if (isKind(v, O_STR)) k = 3;
    else if (isKind(v, O_TAB)) k = 4;
    else if (isKind(v, O_CD) || isKind(v, O_CT)) k = 5;
    else if (!isNil(v)) k = 6;
    else k = 0;
    RET(0, typeStrs[k]);
    return 1;
}

NAT(natRawget) { Table *t = checkTab(ARG(0), "rawget expects a table"); RET(0, tabGet(t, ARG(1))); return 1; }
NAT(natRawset) { Table *t = checkTab(ARG(0), "rawset expects a table"); tabSet(t, ARG(1), ARG(2)); RET(0, obj(t)); return 1; }
NAT(natRawlen) { Value v = ARG(0); RET(0, num(isKind(v, O_STR) ? ((Str *)asObj(v))->len : tabLen(checkTab(v, "rawlen expects a table or string")))); return 1; }
NAT(natRawequal) { RET(0, boo(ARG(0) == ARG(1))); return 1; }

NAT(natTostring) {
    char buf[32];
    uint32_t len;
    const char *s = toStr(ARG(0), buf, &len);
    // A string argument is already its own string: returning it directly
    // skips the intern lookup (hash + probe + memcmp) per call.
    if (isKind(ARG(0), O_STR)) { RET(0, ARG(0)); return 1; }
    RET(0, newStr(s, len));
    return 1;
}

NAT(natTonumber) {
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

// next(t, k): walks the array part, then the hash slots, skipping keys
// whose value is nil.
NAT(natNext) {
    Table *t = checkTab(ARG(0), "next expects a table");
    Value k = ARG(1);
    uint32_t i = 0;
    if (!isNil(k)) {
        double d = isNum(k) ? asNum(k) : 0;
        uint32_t ik = (uint32_t)d;
        if (ik >= 1 && (double)ik == d && ik <= t->alen) {
            i = ik;   // resume after this array slot
        } else {
            if (!t->cap) { RET(0, NIL); return 1; }
            uint32_t h = (uint32_t)(findSlot(t->slots, t->cap, normKey(k)) - t->slots) + 1;
            for (; h < t->cap; h++) {
                if (isNil(t->slots[h].key) || isNil(t->slots[h].val)) continue;
                RET(0, t->slots[h].key);
                RET(1, t->slots[h].val);
                return 2;
            }
            RET(0, NIL);
            return 1;
        }
    }
    for (; i < t->alen; i++) {
        if (isNil(t->arr[i])) continue;
        RET(0, num(i + 1));
        RET(1, t->arr[i]);
        return 2;
    }
    for (uint32_t h = 0; h < t->cap; h++) {
        if (isNil(t->slots[h].key) || isNil(t->slots[h].val)) continue;
        RET(0, t->slots[h].key);
        RET(1, t->slots[h].val);
        return 2;
    }
    RET(0, NIL);
    return 1;
}

NAT(natSetmetatable) {
    Table *t = checkTab(ARG(0), "setmetatable expects a table");
    if (t->flags & TB_FROZEN) fail("attempt to set a metatable on a frozen table");
    Value mt = ARG(1);
    Table *m = isNil(mt) ? NULL : checkTab(mt, "metatable must be a table or nil");
    t->meta = m;
    RET(0, obj(t));
    return 1;
}

NAT(natGetmetatable) {
    Value v = ARG(0);
    Table *t = isKind(v, O_TAB) ? ((Table *)asObj(v))->meta : NULL;
    RET(0, t ? obj(t) : NIL);
    return 1;
}

NAT(natError) { (void)n; (void)r; throwValue(ARG(0)); return 0; }

NAT(natPcall) {
    if (n < 1) fail("pcall expects a function");
    Value fn = a[0];
    Value args[REGS];
    int nargs = n - 1;
    if (nargs > REGS) fail("too many arguments");
    for (int i = 0; i < nargs; i++) args[i] = a[i + 1];

    jmp_buf jb, *prev = errJmp;
    size_t savedStack = stackTop;
    ErrFrame *savedFrames = errTop;
    errJmp = &jb;
    if (setjmp(jb)) {
        errJmp = prev;
        // The traceback frames the unwound frames pushed are dead too.
        errTop = savedFrames;
        // Frames above savedStack are dead.  Their register references are
        // abandoned rather than released: open upvalues may still point into
        // those slots, and a leak beats a dangling pointer until the
        // collector can trace them.
        stackTop = savedStack;
        RET(0, FALSE);
        RET(1, errValue);
        return 2;
    }
    int got = call(fn, args, nargs, r + 1, NRET - 1);
    errJmp = prev;
    RET(0, TRUE);
    return got + 1;
}

NAT(natUnpack) {
    Table *t = checkTab(ARG(0), "unpack expects a table");
    double i = isNil(ARG(1)) ? 1 : toNum(ARG(1), "unpack index must be a number");
    double j = isNil(ARG(2)) ? tabLen(t) : toNum(ARG(2), "unpack index must be a number");
    int got = 0;
    for (; i <= j && got < NRET; i++) RET(got++, tabGet(t, num(i)));
    return got;
}

NAT(natSub) {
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

NAT(natByte) {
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

NAT(natChar) {
    char buf[NRET];
    int len = n > NRET ? NRET : n;
    for (int i = 0; i < len; i++) buf[i] = (char)(int)toNum(a[i], "string.char expects numbers");
    RET(0, newStr(buf, (uint32_t)len));
    return 1;
}

// table.new(n, h?): preallocates a table's array and hash parts, so a loop
// that fills n entries never reallocates (LuaJIT-compatible hint).
NAT(natTableNew) {
    double dn = isNil(ARG(0)) ? 0 : toNum(ARG(0), "table.new expects a number");
    double dh = isNil(ARG(1)) ? 0 : toNum(ARG(1), "table.new expects a number");
    uint32_t an = dn > 0 ? (uint32_t)dn : 0;
    uint32_t ah = dh > 0 ? (uint32_t)dh : 0;
    RET(0, obj(newTableSized(an, ah)));
    return 1;
}

// table.clone(t): a shallow copy — the same keys and values, and the same
// metatable.  The copy is fresh and mutable (flags are not carried over), so
// cloning is also the way to thaw a sealed or frozen table.  One native call
// from compiled code; the JIT can later specialize it — copy into a
// preallocated shape, or elide the allocation when the clone is dead.
NAT(natTableClone) {
    Table *t = checkTab(ARG(0), "table.clone expects a table");
    Table *c = newTable();
    if (t->alen) {
        uint32_t cap = 1;
        while (cap < t->alen) cap *= 2;
        Value *arr = malloc(cap * sizeof(Value));
        if (!arr) fail("out of memory");
        gcSideAlloc((size_t)cap * sizeof(Value));
        memcpy(arr, t->arr, t->alen * sizeof(Value));
        for (uint32_t i = t->alen; i < cap; i++) arr[i] = NIL;
        c->arr = arr;
        c->acap = cap;
        c->alen = t->alen;
    }
    for (uint32_t i = 0; i < t->cap; i++) {
        if (isNil(t->slots[i].key) || isNil(t->slots[i].val)) continue;
        tabSet(c, t->slots[i].key, t->slots[i].val);
    }
    c->meta = t->meta;
    RET(0, obj(c));
    return 1;
}

// table.seal(t): fixes the table's shape — existing keys stay writable (and
// deletable back to a nil value), but no new key can be added.  Returns t.
NAT(natTableSeal) {
    Table *t = checkTab(ARG(0), "table.seal expects a table");
    t->flags |= TB_SEALED;
    RET(0, obj(t));
    return 1;
}

// table.freeze(t): fully immutable — every store fails, and setmetatable is
// refused.  Returns t.
NAT(natTableFreeze) {
    Table *t = checkTab(ARG(0), "table.freeze expects a table");
    t->flags |= TB_FROZEN;
    RET(0, obj(t));
    return 1;
}

Value toBytecode(Value src, Value name, Value *err) {
    Str *s = asObj(src);
    if (s->len >= 4 && !memcmp(s->data, "ljb2", 4)) return src;
    // Source needs the compiler bundle; bytecode never does.  Loading it here
    // instead of at startup is what lets a program that only ever loads .ljbc
    // skip inflating it altogether.
    loadCompilerBundle();
    if (isNil(compilerFn)) { *err = str("not an lj bytecode chunk"); return NIL; }
    Value args[2] = { src, name }, out[2] = { NIL, NIL };
    // The compiler runs Lua helpers (lexer/parser/codegen) that call the
    // stdlib; those helpers must not recursively become hot and compile
    // themselves while they compile this chunk — the same guard the JIT
    // uses for its own compiles.
    jitCompiling++;
    call(compilerFn, args, 2, out, 2);
    jitCompiling--;
    if (!isKind(out[0], O_STR)) {
        *err = isNil(out[1]) ? str("compilation failed") : out[1];
        return NIL;
    }
    return out[0];
}

// load(str, name?): turns an ljbc chunk or source into a callable function.
NAT(natLoad) {
    checkStr(ARG(0), "load expects a string");
    Value err = NIL;
    Value bc = toBytecode(ARG(0), ARG(1), &err);
    if (isNil(bc)) { RET(0, NIL); RET(1, err); return 2; }
    // Rooted for the whole load: readProto allocates (and can collect) while
    // reading the image out of this string, and the string is reachable only
    // through a C local until the closure below is returned.
    gcPushRoot(asObj(bc));
    Str *b = asObj(bc);
    Reader rd = { (const uint8_t *)b->data + 4, (const uint8_t *)b->data + b->len };
    Proto *proto = readProto(&rd);
    // readProto roots the proto only until it returns, and newClosure allocates:
    // the closure that would own the proto does not exist yet, so without this
    // a collection here frees the proto (and its code array) that the caller is
    // about to run.  tagProto then walks the constants, so it stays rooted
    // across that too.
    gcPushRoot(proto);
    Closure *cl = newClosure(proto);
    tagProto(proto, "=(load)");
    gcPopRoot();
    gcPopRoot();   // the bytecode string
    RET(0, obj(cl));
    return 1;
}

static int natFfiBind(Value *a, int n, Value *r);

// ffi.lib(name?, defs?): opens a library and returns a table of bound
// functions. `name` is nil/"c" for the process, or a library name ("m"
// resolves to libm.so/libm.dylib). defs maps names to { args, ret }.
NAT(natFfiLib) {
    Value nv = ARG(0);
    int hi = ffiOpen(isNil(nv) ? NULL : checkStr(nv, "ffi.lib expects a library name")->data);

    Table *lib = newTable();
    Value k = str("__h");
    tabSet(lib, k, num(hi));
    Native *bind = gcAlloc(sizeof(Native), O_NAT);
    bind->fn = natFfiBind;
    k = str("bind");
    tabSet(lib, k, obj(bind));

    Value defs = ARG(1);
    if (!isNil(defs)) {
        Table *d = checkTab(defs, "ffi.lib defs must be a table");
        for (uint32_t i = 0; i < d->cap; i++) {
            Slot s = d->slots[i];
            if (isKind(s.key, O_STR) && (isKind(s.val, O_TAB) || isKind(s.val, O_CT)))
                ffiDefInto(ffiHandles[hi], lib, s.key, s.val);
        }
    }
    RET(0, obj(lib));
    return 1;
}

// lib:bind(name, args, ret): binds a single function into the table and
// returns it. All type parsing happens here, never at call time.
NAT(natFfiBind) {
    Table *lib = checkTab(ARG(0), "bind must be called as lib:bind(name, args, ret)");
    Value hk = str("__h");
    Value hv = tabGet(lib, hk);
    if (!isNum(hv)) fail("ffi: bind on something that is not an ffi library");
    Str *name = checkStr(ARG(1), "ffi: bind expects a function name");
    Table *argsT = isNil(ARG(2)) ? NULL : checkTab(ARG(2), "ffi: bind args must be a table");
    Value f = ffiBind(ffiHandles[(int)asNum(hv)], name->data, argsT, ARG(3));
    tabSet(lib, ARG(1), f);
    r[0] = f;
    return 1;
}

// ffi.fn(args, ret?): a function-pointer type. args is an array of type
// specs (names or ctypes), ret a type spec (nil is void). Calling the type
// with a code pointer (a ptr cdata or a raw address) returns a callable
// function — this is how JIT-compiled code becomes callable.
NAT(natFfiFn) {
    Table *argsT = isNil(ARG(0)) ? NULL : checkTab(ARG(0), "ffi.fn args must be a table");
    int nargs = argsT ? (int)tabLen(argsT) : 0;
    if (nargs > 255) fail("ffi.fn: too many arguments");
    CType *ct = gcAllocZeroed(sizeof(CType), O_CT);
    ct->ct = CT_FN;
    ct->nfields = (uint16_t)nargs;
    ct->size = 8;
    ct->align = 8;
    ct->fields = NULL;
    ct->base = NULL;
    ct->sig = malloc((size_t)nargs + 1);
    if (!ct->sig) fail("out of memory");
    ct->sig[0] = (uint8_t)ffiTypeSpec(ARG(1));
    for (int i = 0; i < nargs; i++)
        ct->sig[i + 1] = (uint8_t)ffiTypeSpec(tabGet(argsT, num(i + 1)));
    RET(0, obj(ct));
    return 1;
}

static void ffiAddField(CField *fields, int *nf, Str *name, Value ty) {
    if (*nf == 64) fail("ffi.struct: too many fields");
    fields[*nf].name = name;
    fields[*nf].type = ctypeOf(ty);
    fields[*nf].offset = 0;
    (*nf)++;
}

// ffi.struct(spec): a new struct ctype. spec is a list of {name, type}
// tables; type is a ctype value.
NAT(natFfiStruct) {
    ctInitBuiltins();
    CField fields[64];
    int nf = 0;
    Table *t = checkTab(ARG(0), "ffi.struct expects a list of {name, type} tables");
    int len = (int)tabLen(t);
    for (int i = 1; i <= len; i++) {
        Table *et = checkTab(tabGet(t, num(i)), "ffi.struct: entries must be {name, type} tables");
        Str *nm = checkStr(tabGet(et, num(1)), "ffi.struct: a field name must be a string");
        ffiAddField(fields, &nf, nm, tabGet(et, num(2)));
    }

    // C layout rules: each field aligned to its type, the struct to the max.
    uint32_t off = 0, align = 1;
    for (int i = 0; i < nf; i++) {
        uint32_t fa = fields[i].type->align;
        off = (off + fa - 1) & ~(fa - 1);
        fields[i].offset = off;
        off += fields[i].type->size;
        if (fa > align) align = fa;
    }

    CType *st = gcAllocZeroed(sizeof(CType), O_CT);
    st->ct = CT_STRUCT;
    st->nfields = (uint16_t)nf;
    st->align = align;
    st->size = (off + align - 1) & ~(align - 1);
    st->base = NULL;
    st->sig = NULL;
    st->fields = malloc((size_t)(nf ? nf : 1) * sizeof(CField));
    if (!st->fields) fail("out of memory");
    memcpy(st->fields, fields, (size_t)nf * sizeof(CField));
    RET(0, obj(st));
    return 1;
}

// The __call behind every ctype. Scalars take a value; structs an optional
// initializer table (or a cdata of the same type, copied). Three special
// cases: void cannot be constructed, a function type called with a code
// pointer returns a callable function, and a ptr type called with a type
// returns a refined ptr type (or itself when called with no arguments).
NAT(natCdataNew) {
    if (!isKind(ARG(0), O_CT)) fail("attempt to call a non-ctype value");
    const CType *ct = asObj(ARG(0));
    Value init = ARG(1);
    if (ct->ct == CT_VOID || ct->ct == CT_STR || ct->ct == CT_BOOL)
        fail("ffi: this type is only valid in function signatures");
    if (ct->ct == CT_FN) {
        void *p = valueToPtr(init);
        if (!p) fail("ffi: a function type expects a code pointer");
        FFun *f = gcAllocZeroed(sizeof(FFun) + ct->nfields, O_FFN);
        f->fn = p;
        f->ret = ct->sig[0];
        f->nargs = ct->nfields;
        memcpy(f->args, ct->sig + 1, ct->nfields);
        r[0] = obj(f);
        return 1;
    }
    if (ct->ct == CT_PTR) {
        if (n == 1) { r[0] = ARG(0); return 1; }   // ffi.ptr() is ffi.ptr
        if (isKind(init, O_CT)) {
            // Refined pointer type: ffi.ptr(ffi.u8) is a pointer to u8.
            CType *p = gcAllocZeroed(sizeof(CType), O_CT);
            p->ct = CT_PTR;
            p->size = 8;
            p->align = 8;
            p->fields = NULL;
            p->sig = NULL;
            p->base = ctypeOf(init);
            r[0] = obj(p);
            return 1;
        }
    }
    Value v = newCdata(ct);
    CData *c = asObj(v);
    if (ct->ct == CT_STRUCT) {
        if (isNil(init)) { r[0] = v; return 1; }
        if (isKind(init, O_CD) && ((CData *)asObj(init))->ct == ct) {
            memcpy(c->data, ((CData *)asObj(init))->data, ct->size);
            r[0] = v;
            return 1;
        }
        Table *t = checkTab(init, "a struct constructor expects a table or cdata");
        for (uint32_t i = 0; i < t->alen; i++) {
            if (isNil(t->arr[i])) continue;
            if (!cdataSet(c, num(i + 1), t->arr[i])) fail("ffi: unknown struct field in constructor");
        }
        for (uint32_t i = 0; i < t->cap; i++) {
            if (isNil(t->slots[i].key) || isNil(t->slots[i].val)) continue;
            if (!cdataSet(c, t->slots[i].key, t->slots[i].val)) fail("ffi: unknown struct field in constructor");
        }
        r[0] = v;
        return 1;
    }
    if (!isNil(init)) cdataInit(c, init);
    r[0] = v;
    return 1;
}

// ffi.gc(cdata, finalizer or nil): arms or disarms a finalizer.  The
// finalizer is any callable — typically an ffi function such as libc.free,
// but a Lua function works too.  It runs deferred, at a safe point after
// the cdata becomes unreachable, and receives the cdata.
NAT(natFfiGc) {
    if (!isKind(ARG(0), O_CD)) fail("ffi.gc expects a cdata");
    CData *c = asObj(ARG(0));
    Value fin = ARG(1);
    if (!isNil(fin) && !isKind(fin, O_CLO) && !isKind(fin, O_NAT) && !isKind(fin, O_FFN))
        fail("ffi.gc: the finalizer must be a function or nil");
    gcSet(&c->fin, fin);
    RET(0, ARG(0));
    return 1;
}

// ffi.copy(dst, src, len): raw memcpy through pointers. dst is any writable
// pointer (a cdata's payload counts); src may also be a string.
NAT(natFfiCopy) {
    void *dst = valueToPtr(ARG(0));
    void *src = valueToPtr(ARG(1));
    size_t len = (size_t)toNum(ARG(2), "ffi.copy expects a length");
    if (!dst || !src) fail("ffi.copy cannot use a null pointer");
    memcpy(dst, src, len);
    RET(0, ARG(0));
    return 1;
}

// ffi.fill(dst, len, byte?): raw memset through a pointer; byte defaults to 0.
NAT(natFfiFill) {
    void *dst = valueToPtr(ARG(0));
    size_t len = (size_t)toNum(ARG(1), "ffi.fill expects a length");
    int byte = isNil(ARG(2)) ? 0 : (int)toNum(ARG(2), "ffi.fill expects a byte");
    if (!dst) fail("ffi.fill cannot use a null pointer");
    memset(dst, byte, len);
    RET(0, ARG(0));
    return 1;
}

// ffi.addr(x): the address of a heap object as a pointer cdata. The JIT
// reads bound foreign functions through it when compiling calls.
NAT(natFfiAddr) {
    if (!isObj(ARG(0))) fail("ffi.addr expects an object");
    RET(0, newPtrCdata(asObj(ARG(0))));
    return 1;
}

// ffi.jitbind(fn, fallback): marks a struct cdata as a JIT-compiled function
// and stores the interpreted closure it falls back to. The first cdata bound
// registers its struct type: from then on the VM's call() runs fn.code
// directly and the GC traces fn.fallback.
NAT(natJitBind) {
    if (!isKind(ARG(0), O_CD)) fail("ffi.jitbind expects a struct cdata");
    CData *c = asObj(ARG(0));
    if (c->ct->ct != CT_STRUCT || c->ct->size < sizeof(Jit))
        fail("ffi.jitbind expects the jit function struct (code, fallback, consts, calls, bails)");
    if (!isKind(ARG(1), O_CLO)) fail("ffi.jitbind expects a closure as the fallback");
    if (!jitType) jitType = c->ct;
    else if (c->ct != jitType)
        fail("ffi.jitbind: a different struct type is already registered as the jit type");
    ((Jit *)c->data)->fallback = ARG(1);
    RET(0, ARG(0));
    return 1;
}

// jit.rt(): the addresses of the VM helpers generated code calls (the
// jitRt* functions in interp.c), as pointer cdata in a table. The Lua-side
// jit reads them once and bakes them into the machine code it emits.
NAT(natJitRt) {
    (void)a; (void)n;
    Table *t = newTable();
    tabSet(t, str("gettab"), newPtrCdata((void *)jitRtGettab));
    tabSet(t, str("settab"), newPtrCdata((void *)jitRtSettab));
    tabSet(t, str("newtab"), newPtrCdata((void *)jitRtNewtab));
    tabSet(t, str("concat"), newPtrCdata((void *)jitRtConcat));
    tabSet(t, str("len"), newPtrCdata((void *)jitRtLen));
    tabSet(t, str("pow"), newPtrCdata((void *)jitRtPow));
    tabSet(t, str("globals"), newPtrCdata((void *)jitRtGlobals));
    // The interned metamethod names (vm/meta.c).  Generated code needs
    // mmName[MM_INDEX] to look up `__index` itself, and the name of the
    // symbol is the only thing that ties the two sides together.
    tabSet(t, str("mmname"), newPtrCdata((void *)mmName));
    // The direct self-call in generated code checks the profiler flag, so
    // that a profile run measures the generic call path instead.  It is a
    // live flag, so the address is what is published, not a copy.
    tabSet(t, str("profenabled"), newPtrCdata((void *)&profEnabled));
    tabSet(t, str("str"), newPtrCdata((void *)newStr));
    tabSet(t, str("call"), newPtrCdata((void *)jitRtCall));
    tabSet(t, str("vararg"), newPtrCdata((void *)jitRtVararg));
    tabSet(t, str("vpack"), newPtrCdata((void *)jitRtVarargPack));
    tabSet(t, str("setlist"), newPtrCdata((void *)jitRtSetlist));
    tabSet(t, str("setlistk"), newPtrCdata((void *)jitRtSetlistK));
    tabSet(t, str("newrec"), newPtrCdata((void *)jitRtNewrec));
    tabSet(t, str("closure"), newPtrCdata((void *)jitRtClosure));
    tabSet(t, str("close"), newPtrCdata((void *)jitRtClose));
    tabSet(t, str("ptrbox"), newPtrCdata((void *)jitRtPtrbox));
    tabSet(t, str("strbox"), newPtrCdata((void *)jitRtStrbox));
    RET(0, obj(t));
    return 1;
}

// jit.on()/jit.off(): without an argument, turn the JIT's hot counters and
// machine-code dispatch on and off for before/after benchmark comparisons.
// jit.off(fn) permanently blacklists one Lua closure from automatic JIT
// compilation; this is used by implementation code that must stay interpreted.
// The jit bundle republishes these on the Lua-side jit table.
// `jit.missing` -- see openLibs.  Loads the bundle (once) and looks the key up
// again; a key the bundle never defines still comes back nil, which is the
// same answer the caller would have got before.
NAT(natJitIndex) {
    loadJitBundle();
    Value m = tabGet(asObj(globals), str("jit"));
    r[0] = isKind(m, O_TAB) ? tabGet(asObj(m), ARG(1)) : NIL;
    return 1;
}

NAT(natJitOn) { (void)a; (void)n; (void)r; jitSetEnabled(1); return 0; }
NAT(natJitOff) {
    (void)r;
    if (n > 0 && isKind(ARG(0), O_CLO)) {
        // Blacklist this one function's proto: the compiled code and the
        // hot counter are shared by every closure of it.
        Proto *p = ((Closure *)asObj(ARG(0)))->proto;
        p->jit = FALSE;
        p->region = FALSE;
        p->region2 = FALSE;
        return 0;
    }
    jitSetEnabled(0);
    return 0;
}

// loadbc(src, name?): like load, but returns the ljbc image instead of a
// callable chunk. The JIT compiles machine code from these bytes.
NAT(natLoadBc) {
    checkStr(ARG(0), "loadbc expects a string");
    Value err = NIL;
    Value bc = toBytecode(ARG(0), ARG(1), &err);
    if (isNil(bc)) { RET(0, NIL); RET(1, err); return 2; }
    RET(0, bc);
    return 1;
}

// ffi.sizeof(ctype or cdata): the byte size.
NAT(natFfiSizeof) {
    (void)n;
    Value v = ARG(0);
    if (isKind(v, O_CT)) { RET(0, num(((CType *)asObj(v))->size)); return 1; }
    if (isKind(v, O_CD)) { RET(0, num(((CData *)asObj(v))->ct->size)); return 1; }
    fail("ffi.sizeof expects a ctype or cdata");
    return 0;
}

// ffi.string(ptr, len?): turns raw memory into an lj string. Without len the
// bytes up to the first NUL are used.
NAT(natFfiString) {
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
    { NULL, "type", natType },
    { NULL, "rawget", natRawget },
    { NULL, "rawset", natRawset },
    { NULL, "rawlen", natRawlen },
    { NULL, "rawequal", natRawequal },
    { NULL, "rawtostring", natTostring },
    { NULL, "tonumber", natTonumber },
    { NULL, "next", natNext },
    { NULL, "setmetatable", natSetmetatable },
    { NULL, "getmetatable", natGetmetatable },
    { NULL, "error", natError },
    { NULL, "pcall", natPcall },
    { NULL, "unpack", natUnpack },
    { "string", "sub", natSub },
    { "string", "byte", natByte },
    { "string", "char", natChar },
    { "table", "new", natTableNew },
    { "table", "clone", natTableClone },
    { "table", "seal", natTableSeal },
    { "table", "freeze", natTableFreeze },
    { NULL, "load", natLoad },
    { NULL, "loadbc", natLoadBc },
    { "ffi", "lib", natFfiLib },
    { "ffi", "copy", natFfiCopy },
    { "ffi", "fill", natFfiFill },
    { "jit", "on", natJitOn },
    { "jit", "off", natJitOff },
    { "jit", "rt", natJitRt },
    { "ffi", "jitbind", natJitBind },
    { "ffi", "fn", natFfiFn },
    { "ffi", "struct", natFfiStruct },
    { "ffi", "gc", natFfiGc },
    { "ffi", "sizeof", natFfiSizeof },
    { "ffi", "string", natFfiString },
    { "ffi", "addr", natFfiAddr },
};

Value openLibs(void) {
    initMeta();

    // Ctypes share a metatable whose only entry is the constructor __call.
    Table *cm = newTable();
    Native *ctor = gcAlloc(sizeof(Native), O_NAT);
    ctor->fn = natCdataNew;
    Value k = str("__call");
    tabSet(cm, k, obj(ctor));
    ctypeMetaTab = obj(cm);
    gcRoot(&ctypeMetaTab);
    ctInitBuiltins();

    Table *g = newTable();
    for (size_t i = 0; i < sizeof NATIVES / sizeof *NATIVES; i++) {
        Native *fn = gcAlloc(sizeof(Native), O_NAT);
        fn->fn = NATIVES[i].fn;
        Table *dst = g;
        if (NATIVES[i].lib) {
            k = str(NATIVES[i].lib);
            Value lib = tabGet(g, k);
            if (!isKind(lib, O_TAB)) { lib = obj(newTable()); tabSet(g, k, lib); }
            dst = asObj(lib);
        }
        k = str(NATIVES[i].name);
        tabSet(dst, k, obj(fn));
    }

    // `jit` is a native table (on/off/rt) that the embedded jit bundle adds to
    // when it loads.  The bundle is loaded on demand, so the parts that only
    // exist once it has run -- jit.iscompiled, jit.watch, ... -- have to be
    // reachable on a program that has not got anything hot yet.  __index pulls
    // it in, so `jit.iscompiled(f)` works whether or not f ever compiled.
    k = str("jit");
    Value jitLib = tabGet(g, k);
    if (isKind(jitLib, O_TAB)) {
        Table *jm = newTable();
        Native *idx = gcAlloc(sizeof(Native), O_NAT);
        idx->fn = natJitIndex;
        tabSet(jm, str("__index"), obj(idx));
        ((Table *)asObj(jitLib))->meta = jm;   // a metatable, not a `__metatable` field
    }

    // The built-in types live in the ffi table: ffi.u64, ffi.ptr, ...
    k = str("ffi");
    Value ffiLib = tabGet(g, k);
    for (int i = 0; i < ctBuiltinCount(); i++) {
        k = str(ctBuiltinName(i));
        tabSet(asObj(ffiLib), k, obj((void *)ctBuiltin(i)));
    }

    // ffi.os names the host operating system.
#if defined(_WIN32)
    Value os = str("windows");
#elif defined(__APPLE__)
    Value os = str("macos");
#else
    Value os = str("linux");
#endif
    k = str("os");
    tabSet(asObj(ffiLib), k, os);
    return obj(g);
}
