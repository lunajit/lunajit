// lj — the addresses machine code calls (the vm.rt table, vm/jit.c section 4).
//
// Every body lives in vm/rt.h and is compiled into this unit as well, so the
// interpreter's translation unit never sees a second reference to them: that
// would change GCC's inlining and cost the interpreter instructions.  The
// wrappers below are one line each and only ever run from machine code, so
// their call overhead does not matter.

#include "lj.h"
#include "rt.h"

Value ljRtArith(Proto *p, uint32_t i, int kind, Value x, Value y) {
    return arithSlow(p, i, kind, x, y);
}
Value ljRtBit(Proto *p, uint32_t i, int op, Value x, Value y) {
    return bitSlow(p, i, op, x, y);
}
int ljRtCmp(int op, Value x, Value y) { return cmpSlow(op, x, y); }
Value ljRtConcat(Proto *p, uint32_t hint, Value *base, uint32_t b, uint32_t c) {
    return concatRange(p, hint, base, b, c);
}
Value ljRtLen(Value x) { return lenValue(x); }
Value ljRtIndex(Value t, Value k) { return getIndex(t, k); }
void ljRtNewindex(Value t, Value k, Value v) { setIndex(t, k, v); }
Value ljRtGetStr(Proto *p, uint32_t *hint, uint32_t i, Value t, Value key) {
    return getStrHintSlow(p, hint, i, t, key);
}
void ljRtSetStr(Proto *p, uint32_t *hint, uint32_t i, Value t, Value key, Value v) {
    setStrHintSlow(p, hint, i, t, key, v);
}
double ljRtMod(double x, double y) { return modDouble(x, y); }
int ljRtItern(GState *g, Value *base, uint32_t a) {
    (void)g;
    return iterN(base, a) != 0;
}
int ljRtIteri(GState *g, Value *base, uint32_t a) {
    (void)g;
    return iterI(base, a) != 0;
}
