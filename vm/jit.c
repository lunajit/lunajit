// lj — the T2 method JIT in C: executable memory, vm.enter/vm.mcode, the
// vm.layout/vm.rt registration and the tier-2 driver.  PLAN.md's contract is
// normative; the helpers' bodies are vm/rt.h and vm/rt.c.

#include "lj.h"

#if LJ_JIT

#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#define JIT_CHUNK (1u << 20)   // mmap chunk size
#define JIT_MAX   (64u << 20)  // all chunks together, never freed

typedef int (*JitStub)(GState *g, Value *base, void *addr);
static JitStub jitStub;
static uint8_t *codeChunk;          // current RW chunk
static size_t codeUsed, codeTotal;  // taken from it / mapped in all chunks

// The next page-aligned slot, or NULL at the cap.
static void *jitCode(size_t n) {
    size_t need = (n + 4095) & ~(size_t)4095;
    if (need > JIT_CHUNK) return NULL;
    if (!codeChunk || codeUsed + need > JIT_CHUNK) {
        if (codeTotal + JIT_CHUNK > JIT_MAX) return NULL;
        void *m = mmap(NULL, JIT_CHUNK, PROT_READ | PROT_WRITE, MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (m == MAP_FAILED) return NULL;
        codeChunk = m, codeUsed = 0, codeTotal += JIT_CHUNK;
    }
    void *p = codeChunk + codeUsed;
    codeUsed += need;
    return p;
}

// Never writable and executable at once: copy, then seal the pages.
static bool jitSeal(void *p, size_t n) {
    return mprotect(p, (n + 4095) & ~(size_t)4095, PROT_READ | PROT_EXEC) == 0;
}

#if defined(__clang__)  // machine code has no UBSan function-type hash
__attribute__((no_sanitize("undefined")))
#endif
int ljRtEnter(void *addr, Value *base) { return jitStub ? jitStub(&G, base, addr) : -1; }
static int jitBad(Value *ret, const char *msg) {
    RET(0, FALSE); RET(1, newStr(msg, (uint32_t)strlen(msg))); return 2;
}
// A byte-string argument of 1..limit bytes, or NULL.
static Str *jitStr(Value v, uint32_t limit) {
    if (!isKind(v, O_STR)) return NULL;
    Str *s = (Str *)asObj(v); return (s->len >= 1 && s->len <= limit) ? s : NULL;
}
NAT(nativeVmOnjit) {
    (void)ret;
    G.jitHook = ARG(0);
    return 0;
}
NAT(nativeVmEnter) {
    Str *s = jitStr(ARG(0), 4096);
    void *mem = s ? jitCode(s->len) : NULL;
    if (!mem) return jitBad(ret, s ? "jit code limit" : "vm.enter wants 1..4096 bytes");
    memcpy(mem, s->data, s->len);
    if (!jitSeal(mem, s->len)) return jitBad(ret, "jit mprotect");
    jitStub = (JitStub)mem, RET(0, TRUE);
    return 1;
}
NAT(nativeVmMcode) {
    void **mosr = NULL;
    Str *code; Rbo *r;
    if (!jitStub) return jitBad(ret, "no entry stub");
    if (!isKind(ARG(0), O_CLO) || !(r = ((Closure *)asObj(ARG(0)))->p->rbo))
        return jitBad(ret, "vm.mcode needs a function with an Rbo");
    if (r->mcode) return jitBad(ret, "vm.mcode: already compiled");
    if (!(code = jitStr(ARG(1), JIT_CHUNK))) return jitBad(ret, "vm.mcode wants 1..1 MiB");
    Table *ot = isKind(ARG(2), O_TAB) ? (Table *)asObj(ARG(2)) : NULL;
    if (r->nosr && (!ot || tabLen(ot) != (double)r->nosr)) return jitBad(ret, "vm.mcode osrOffsets");
    if (r->nosr && !(mosr = calloc(r->nosr, sizeof *mosr))) return jitBad(ret, "out of memory");
    void *mem = jitCode(code->len);
    if (!mem) { free(mosr); return jitBad(ret, "jit code limit"); }
    memcpy(mem, code->data, code->len);
    if (!jitSeal(mem, code->len)) { free(mosr); return jitBad(ret, "jit mprotect"); }
    for (uint32_t i = 0; mosr && i < r->nosr; i++) {
        Value ov = tabGet(ot, num(i + 1));
        if (isNil(ov) || ov == FALSE) continue;  // that loop stays interpreted
        double d = isNum(ov) ? asNum(ov) : -1.0;
        if (!(d >= 0.0 && d < (double)code->len) || (double)(uint32_t)d != d)
            { free(mosr); return jitBad(ret, "vm.mcode osrOffsets entry"); }
        mosr[i] = (uint8_t *)mem + (uint32_t)d;
    }
    r->mosr = mosr, r->mcode = mem, RET(0, TRUE);
    return 1;
}

typedef struct { const char *n; uintptr_t v; } Ent;  // one name -> number/address
#define FLD(t, f) { #t "." #f, (uintptr_t)offsetof(t, f) }
#define SZ(t)     { #t ".size", (uintptr_t)sizeof(t) }
#define NUM(n, v) { n, (uintptr_t)(v) }

// Every offset, size and constant the templates read (PLAN.md contract R6).
static const Ent LAY[] = {
    NUM("Value.size", sizeof(Value)), NUM("LJ_MAXFRAMES", LJ_MAXFRAMES),
    NUM("TB_SEALED", TB_SEALED), NUM("TB_FROZEN", TB_FROZEN),
    NUM("PF_NOOPT", PF_NOOPT), NUM("PF_NOLATCH", PF_NOLATCH),
    NUM("O_FREE", O_FREE), NUM("O_STR", O_STR), NUM("O_TAB", O_TAB), NUM("O_CLO", O_CLO),
    NUM("O_CD", O_CD), NUM("O_CDV", O_CDV),
    NUM("A_ADD", A_ADD), NUM("A_SUB", A_SUB), NUM("A_MUL", A_MUL), NUM("A_DIV", A_DIV),
    NUM("A_IDIV", A_IDIV), NUM("A_MOD", A_MOD), NUM("A_POW", A_POW),
    NUM("CMP_LT", CMP_LT), NUM("CMP_GE", CMP_GE), NUM("CMP_LE", CMP_LE),
    NUM("CMP_GT", CMP_GT), NUM("CMP_EQ", CMP_EQ), NUM("CMP_NE", CMP_NE),
    NUM("BIT_BAND", BIT_BAND), NUM("BIT_BOR", BIT_BOR), NUM("BIT_BXOR", BIT_BXOR),
    NUM("BIT_SHL", BIT_SHL), NUM("BIT_SHR", BIT_SHR), NUM("BIT_SAR", BIT_SAR),
    FLD(GCHead, kind), FLD(GCHead, mark), FLD(Str, len), FLD(Str, data),
    FLD(Table, tflags), FLD(Table, asize), FLD(Table, acap), FLD(Table, hmask),
    FLD(Table, arr), FLD(Table, node), FLD(Table, meta),
    FLD(Node, key), FLD(Node, val), SZ(Node),
    FLD(Closure, p), FLD(Closure, uv),
    FLD(Proto, numparams), FLD(Proto, isvararg), FLD(Proto, framesize),
    FLD(Proto, pflags), FLD(Proto, k), FLD(Proto, rbo),
    FLD(Rbo, code), FLD(Rbo, hint), FLD(Rbo, framesize), FLD(Rbo, mcode),
    FLD(Rbo, xk),
    FLD(Frame, cl), FLD(Frame, pc), FLD(Frame, base), FLD(Frame, func),
    FLD(Frame, nres), FLD(Frame, inrbo), FLD(Frame, framesize), FLD(Frame, rbo),
    SZ(Frame),
    FLD(Upval, v), FLD(Upval, closed),
    NUM("G.stack", offsetof(GState, stack)),
    NUM("G.stackend", offsetof(GState, stack) + LJ_STACK * sizeof(Value)),
    FLD(GState, top), FLD(GState, frames), FLD(GState, nframes), FLD(GState, frame),
    FLD(GState, globals), FLD(GState, nextFn), FLD(GState, ipairsAux),
    FLD(GState, intrFns),
};

// The NaN-boxed patterns cannot be Lua numbers, so they are hex strings.
static const struct { const char *n, *v; } LAYHEX[] = {
    {"Value.qnan", "0x7ffc000000000000"}, {"Value.sign", "0x8000000000000000"},
    {"Value.objtag", "0xfffc000000000000"}, {"Value.payl", "0x0000ffffffffffff"},
    {"Value.nil", "0x7ffc000000000001"}, {"Value.false", "0x7ffc000000000002"},
    {"Value.true", "0x7ffc000000000003"},
};

#define RF(n, f) { n, (uintptr_t)(f) }

// One entry per name in PLAN.md contract R7.
static const Ent RTT[] = {
    RF("arith", ljRtArith), RF("bit", ljRtBit), RF("bitResult", bitResult), RF("cmp", ljRtCmp),
    RF("concat", ljRtConcat), RF("len", ljRtLen), RF("getIndex", ljRtIndex), RF("setIndex", ljRtNewindex),
    RF("getStr", ljRtGetStr), RF("setStr", ljRtSetStr), RF("mod", ljRtMod), RF("pow", pow),
    RF("toNum", toNum), RF("fori", ljRtFori), RF("unm", ljRtUnm), RF("setList", ljRtSetList),
    RF("varg", ljRtVarg), RF("itern", ljRtItern), RF("iteri", ljRtIteri), RF("checkTab", checkTab),
    RF("newTab", newTablePrealloc), RF("fnew", ljRtFnew), RF("barrier", gcBarrier), RF("closeUp", closeUpvals),
    RF("intr", ljRboIntrinsic), RF("typeName", ljObjTypeName), RF("typeStrs", ljTypeStrs), RF("call", ljRtCall),
    RF("callPrep", ljRtCallPrep), RF("callPost", ljRtCallPost), RF("resume", ljRtResumeTop), RF("epoch", &gcEpoch),
};
void ljJitInit(Value vm) {
    if (G.tier < 2 || !isKind(vm, O_TAB)) return;
    Table *vmt = (Table *)asObj(vm), *lay = newTablePrealloc(0, 128);
    for (size_t i = 0; i < sizeof LAY / sizeof *LAY; i++) tabSet(lay, str(LAY[i].n), num((double)LAY[i].v));
    for (size_t i = 0; i < sizeof LAYHEX / sizeof *LAYHEX; i++)
        tabSet(lay, str(LAYHEX[i].n), newStr(LAYHEX[i].v, (uint32_t)strlen(LAYHEX[i].v)));
    tabSet(vmt, str("layout"), obj(lay));
    Table *rt = newTablePrealloc(0, 48);
    for (size_t i = 0; i < sizeof RTT / sizeof *RTT; i++)
        tabSet(rt, str(RTT[i].n), num((double)RTT[i].v));
    tabSet(vmt, str("rt"), obj(rt));
    tabSet(vmt, str("onjit"), obj(newNative(nativeVmOnjit)));
    tabSet(vmt, str("enter"), obj(newNative(nativeVmEnter)));
    tabSet(vmt, str("mcode"), obj(newNative(nativeVmMcode)));
    tabSet(vmt, str("jit"), TRUE);  // last: the image gates require("lj.jit")
}
void ljJitTierUp(Proto *p, uint32_t at) {
    Rbo *r = p->rbo;
    if (!r || r->mcode || r->nojit) return;
    volatile unsigned line = p->lines && at < p->ncode ? p->lines[at] : 0;
    const char *volatile chunk = p->name ? p->name->data : "?";
    p->hot = 1 << 30;          // the attempt is over for this Rbo
    p->pflags |= PF_NOLATCH;   // whatever happens below
    if (isNil(G.jitHook)) {
        r->nojit = 1;
        if (G.jitLog) fprintf(stderr, "jit fail %s:%u no hook\n", chunk, line);
        return;
    }
    Value args[1] = { obj(G.frame->cl) };
    int ok = ljHookCall(G.jitHook, args, 1);
    const char *why = !ok ? "error"
                    : !r->mcode ? (isKind(G.optLog, O_STR) ? ((Str *)asObj(G.optLog))->data
                                                          : "no mcode")
                    : NULL;
    if (!why) {
        if (G.jitLog) fprintf(stderr, "jit ok %s:%u\n", chunk, line);
        return;
    }
    r->nojit = 1;
    if (G.jitLog) fprintf(stderr, "jit fail %s:%u %s\n", chunk, line, why);
}

#else  // !LJ_JIT
int ljRtEnter(void *addr, Value *base) { (void)addr; (void)base; return -1; }
void ljJitInit(Value vm) { (void)vm; }
void ljJitTierUp(Proto *p, uint32_t at) { (void)p; (void)at; }
#endif
