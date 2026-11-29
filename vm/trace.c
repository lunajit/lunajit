// lj — the trace runtime: the machine-code area, trace entry and exit restore,
// the recording bridge and the private natives the Lua recorder reads the VM
// through (PLAN.md "Trace runtime" and the normative "Trace ABI").
//
// Nothing here compiles anything: the recorder and backend are Lua (src/trace).
// This file owns the executable-memory arena, the Trace array, the ABI's
// ExitState and the patching of a loop opcode to its J* form.

#include <math.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "lj.h"
#include "trace_call.h"

// --- ExitState (normative ABI layout) --------------------------------------

typedef struct ExitState {
    uint64_t gpr[16];
    uint64_t xmm[16];
    uint64_t spill;      // rsp + 8 at body level: the first spill slot
    uint32_t exitno;
    uint32_t pad;
} ExitState;

_Static_assert(offsetof(ExitState, xmm) == 128, "ExitState.xmm offset");
_Static_assert(offsetof(ExitState, spill) == 256, "ExitState.spill offset");
_Static_assert(offsetof(ExitState, exitno) == 264, "ExitState.exitno offset");

static ExitState exitState;

// --- machine-code area -----------------------------------------------------
// One 64 MiB PROT_NONE reservation; each trace gets whole pages flipped to
// RW, filled and flipped to RX.  A flush rewinds and hands the pages out
// again, so no chunk is ever unmapped while a rel32 inside it could be live.

#define MC_MAX (64u << 20)
#define MC_PAGE 4096u

static uint8_t *mcBase;
static size_t mcUsed;

static void *mcAlloc(size_t n) {
    size_t need = (n + MC_PAGE - 1) & ~(size_t)(MC_PAGE - 1);
    if (!need) need = MC_PAGE;
    if (!mcBase) {
        void *m = mmap(NULL, MC_MAX, PROT_NONE,
                       MAP_PRIVATE | MAP_ANONYMOUS | MAP_NORESERVE, -1, 0);
        if (m == MAP_FAILED) return NULL;
        mcBase = (uint8_t *)m;
    }
    if (mcUsed + need > MC_MAX) return NULL;
    uint8_t *p = mcBase + mcUsed;
    if (mprotect(p, need, PROT_READ | PROT_WRITE) != 0) return NULL;
    mcUsed += need;
    return p;
}

static bool mcSeal(void *p, size_t n) {
    size_t need = (n + MC_PAGE - 1) & ~(size_t)(MC_PAGE - 1);
    if (!need) need = MC_PAGE;
    return mprotect(p, need, PROT_READ | PROT_EXEC) == 0;
}

// --- logging ---------------------------------------------------------------

static void logProto(const char *what, Proto *p, uint32_t pci) {
    Str *name = p->name;
    uint32_t line = (p->lines && pci < p->ncode) ? p->lines[pci] : 0;
    fprintf(stderr, "%s %.*s:%u\n", what, name ? (int)name->len : 1,
            name ? name->data : "?", line);
}

static void logReason(const char *what, Proto *p, uint32_t pci, Value why) {
    Str *s = (Str *)asObj(why);
    Str *name = p->name;
    uint32_t line = (p->lines && pci < p->ncode) ? p->lines[pci] : 0;
    fprintf(stderr, "%s %.*s at %.*s:%u\n", what, (int)s->len, s->data,
            name ? (int)name->len : 1, name ? name->data : "?", line);
}

// --- natives ---------------------------------------------------------------

// The frame being recorded: vm.slot/fn/... read it, not their caller's frame.
static Frame *recFrame;
static int lastInstalled;

static Table *checkTraceTab(Value v, const char *what) {
    if (!isKind(v, O_TAB)) fail(what);
    return (Table *)asObj(v);
}

static Closure *checkClo(Value v) {
    if (!isKind(v, O_CLO)) fail("trace: expected a function");
    return (Closure *)asObj(v);
}

// The Lua-visible type code shared with src/trace/record.lua (nil 0, false 1,
// true 2, str 3, tab 4, func 5, cdata 6, num 7).
static int typeCode(Value v) {
    if (isNum(v)) return 7;
    if (v == NIL) return 0;
    if (v == FALSE) return 1;
    if (v == TRUE) return 2;
    switch (kindOf(v)) {
    case O_STR: return 3;
    case O_TAB: return 4;
    case O_CLO: return 5;
    case O_CD: case O_CDV: return 6;
    default: return 0;
    }
}

// Lua `%` for the MOD helper.  This must reproduce vm/rt.h's modDouble exactly:
// the float formula alone is inexact once floor(x/y)*y passes 2^53, which a
// 64-bit integer division does not have a problem with.
static double traceMod(double x, double y) {
    if (x >= 0.0 && y > 0.0 && x < 9223372036854775808.0 && y < 9223372036854775808.0) {
        int64_t ix = (int64_t)x, iy = (int64_t)y;
        if ((double)ix == x && (double)iy == y) return (double)(ix % iy);
    }
    return x - floor(x / y) * y;
}

static uint32_t traceExit(ExitState *st);

// Upvalue helpers: the recorder guards the value class with uvtype, then reads
// the value with uvnum/uvobj.  No calls into Lua happen in between, so the
// upvalue cannot change.
// The recorder hands these the address of the closure's uv slot (Closure.uv
// is a flexible array of raw Upval*, so AREF yields Upval**).
static int uvType(Upval **p) { return typeCode(*(*p)->v); }
static double uvNum(Upval **p) { return asNum(*(*p)->v); }
static void *uvObj(Upval **p) { return asObj(*(*p)->v); }

// Table write barrier for a traced store of an object: the store itself is an
// ASTORE/HSTORE, so the parent must be remembered for the next minor GC.
static void traceTbar(Table *t, void *child) {
    if (t) gcBarrier(&t->head, obj(child));
}

NAT(nativeTraceSlot) {
    (void)nargs;
    if (!recFrame) fail("trace: vm.slot outside recording");
    if (!isNum(ARG(0))) fail("trace: vm.slot wants an index");
    int32_t i = (int32_t)asNum(ARG(0));
    Value *slot = recFrame->base + i;
    if (slot < G.stack || slot >= G.stack + LJ_STACK)
        fail("trace: vm.slot out of range");
    RET(0, *slot);
    return 1;
}

NAT(nativeTraceFn) {
    (void)args; (void)nargs;
    if (!recFrame) fail("trace: vm.fn outside recording");
    RET(0, obj(recFrame->cl));
    return 1;
}

NAT(nativeTracePinfo) {
    (void)nargs;
    Proto *p = checkClo(ARG(0))->p;
    RET(0, num((double)p->numparams));
    RET(1, num((double)p->framesize));
    RET(2, num((double)p->isvararg));
    RET(3, num((double)p->ncode));
    RET(4, num((double)p->nupvals));
    return 5;
}

NAT(nativeTraceIns) {
    (void)nargs;
    Proto *p = checkClo(ARG(0))->p;
    if (!isNum(ARG(1))) fail("trace: vm.ins wants an index");
    int32_t i = (int32_t)asNum(ARG(1));
    if (i < 0 || (uint32_t)i >= p->ncode) fail("trace: vm.ins out of range");
    RET(0, num((double)p->code[i]));
    return 1;
}

NAT(nativeTraceK) {
    (void)nargs;
    Proto *p = checkClo(ARG(0))->p;
    if (!isNum(ARG(1))) fail("trace: vm.k wants an index");
    int32_t i = (int32_t)asNum(ARG(1));
    if (i < 0 || (uint32_t)i > p->nk) fail("trace: vm.k out of range");
    RET(0, p->k[i]);
    return 1;
}

NAT(nativeTraceUv) {
    (void)nargs;
    Closure *cl = checkClo(ARG(0));
    if (!isNum(ARG(1))) fail("trace: vm.uv wants an index");
    int32_t i = (int32_t)asNum(ARG(1));
    if (i < 0 || (uint32_t)i >= cl->p->nupvals) fail("trace: vm.uv out of range");
    Upval *u = cl->uv[i];
    RET(0, *u->v);
    RET(1, boo(u->v == &u->closed));
    RET(2, num((double)(u->v - (recFrame ? recFrame->base : G.stack))));
    return 3;
}

NAT(nativeTraceTinfo) {
    (void)nargs;
    Table *t = checkTraceTab(ARG(0), "trace: vm.tinfo wants a table");
    RET(0, num((double)t->asize));
    RET(1, num((double)t->hmask));
    RET(2, boo(t->meta != NULL));
    RET(3, num((double)t->tflags));
    return 4;
}

// The node index holding key (only a live slot: a nil value would consult
// __index), or -1.
NAT(nativeTraceHslot) {
    (void)nargs;
    Table *t = checkTraceTab(ARG(0), "trace: vm.hslot wants a table");
    Value key = normKey(ARG(1));
    if (!t->node) { RET(0, num(-1)); return 1; }
    Node *n = findNode(t->node, t->hmask, key);
    RET(0, num(n->key == key && !isNil(n->val) ? (double)(n - t->node) : -1));
    return 1;
}

NAT(nativeTraceAddr) {
    (void)nargs;
    Value v = ARG(0);
    if (!isObj(v)) fail("trace: vm.addr wants an object");
    uint64_t a = (uint64_t)(uintptr_t)asObj(v);
    RET(0, num((double)(a >> 32)));
    RET(1, num((double)(a & 0xFFFFFFFFu)));
    return 2;
}

NAT(nativeTraceLayout) {
    (void)args; (void)nargs;
    Table *t = newTablePrealloc(0, 24);
    RET(0, obj(t));
    // Exactly the names asm.lua's FIELD_KEY table and tests/support/mcrun.c
    // use; the backend indexes ctx.layout by them.
#define LN(name, val) tabSet(t, str(name), num((double)(val)))
    LN("tab_arr", offsetof(Table, arr));
    LN("tab_asize", offsetof(Table, asize));
    LN("tab_node", offsetof(Table, node));
    LN("tab_hmask", offsetof(Table, hmask));
    LN("tab_meta", offsetof(Table, meta));
    LN("node_size", sizeof(Node));
    LN("node_key", offsetof(Node, key));
    LN("node_val", offsetof(Node, val));
    LN("kind_TAB", O_TAB); LN("kind_STR", O_STR); LN("kind_CLO", O_CLO);
    LN("kind_CD", O_CD);
    LN("up_v", offsetof(Upval, v)); LN("up_val", offsetof(Upval, closed));
    LN("clo_uv", offsetof(Closure, uv));
    LN("str_len", offsetof(Str, len)); LN("str_hash", offsetof(Str, hash));
#undef LN
    return 1;
}

// { hi, lo } for an address-like value, as the backend's ctx wants it.
static Value addrPair(uint64_t a) {
    Table *t = newTablePrealloc(0, 2);
    tabSet(t, str("hi"), num((double)(a >> 32)));
    tabSet(t, str("lo"), num((double)(a & 0xFFFFFFFFu)));
    return obj(t);
}

NAT(nativeTraceCtx) {
    (void)args; (void)nargs;
    Table *t = newTablePrealloc(0, 8);
    Table *h = newTablePrealloc(0, 4);
    tabSet(h, str("pow"), addrPair((uint64_t)(uintptr_t)&pow));
    tabSet(h, str("fmod"), addrPair((uint64_t)(uintptr_t)&traceMod));
    tabSet(h, str("tabLen"), addrPair((uint64_t)(uintptr_t)&tabLen));
    tabSet(h, str("tbar"), addrPair((uint64_t)(uintptr_t)&traceTbar));
    tabSet(h, str("uvtype"), addrPair((uint64_t)(uintptr_t)&uvType));
    tabSet(h, str("uvnum"), addrPair((uint64_t)(uintptr_t)&uvNum));
    tabSet(h, str("uvobj"), addrPair((uint64_t)(uintptr_t)&uvObj));
    traceCallHelpers(h);
    tabSet(t, str("exitState"), addrPair((uint64_t)(uintptr_t)&exitState));
    tabSet(t, str("exitHandler"), addrPair((uint64_t)(uintptr_t)&traceExit));
    tabSet(t, str("helpers"), obj(h));
    RET(0, obj(t));
    return 1;
}

// install(fn, pc, out): copy the backend's output into the arena, store the
// snapshot blob and constants, patch the loop op and return the trace number.
NAT(nativeTraceInstall) {
    (void)nargs;
    Closure *cl = checkClo(ARG(0));
    Proto *p = cl->p;
    if (!isNum(ARG(1))) fail("trace: vm.install wants a pc");
    int64_t pci = (int64_t)asNum(ARG(1));
    Table *out = checkTraceTab(ARG(2), "trace: vm.install wants a table");
    // A function-entry root trace is not patched into bytecode: the CALL
    // handler enters it by proto->jtrace, so there is no loop op at all.
    bool root = !isFalsy(tabGet(out, str("root")));
    uint32_t rootNargs = 0;
    if (root) {
        Value rn = tabGet(out, str("rootNargs"));
        if (isNum(rn) && asNum(rn) >= 0 && asNum(rn) <= 65535)
            rootNargs = (uint32_t)asNum(rn);
    } else if (pci < 0 || pci >= (int64_t)p->ncode) {
        fail("trace: vm.install pc");
    }
    Value codeV = tabGet(out, str("code"));
    if (!isKind(codeV, O_STR)) fail("trace: install: no code");
    Str *code = (Str *)asObj(codeV);
    if (!code->len) fail("trace: install: empty code");

    Trace *t = NULL;
    for (uint32_t i = 1; i < LJ_MAXTRACE; i++)
        if (!G.traces[i].used) { t = &G.traces[i]; break; }
    if (!t) return 0;

    int jop = 0;
    if (root) {
        // One function-entry trace per prototype: if a live one exists for
        // this closure, reuse it; a different closure of the same proto means
        // recording is pointless (the entry check would never match).
        if (p->jtrace && p->jtrace < LJ_MAXTRACE) {
            Trace *old = &G.traces[p->jtrace];
            if (old->used) {
                if (old->pc == LJ_TRACE_ROOT && old->rootClo == obj(cl)) {
                    RET(0, num((double)p->jtrace));
                    return 1;
                }
                return 0;
            }
        }
    } else {
        switch (p->code[pci] & 0xFF) {
        case OP_FORL: jop = OP_JFORL; break;
        case OP_LOOP: jop = OP_JLOOP; break;
        case OP_ITERL: jop = OP_JITERL; break;
        default: fail("trace: install: not a loop op");
        }
    }

    // Code pages first: installing is the only allocation that can fail here.
    uint8_t *mem = mcAlloc(code->len);
    if (!mem) {
        traceFlushAll();
        mem = mcAlloc(code->len);
        if (!mem) return 0;
    }
    memcpy(mem, code->data, code->len);
    if (!mcSeal(mem, code->len)) return 0;

    // Snapshot blob: copy the words and compute the per-exit offsets.
    Value snapV = tabGet(out, str("snap"));
    Table *snapT = isKind(snapV, O_TAB) ? (Table *)asObj(snapV) : NULL;
    Value nexitV = tabGet(out, str("nexit"));
    uint32_t nexit = isNum(nexitV) ? (uint32_t)asNum(nexitV) : 0;
    uint32_t nwords = snapT ? (uint32_t)tabLen(snapT) : 0;
    uint32_t *snap = NULL, *off = NULL;
    if (nwords) {
        snap = malloc((size_t)nwords * sizeof *snap);
        off = malloc((size_t)(nexit ? nexit : 1) * sizeof *off);
        if (!snap || !off) { free(snap); free(off); return 0; }
        for (uint32_t i = 0; i < nwords; i++) {
            Value w = tabGet(snapT, num((double)i + 1));
            if (!isNum(w)) { free(snap); free(off); fail("trace: install: bad snap"); }
            snap[i] = (uint32_t)asNum(w);
        }
        uint32_t at = 0, n = 0;
        while (at + 3 <= nwords && n < nexit) {
            off[n++] = at;
            uint32_t nf = snap[at + 1], ne = snap[at + 2];
            at += 3 + 3 * nf + ne;
        }
        if (n != nexit || at != nwords) { free(snap); free(off); fail("trace: install: bad snap blob"); }
    } else if (nexit) {
        free(snap); free(off);
        fail("trace: install: missing snapshots");
    }

    // Constants: the backend hands over the boxed Value bits, 8 bytes each.
    Value constsV = tabGet(out, str("consts64"));
    Table *constsT = isKind(constsV, O_TAB) ? (Table *)asObj(constsV) : NULL;
    uint32_t nconst = constsT ? (uint32_t)tabLen(constsT) : 0;
    Value *consts = NULL;
    if (nconst) {
        consts = malloc((size_t)nconst * sizeof *consts);
        if (!consts) { free(snap); free(off); return 0; }
        for (uint32_t i = 0; i < nconst; i++) {
            Value bv = tabGet(constsT, num((double)i + 1));
            if (!isKind(bv, O_STR) || ((Str *)asObj(bv))->len != 8) {
                free(snap); free(off); free(consts);
                fail("trace: install: bad consts64");
            }
            Str *s = (Str *)asObj(bv);
            uint64_t v = 0;
            for (int k = 7; k >= 0; k--) v = (v << 8) | (uint8_t)s->data[k];
            consts[i] = v;
        }
    }
    uint32_t *exits = nexit ? calloc(nexit, sizeof *exits) : NULL;
    if (nexit && !exits) { free(snap); free(off); free(consts); return 0; }

    if (G.jitlog >= 2)
        fprintf(stderr, "---- TRACE code %u bytes, %u snaps, %u consts\n",
                code->len, nexit, nconst);
    if (G.jitlog >= 3)
        for (uint32_t i = 0; i < nwords; i++)
            fprintf(stderr, "  snap[%u] = %u\n", i, snap[i]);
    uint32_t no = (uint32_t)(t - G.traces);
    memset(t, 0, sizeof *t);
    t->mcode = mem;
    t->mcsize = code->len;
    t->proto = p;
    t->pc = root ? LJ_TRACE_ROOT : (uint32_t)pci;
    t->origIns = root ? 0 : p->code[pci];
    t->rootClo = root ? obj(cl) : NIL;
    t->rootNargs = (uint16_t)rootNargs;
    t->snap = snap;
    t->snapOff = off;
    t->nsnap = nexit;
    t->nexit = nexit;
    t->exits = exits;
    t->nconst = nconst;
    t->consts = consts;
    t->used = 1;
    if (root) {
        p->jtrace = no;
    } else {
        p->code[pci] = (uint32_t)jop | (t->origIns & 0x0000FF00u) | (no << 16);
    }
    lastInstalled = (int)no;
    RET(0, num((double)no));
    return 1;
}

// --- trace entry and exit --------------------------------------------------

// Give up on a trace that almost always exits immediately: entering it costs
// more than the interpreter iteration it replaces.  Only called with no trace
// on the C stack; the machine code stays in the arena until a flush.
static void traceUninstall(uint32_t no) {
    Trace *t = &G.traces[no];
    if (!t->used) return;
    if (t->pc == LJ_TRACE_ROOT) {
        if (t->proto->jtrace == no) t->proto->jtrace = 0;
        G.hotcallCount[((uintptr_t)t->proto->code >> 2) & 63] = 0xFFFFu;
    } else {
        t->proto->code[t->pc] = t->origIns;
        G.hotcount[((uintptr_t)(t->proto->code + t->pc + 1) >> 2) & 63] = 0xFFFFu;
    }
    free(t->snap);
    free(t->snapOff);
    free(t->exits);
    free(t->consts);
    memset(t, 0, sizeof *t);
}

uint32_t traceEnter(uint32_t traceno, Value *base) {
    if (traceno == 0 || traceno >= LJ_MAXTRACE || !G.traces[traceno].used)
        fail("trace: bad trace number");
    uint32_t prev = G.curTrace;
    int prevBase = G.traceBaseFrame;
    Trace *t = &G.traces[traceno];
    uint32_t (*fn)(Value *) = (uint32_t (*)(Value *))(void *)t->mcode;
    G.curTrace = traceno;
    G.traceBaseFrame = G.nframes - 1;  // frame the snapshot list starts at
    G.traceDepth++;
    t->entries++;
    uint32_t exitno = fn(base);
    t->exitsTotal++;
    G.traceDepth--;
    G.traceBaseFrame = prevBase;
    G.curTrace = prev;
    // A trace that exits on (nearly) every entry is a net loss; the plan's
    // side traces are Phase 3, so fall back to the interpreter for this loop.
    // A root trace exits once at its function's RET by design, so it is not
    // judged by this ratio.
    if (G.traceDepth == 0 && t->pc != LJ_TRACE_ROOT && t->entries >= 1000000
        && (uint64_t)t->exitsTotal * 4 >= (uint64_t)t->entries * 3)
        traceUninstall(traceno);
    return exitno;
}

static Value decodeEntry(const Trace *t, const ExitState *st, uint32_t word) {
    uint32_t kind = (word >> 12) & 15, loc = word & 4095;
    switch (kind) {
    case 0: return loc < t->nconst ? t->consts[loc] : NIL;
    case 1: return loc == 0 ? NIL : loc == 1 ? FALSE : TRUE;
    case 2: return obj((void *)(uintptr_t)st->gpr[loc & 15]);
    case 3: return num((double)(int32_t)(uint32_t)st->gpr[loc & 15]);
    case 4: {
        uint64_t bits = st->xmm[loc & 15];
        Value v;
        memcpy(&v, &bits, sizeof v);
        return v;
    }
    case 5: {
        uint64_t p;
        memcpy(&p, (void *)(uintptr_t)(st->spill + 8 * loc), sizeof p);
        return obj((void *)(uintptr_t)p);
    }
    case 6: {
        int32_t iv;
        memcpy(&iv, (void *)(uintptr_t)(st->spill + 8 * loc), sizeof iv);
        return num((double)iv);
    }
    case 7: {
        Value v;
        memcpy(&v, (void *)(uintptr_t)(st->spill + 8 * loc), sizeof v);
        return v;
    }
    default: return NIL;
    }
}

// A snapshot frame names its closure either as a constant index, or (when the
// frame is a closure a trace created itself with FNEW) as the stack slot that
// holds it: bit 31 set, the low bits the slot.  The recorder puts the closure
// ref in that slot's snapshot entry, so it is restored before this runs.
static Closure *frameClosure(const Trace *t, Value *base, uint32_t word) {
    Value v;
    if (word & 0x80000000u) {
        v = base[word & 0x7FFFFFFFu];
    } else {
        if (word >= t->nconst) fail("trace: frame closure constant");
        v = t->consts[word];
    }
    if (!isKind(v, O_CLO)) fail("trace: frame closure is not a closure");
    return (Closure *)asObj(v);
}

// The call that created the child frame: its instruction is the one before
// the parent's saved resume pc.  Its c operand is the result count the child
// must return; its b operand (only needed for a vararg child layout) is the
// argument count.
static void frameCallInfo(const Frame *parent, int *nargs, int32_t *nres) {
    uint32_t ins = parent->pc ? *parent->pc : 0;
    uint32_t b = (ins >> 16) & 0xFF, c = ins >> 24;
    *nargs = b ? (int)b - 1 : 0;
    *nres = c ? (int32_t)c - 1 : -1;
}

// Called from the trace's common exit stub with the trace frame still live.
// Rebuilds every frame the snapshot names: the interpreter may exit deep
// inside inlined calls, and each pending RETURN must land its results in the
// right place.
uint32_t traceExit(ExitState *st) {
    uint32_t no = G.curTrace, exitno = st->exitno;
    Trace *t = &G.traces[no];
    if (!t->used || exitno >= t->nsnap) fail("trace: bad exit");
    const uint32_t *snap = t->snap + t->snapOff[exitno];
    uint32_t pcIndex = snap[0], nframes = snap[1], nent = snap[2];
    if (!nframes) fail("trace: empty frame list");
    Value *base = (Value *)(uintptr_t)st->gpr[14];
    const uint32_t *words = snap + 3 + 3 * nframes;
    for (uint32_t i = 0; i < nent; i++) {
        uint32_t word = words[i];
        uint32_t slot = word >> 16;
        if (base + slot < G.stack || base + slot >= G.stack + LJ_STACK)
            fail("trace: exit slot out of range");
        base[slot] = decodeEntry(t, st, word);
    }
    int start = G.traceBaseFrame;
    if (start < 0 || (uint64_t)start + nframes > LJ_MAXFRAMES)
        fail("trace: bad frame base");
    Frame tmpl = G.frames[start];  // the entry frame: keep func and nres
    if (G.jitlog >= 3) {
        fprintf(stderr, "trace %u exit %u: off %u pc %u nf %u ne %u\n", no,
                exitno, t->snapOff[exitno], pcIndex, nframes, nent);
        for (uint32_t i = 0; i < nent; i++) {
            uint32_t word = words[i];
            fprintf(stderr, "  slot %u = %016llx (num %g)\n", word >> 16,
                    (unsigned long long)base[word >> 16], asNum(base[word >> 16]));
        }
    }
    for (uint32_t k = 0; k < nframes; k++) {
        uint32_t cw = snap[3 + 3 * k], fpc = snap[4 + 3 * k];
        uint32_t baseOff = snap[5 + 3 * k];
        Frame *fr = &G.frames[start + k];
        Closure *cl = frameClosure(t, base, cw);
        Value *fbase = base + baseOff;
        fr->cl = cl;
        fr->base = fbase;
        fr->end = fbase + cl->p->framesize;
        fr->hb = (uintptr_t)cl->p->hint - (uintptr_t)cl->p->code - 4;
        if (k == 0) {
            fr->func = tmpl.func;
            fr->nres = tmpl.nres;
        } else {
            int nargs;
            int32_t nres;
            frameCallInfo(&G.frames[start + k - 1], &nargs, &nres);
            int extra = 0;
            if (cl->p->isvararg) {
                int np = cl->p->numparams;
                extra = nargs > np ? nargs : np;
            }
            fr->func = fbase - 1 - extra;
            fr->nres = nres;
        }
        // The innermost frame resumes at its snapshot instruction and is
        // dispatched directly; a suspended caller resumes at pc + 1 when a
        // RETURN hands control back to it.
        uint32_t at = (k + 1 == nframes) ? fpc : (fpc ? fpc - 1 : 0);
        fr->pc = cl->p->code + at;
    }
    G.nframes = start + (int)nframes;
    Frame *fr = &G.frames[G.nframes - 1];
    G.frame = fr;
    G.top = fr->end;
    t->exits[exitno]++;
    if (G.jitlog)
        fprintf(stderr, "trace %u exit %u\n", no, exitno);
    return exitno;
}

// --- flushing --------------------------------------------------------------

void traceFlushAll(void) {
    if (G.traceDepth) return;  // never while a trace is on the C stack
    for (uint32_t i = 1; i < LJ_MAXTRACE; i++) {
        Trace *t = &G.traces[i];
        if (!t->used) continue;
        if (t->pc == LJ_TRACE_ROOT) {
            if (t->proto->jtrace == i) t->proto->jtrace = 0;
        } else {
            t->proto->code[t->pc] = t->origIns;
        }
        free(t->snap); free(t->snapOff); free(t->exits); free(t->consts);
        memset(t, 0, sizeof *t);
    }
    mcUsed = 0;  // pages are handed out (and re-protected) again by mcAlloc
}

// --- GC mark hook ----------------------------------------------------------

void traceMarkGC(void) {
    for (uint32_t i = 1; i < LJ_MAXTRACE; i++) {
        Trace *t = &G.traces[i];
        if (!t->used) continue;
        gcMarkObj(t->proto);
        if (isObj(t->rootClo)) gcMarkValue(t->rootClo);
        for (uint32_t k = 0; k < t->nconst; k++)
            if (isObj(t->consts[k])) gcMarkValue(t->consts[k]);
    }
}

// --- the recording bridge --------------------------------------------------

static int recorderCall(Value fn, Value *args, int nargs, Value *res, int nres) {
    if (isNil(fn)) return 0;
    for (int i = 0; i < nres; i++) res[i] = NIL;
    return callBound(fn, args, nargs, res, nres, nres);
}

// The hot counter underflowed at the loop op whose dispatch pc is `pc` (the
// handler's pc, so the op itself is pc - 1).  Returns true when a recording
// session started.
bool traceHotloop(const uint32_t *pc) {
    uint16_t *cell = &G.hotcount[((uintptr_t)pc >> 2) & 63];
    *cell = G.hotloop;
    // With the JIT off the counter is armed once for a long period: no cold
    // calls in a pure interpreter run (the counters start at 0xffff).
    if (!G.jitOn) { *cell = 0xFFFFu; return false; }
    // Paused (an embedded image is loading) or inside a recorder hook: leave a
    // normal hot period, never a long one -- the 64 counters are hashed by pc,
    // so a long period would silently starve an unrelated user loop.
    if (G.jitPaused || G.inRecorder) return false;
    if (G.recording) return false;
    Frame *fr = G.frame;
    Proto *p = fr->cl->p;
    uint32_t pci = (uint32_t)((pc - 1) - p->code);
    if (pci >= p->ncode) return false;
    uint32_t op = p->code[pci] & 0xFF;
    if (op >= OP_JFORL && op <= OP_JITERL) return false;
    // A Lua call carrying all results leaves G.top *inside* the frame's
    // register window (base + a + n), so anything C-initiated from here -- the
    // TRACE bundle loader included -- would push its own frame over this
    // frame's registers.  Raise the top over the whole window for the duration.
    Value *savedTop = G.top;
    G.top = fr->base + p->framesize;
    loadTraceBundle();
    if (isNil(G.traceStart)) {
        G.top = savedTop;
        *cell = 0xFFFFu;
        return false;
    }
    recFrame = fr;
    Value args[2] = { obj(fr->cl), num((double)pci) };
    Value res[3];
    G.inRecorder = 1;
    recorderCall(G.traceStart, args, 2, res, 3);
    G.inRecorder = 0;
    G.top = savedTop;
    recFrame = NULL;
    if (!isFalsy(res[0])) {
        G.recording = 1;
        if (G.jitlog) logProto("trace start", p, pci);
        return true;
    }
    if (G.jitlog && isKind(res[2], O_STR)) logReason("trace abort", p, pci, res[2]);
    double b = isNum(res[1]) ? asNum(res[1]) : (double)G.hotloop;
    if (!(b >= 1.0 && b <= 65535.0)) b = 65535.0;
    *cell = (uint16_t)b;
    return false;
}

int traceRecordIns(uint32_t pcIndex) {
    if (isNil(G.traceIns)) return 2;
    Frame *fr = G.frame;
    recFrame = fr;
    Value arg = num((double)pcIndex), res[2];
    Value *savedTop = G.top;
    G.top = fr->base + fr->cl->p->framesize;
    G.inRecorder = 1;
    int n = recorderCall(G.traceIns, &arg, 1, res, 2);
    G.inRecorder = 0;
    G.top = savedTop;
    int code = (n >= 1 && isNum(res[0])) ? (int)asNum(res[0]) : 2;
    if (code != 0) {
        G.recording = 0;
        recFrame = NULL;
        if (G.jitlog) {
            Proto *p = fr->cl->p;
            if (code == 1) {
                Str *name = p->name;
                uint32_t line = (p->lines && pcIndex < p->ncode) ? p->lines[pcIndex] : 0;
                fprintf(stderr, "trace stop %d %.*s:%u\n", lastInstalled,
                        name ? (int)name->len : 1, name ? name->data : "?", line);
            } else if (n >= 2 && isKind(res[1], O_STR)) {
                logReason("trace abort", p, pcIndex, res[1]);
            } else {
                logProto("trace abort", p, pcIndex);
            }
        }
    }
    return code;
}

// --- the private vm table --------------------------------------------------

Value traceVmTable(void) {
    Table *t = newTablePrealloc(0, 24);
    Value v = obj(t);
#define NATIVE(name, fn) tabSet(t, str(name), obj(newNative(fn)))
    NATIVE("slot", nativeTraceSlot);
    NATIVE("fn", nativeTraceFn);
    NATIVE("pinfo", nativeTracePinfo);
    NATIVE("ins", nativeTraceIns);
    NATIVE("k", nativeTraceK);
    NATIVE("uv", nativeTraceUv);
    NATIVE("tinfo", nativeTraceTinfo);
    NATIVE("hslot", nativeTraceHslot);
    NATIVE("addr", nativeTraceAddr);
    NATIVE("layout", nativeTraceLayout);
    NATIVE("ctx", nativeTraceCtx);
    NATIVE("install", nativeTraceInstall);
#undef NATIVE
    traceCallNatives(t);
    tabSet(t, str("globals"), G.globals);
    tabSet(t, str("jitlog"), num((double)G.jitlog));
    return v;
}

void traceInit(void) {
    size_t i;
    for (i = 0; i < sizeof G.hotcount / sizeof G.hotcount[0]; i++)
        G.hotcount[i] = G.jitOn ? G.hotloop : 0xFFFFu;
    const char *hc = getenv("LJ_HOTCALL");
    G.hotcall = (hc && atoi(hc) > 0) ? (uint16_t)atoi(hc) : 112;
    if (G.hotcall == 0) G.hotcall = 1;
    for (i = 0; i < sizeof G.hotcallCount / sizeof G.hotcallCount[0]; i++)
        G.hotcallCount[i] = G.jitOn ? G.hotcall : 0xFFFFu;
    G.traceBaseFrame = 0;
    G.traceFn = NIL;
    G.traceStart = NIL;
    G.traceIns = NIL;
    G.curTrace = 0;
    gcAtMark(traceMarkGC);
}
