// lj — the load/loadbc natives and the source-to-bytecode path.

#include <string.h>

#include "bytecode.h"
#include "convert.h"
#include "gc.h"
#include "interp.h"
#include "jitruntime.h"
#include "natives.h"
#include "natives_internal.h"
#include "strings.h"
#include "value.h"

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

NAT_PUB(nativeLoad) {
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

// loadbc(src, name?): like load, but returns the ljbc image.
NAT_PUB(nativeLoadBc) {
    checkStr(ARG(0), "loadbc expects a string");
    Value err = NIL;
    Value bc = toBytecode(ARG(0), ARG(1), &err);
    if (isNil(bc)) { RET(0, NIL); RET(1, err); return 2; }
    RET(0, bc);
    return 1;
}
