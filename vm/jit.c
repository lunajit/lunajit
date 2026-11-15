#include "lj.h"

#if LJ_JIT

#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

// ---- executable memory (section 6) ---------------------------------------

#define JIT_CODE_CHUNK (1u << 20)
#define JIT_CODE_MAX   (64u << 20)

typedef int (*JitStub)(GState *g, Value *base, void *addr);
static JitStub jitStub;
static uint8_t *codeChunk;      // the current RW chunk, or NULL
static size_t codeUsed;         // page-aligned bytes taken from it
static size_t codeTotal;        // bytes mapped, all chunks

// The next page-aligned slot, or NULL at the cap.  Chunks are never freed.
static void *jitCode(size_t n) {
    size_t need = (n + 4095) & ~(size_t)4095;
    if (need > JIT_CODE_CHUNK) return NULL;
    if (!codeChunk || codeUsed + need > JIT_CODE_CHUNK) {
        if (codeTotal + JIT_CODE_CHUNK > JIT_CODE_MAX) return NULL;
        void *m = mmap(NULL, JIT_CODE_CHUNK, PROT_READ | PROT_WRITE,
                       MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
        if (m == MAP_FAILED) return NULL;
        codeChunk = m;
        codeUsed = 0;
        codeTotal += JIT_CODE_CHUNK;
    }
    void *p = codeChunk + codeUsed;
    codeUsed += need;
    return p;
}

// Never writable and executable at once: copy, then seal the pages.
static bool jitSeal(void *p, size_t n) {
    return mprotect(p, (n + 4095) & ~(size_t)4095, PROT_READ | PROT_EXEC) == 0;
}

int ljRtEnter(void *addr, Value *base) {
    if (!jitStub) return -1;  // unreachable: no mcode without a stub
    return jitStub(&G, base, addr);
}

// ---- the natives (sections 1 and 6) --------------------------------------

static int jitBad(Value *ret, const char *msg) {
    RET(0, FALSE);
    RET(1, newStr(msg, (uint32_t)strlen(msg)));
    return 2;
}

NAT(nativeVmOnjit) {
    (void)ret;
    G.jitHook = ARG(0);
    return 0;
}

NAT(nativeVmEnter) {
    if (!isKind(ARG(0), O_STR)) return jitBad(ret, "vm.enter expects a byte string");
    Str *s = (Str *)asObj(ARG(0));
    if (s->len == 0 || s->len > 4096) return jitBad(ret, "vm.enter code size");
    void *mem = jitCode(s->len);
    if (!mem) return jitBad(ret, "jit code limit");
    memcpy(mem, s->data, s->len);
    if (!jitSeal(mem, s->len)) return jitBad(ret, "jit mprotect");
    jitStub = (JitStub)mem;
    RET(0, TRUE);
    return 1;
}

NAT(nativeVmMcode) {
    void **mosr = NULL;
    if (!jitStub) return jitBad(ret, "no entry stub");
    if (!isKind(ARG(0), O_CLO)) return jitBad(ret, "vm.mcode expects a function");
    Rbo *r = ((Closure *)asObj(ARG(0)))->p->rbo;
    if (!r) return jitBad(ret, "vm.mcode: no installed RBO");
    if (r->mcode) return jitBad(ret, "vm.mcode: already compiled");
    if (!isKind(ARG(1), O_STR)) return jitBad(ret, "vm.mcode expects a byte string");
    Str *code = (Str *)asObj(ARG(1));
    if (code->len == 0 || code->len > JIT_CODE_CHUNK) return jitBad(ret, "vm.mcode code size");
    Table *ot = NULL;
    if (r->nosr) {
        if (!isKind(ARG(2), O_TAB)) return jitBad(ret, "vm.mcode osrOffsets must be an array");
        ot = (Table *)asObj(ARG(2));
        if (tabLen(ot) != (double)r->nosr) return jitBad(ret, "vm.mcode osrOffsets length");
        mosr = calloc(r->nosr, sizeof *mosr);
        if (!mosr) return jitBad(ret, "out of memory");
    }
    void *mem = jitCode(code->len);
    if (!mem) {
        free(mosr);
        return jitBad(ret, "jit code limit");
    }
    memcpy(mem, code->data, code->len);
    if (!jitSeal(mem, code->len)) {
        free(mosr);
        return jitBad(ret, "jit mprotect");
    }
    for (uint32_t i = 0; mosr && i < r->nosr; i++) {
        Value ov = tabGet(ot, num(i + 1));
        if (isNil(ov) || ov == FALSE) continue;  // this loop stays interpreted
        double d = isNum(ov) ? asNum(ov) : -1.0;
        if (!(d >= 0.0 && d < (double)code->len) || (double)(uint32_t)d != d) {
            free(mosr);
            return jitBad(ret, "vm.mcode osrOffsets entry");
        }
        mosr[i] = (uint8_t *)mem + (uint32_t)d;
    }
    r->mosr = mosr;
    r->mcode = mem;
    RET(0, TRUE);
    return 1;
}

// ---- vm.layout (section 3) -----------------------------------------------

#define LOF(ty, f) tabSet(t, str(#ty "." #f), num((double)offsetof(ty, f)))
#define LOS(ty) tabSet(t, str(#ty ".size"), num((double)sizeof(ty)))
#define LON(k, v) tabSet(t, str(k), num((double)(v)))
// The NaN-boxed patterns are hex strings: x64.movabs takes them exactly.
#define LOX(k, s) tabSet(t, str(k), newStr(s, (uint32_t)strlen(s)))

static void jitLayout(Table *t) {
    LON("Value.size", sizeof(Value)); LON("Value.shift", 3);
    LOX("Value.qnan", "0x7ffc000000000000"); LOX("Value.sign", "0x8000000000000000");
    LOX("Value.objtag", "0xfffc000000000000"); LOX("Value.payl", "0x0000ffffffffffff");
    LOX("Value.nil", "0x7ffc000000000001"); LOX("Value.false", "0x7ffc000000000002");
    LOX("Value.true", "0x7ffc000000000003");
    LON("O_FREE", O_FREE); LON("O_STR", O_STR); LON("O_TAB", O_TAB);
    LON("O_CLO", O_CLO); LON("O_NAT", O_NAT); LON("O_PRO", O_PRO);
    LON("O_UPV", O_UPV); LON("O_FFN", O_FFN); LON("O_CT", O_CT);
    LON("O_CD", O_CD); LON("O_CDV", O_CDV);
    LON("TB_SEALED", TB_SEALED); LON("TB_FROZEN", TB_FROZEN);
    LON("PF_NOOPT", PF_NOOPT); LON("LJ_STACK", LJ_STACK); LON("LJ_MAXFRAMES", LJ_MAXFRAMES);
    LON("A_ADD", A_ADD); LON("A_SUB", A_SUB); LON("A_MUL", A_MUL); LON("A_DIV", A_DIV);
    LON("A_IDIV", A_IDIV); LON("A_MOD", A_MOD); LON("A_POW", A_POW);
    LON("CMP_LT", CMP_LT); LON("CMP_GE", CMP_GE); LON("CMP_LE", CMP_LE);
    LON("CMP_GT", CMP_GT); LON("CMP_EQ", CMP_EQ); LON("CMP_NE", CMP_NE);
    LON("BIT_BAND", BIT_BAND); LON("BIT_BOR", BIT_BOR); LON("BIT_BXOR", BIT_BXOR);
    LON("BIT_SHL", BIT_SHL); LON("BIT_SHR", BIT_SHR); LON("BIT_SAR", BIT_SAR);
    LOF(GCHead, kind); LOF(GCHead, mark); LOF(GCHead, flags); LOF(GCHead, aux);
    LOS(GCHead);
    LOF(Str, len); LOF(Str, hash); LOF(Str, data); LOS(Str);
    LOF(Table, tflags); LOF(Table, mmabsent); LOF(Table, asize); LOF(Table, acap);
    LOF(Table, hmask); LOF(Table, hcount); LOF(Table, arr); LOF(Table, node);
    LOF(Table, meta); LOF(Table, mmindex); LOS(Table);
    LOF(Node, key); LOF(Node, val); LOS(Node);
    LOF(Closure, p); LOF(Closure, uv); LOS(Closure);
    LOF(Proto, numparams); LOF(Proto, isvararg); LOF(Proto, framesize);
    LOF(Proto, pflags); LOF(Proto, nupvals); LOF(Proto, uvdesc); LOF(Proto, k);
    LOF(Proto, code); LOF(Proto, hint); LOF(Proto, lines); LOF(Proto, cols);
    LOF(Proto, name); LOF(Proto, nk); LOF(Proto, ncode); LOF(Proto, hot);
    LOF(Proto, rbo); LOS(Proto);
    LOF(Rbo, code); LOF(Rbo, map); LOF(Rbo, hint); LOF(Rbo, ncode); LOF(Rbo, xk);
    LOF(Rbo, nxk); LOF(Rbo, osr); LOF(Rbo, nosr); LOF(Rbo, framesize);
    LOF(Rbo, deopts); LOF(Rbo, mcode); LOF(Rbo, mosr); LOF(Rbo, nojit); LOS(Rbo);
    LOF(Frame, cl); LOF(Frame, pc); LOF(Frame, base); LOF(Frame, func);
    LOF(Frame, nres); LOF(Frame, inrbo); LOF(Frame, framesize); LOF(Frame, rbo);
    LOS(Frame);
    LOF(Upval, v); LOF(Upval, closed); LOF(Upval, next); LOS(Upval);
    LOF(Native, fn); LOS(Native);
    LOF(FFun, ret); LOF(FFun, nargs); LOF(FFun, fn); LOF(FFun, args); LOS(FFun);
    LOF(CData, ct); LOF(CData, fin); LOF(CData, data); LOS(CData);
    LOF(CDataRef, ct); LOF(CDataRef, ptr); LOF(CType, ct);
    LON("G.stack", offsetof(GState, stack));
    LON("G.stackend", offsetof(GState, stack) + LJ_STACK * sizeof(Value));
    LOF(GState, top); LOF(GState, frames); LOF(GState, nframes); LOF(GState, frame);
    LOF(GState, globals); LOF(GState, nextFn); LOF(GState, intrFns);
}

// ---- vm.rt (section 4) ---------------------------------------------------

#define RT(k, f) tabSet(rt, str(k), num((double)(uintptr_t)(f)))

static void jitRt(Table *rt) {
    RT("arith", ljRtArith); RT("bit", ljRtBit); RT("cmp", ljRtCmp);
    RT("concat", ljRtConcat); RT("len", ljRtLen); RT("bitResult", bitResult);
    RT("getIndex", ljRtIndex); RT("setIndex", ljRtNewindex);
    RT("getStr", ljRtGetStr); RT("setStr", ljRtSetStr);
    RT("setList", ljRtSetList); RT("fori", ljRtFori); RT("unm", ljRtUnm);
    RT("checkTab", checkTab); RT("newTab", newTablePrealloc);
    RT("fnew", ljRtFnew); RT("barrier", gcBarrier); RT("closeUp", closeUpvals);
    RT("varg", ljRtVarg);
    RT("toNum", toNum); RT("mod", ljRtMod); RT("pow", pow);
    RT("typeName", ljObjTypeName); RT("typeStrs", ljTypeStrs);
    RT("intr", ljRboIntrinsic);
    RT("call", ljRtCall); RT("callPrep", ljRtCallPrep);
    RT("callPost", ljRtCallPost); RT("resume", ljRtResumeTop);
    RT("epoch", &gcEpoch);
}

void ljJitInit(Value vm) {
    if (G.tier < 2) return;  // vm.jit stays false and no JIT native exists
    if (!isKind(vm, O_TAB)) return;
    Table *vmt = (Table *)asObj(vm);
    Table *lay = newTablePrealloc(0, 128);
    jitLayout(lay);
    tabSet(vmt, str("layout"), obj(lay));
    Table *rt = newTablePrealloc(0, 32);
    jitRt(rt);
    tabSet(vmt, str("rt"), obj(rt));
    tabSet(vmt, str("onjit"), obj(newNative(nativeVmOnjit)));
    tabSet(vmt, str("enter"), obj(newNative(nativeVmEnter)));
    tabSet(vmt, str("mcode"), obj(newNative(nativeVmMcode)));
    // Last: the image gates require("lj.jit") on it.
    tabSet(vmt, str("jit"), TRUE);
}

// ---- the tier-2 half of tierUp (section 1) -------------------------------

void ljJitTierUp(Proto *p, uint32_t at) {
    Rbo *r = p->rbo;
    if (!r || r->mcode || r->nojit) return;
    volatile unsigned line = p->lines && at < p->ncode ? p->lines[at] : 0;
    const char *chunk = p->name ? p->name->data : "?";
    if (isNil(G.jitHook)) {
        r->nojit = 1;
        p->hot = 1 << 30;
        p->pflags |= PF_NOLATCH;
        if (G.jitLog) fprintf(stderr, "jit fail %s:%u no hook\n", chunk, line);
        return;
    }
    // The hook runs Lua, so it must not disturb the interrupted frame: save
    // everything a call can move and restore it afterwards.
    jmp_buf jb, *prev = G.errJmp;
    Value *savedTop = G.top;
    Frame *savedFrame = G.frame;
    uint32_t sfsz = savedFrame->inrbo && savedFrame->rbo
                  ? savedFrame->rbo->framesize : savedFrame->cl->p->framesize;
    if (savedFrame->base + sfsz > G.top) G.top = savedFrame->base + sfsz;
    int savedFrames = G.nframes, savedDepth = G.callDepth;
    size_t savedScratch = ljScratchDepth();
    Value savedErr = G.errValue;
    G.errValue = NIL;
    G.optLog = NIL;
    G.errJmp = &jb;
    G.tierBusy = 1;
    int ok = 0;
    Value args[1] = { obj(savedFrame->cl) };
    if (!setjmp(jb)) {
        Value res = NIL;
        callBound(G.jitHook, args, 1, &res, 0, 0);
        ok = 1;
    } else {
        G.errValue = NIL;
    }
    G.errJmp = prev;
    G.tierBusy = 0;
    G.feedback = 0;  // the hook ran Lua and may have re-armed collection
    G.top = savedTop;
    G.frame = savedFrame;
    G.nframes = savedFrames;
    G.callDepth = savedDepth;
    ljScratchRestore(savedScratch);
    G.errValue = savedErr;
    p->hot = 1 << 30;
    p->pflags |= PF_NOLATCH;  // one attempt per Rbo, whatever the outcome
    if (!ok) {
        r->nojit = 1;
        if (G.jitLog) fprintf(stderr, "jit fail %s:%u error\n", chunk, line);
        return;
    }
    if (!r->mcode) {
        const char *why = !isNil(G.optLog) && isKind(G.optLog, O_STR)
                        ? ((Str *)asObj(G.optLog))->data : "no mcode";
        r->nojit = 1;
        if (G.jitLog) fprintf(stderr, "jit fail %s:%u %s\n", chunk, line, why);
        return;
    }
    if (G.jitLog) fprintf(stderr, "jit ok %s:%u\n", chunk, line);
}

#else  // !LJ_JIT

int ljRtEnter(void *addr, Value *base) {
    (void)addr;
    (void)base;
    return -1;  // unreachable: no mcode exists without a backend
}

void ljJitInit(Value vm) { (void)vm; }
void ljJitTierUp(Proto *p, uint32_t at) { (void)p; (void)at; }

#endif
