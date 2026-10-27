// lj — the load/loadbc natives and the source-to-bytecode path.

#include <string.h>

#include "bytecode.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "interp.h"
#include "jitruntime.h"
#include "natives.h"
#include "natives_internal.h"
#include "strings.h"
#include "value.h"

static int hasImageMagic(const Str *s) {
    return s->len >= 4 && (!memcmp(s->data, "ljb2", 4) || !memcmp(s->data, "ljb3", 4));
}

// Compiles source to a bytecode image.  Split out of toBytecode so a caller
// that already knows the bytes are source can skip the magic test.
static Value compileSource(Value src, Value name, Value *err) {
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

Value toBytecode(Value src, Value name, Value *err) {
    Str *s = asObj(src);
    if (hasImageMagic(s)) return src;
    return compileSource(src, name, err);
}

// Reads one image behind a protected boundary.  A malformed image is an
// ordinary Lua error: it must come back as a value, not unwind past load(), and
// it must leave the temporary-root stack exactly as it found it, or enough bad
// loads disable every later load (P0-14).  readProto undoes its own roots, but
// the magic/header checks fail before it runs, so the depth is restored here on
// every failure path.
static Proto *readImageSafe(Str *bytes, Value *err) {
    jmp_buf jb, *prev = errJmp;
    size_t base = gcRootDepth();
    errJmp = &jb;
    if (setjmp(jb)) {
        errJmp = prev;
        gcRootSetDepth(base);
        *err = errValue;
        return NULL;
    }
    Proto *proto = readImage((const uint8_t *)bytes->data, bytes->len);
    errJmp = prev;
    return proto;
}

// Builds the closure for a verified proto, with the same protection: both
// calls allocate (and tagProto walks the constants), so an allocation failure
// must not leave the proto's temporary root behind either.
static Closure *closureFromProto(Proto *proto, Value *err) {
    jmp_buf jb, *prev = errJmp;
    size_t base = gcRootDepth();
    gcPushRoot(proto);
    errJmp = &jb;
    if (setjmp(jb)) {
        errJmp = prev;
        gcRootSetDepth(base);
        *err = errValue;
        return NULL;
    }
    Closure *cl = newClosure(proto);
    tagProto(proto, "=(load)");
    gcPopRoot();
    errJmp = prev;
    return cl;
}

NAT_PUB(nativeLoad) {
    checkStr(ARG(0), "load expects a string");
    Str *input = asObj(ARG(0));
    Value err = NIL;
    Value bc = toBytecode(ARG(0), ARG(1), &err);
    if (isNil(bc)) { RET(0, NIL); RET(1, err); return 2; }

    // Rooted for the whole load: readImage allocates while reading the image
    // out of this string, which is reachable only through a C local until the
    // closure is returned.
    size_t base = gcRootDepth();
    gcPushRoot(asObj(bc));
    Value imageErr = NIL;
    Proto *proto = readImageSafe(asObj(bc), &imageErr);
    // A source chunk may itself start with the image magic (`ljb3 = 1` is
    // valid source).  When the bytes are printable -- no NUL, which every
    // binary image has -- and the reader rejected them, compile them as source.
    // If that fails too the image's own error is the one reported, so a corrupt
    // image still gets the verifier's message.
    if (!proto && hasImageMagic(input) &&
        !memchr(input->data, 0, input->len)) {
        // The rejected image's bytes are not needed again, and the compiler is
        // the one callee here that can still unwind: drop the root first so a
        // longjmp out of it cannot leave the temporary-root stack dirty.
        gcPopRoot();
        Value sourceErr = NIL;
        Value recompiled = compileSource(ARG(0), ARG(1), &sourceErr);
        if (!isNil(recompiled)) {
            bc = recompiled;
            gcPushRoot(asObj(bc));
            proto = readImageSafe(asObj(bc), &imageErr);
        }
    }
    if (!proto) {
        gcRootSetDepth(base);
        RET(0, NIL);
        RET(1, imageErr);
        return 2;
    }
    Closure *cl = closureFromProto(proto, &err);
    if (!cl) {
        gcRootSetDepth(base);
        RET(0, NIL);
        RET(1, err);
        return 2;
    }
    gcRootSetDepth(base);
    RET(0, obj(cl));
    return 1;
}

// loadbc(src, name?): like load, but returns the ljbc image.
NAT_PUB(nativeLoadBc) {
    checkStr(ARG(0), "loadbc expects a string");
    Value err = NIL;
    Value bc = toBytecode(ARG(0), ARG(1), &err);
    if (isNil(bc)) { RET(0, NIL); RET(1, err); return 2; }
    RET(0, bc);
    return 1;
}
