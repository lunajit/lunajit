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
#include "ffi.h"
#include "trace_call.h"
#include "trace_str.h"
#include "trace_tab.h"

// vm/trace_ffi.c: the FFI recorder's private natives and helper addresses.
void traceFfiVmInit(Table *vm);
void traceFfiCtxInit(Table *ctx);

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

// Side traces are recorded from an exit that has become hot (LJ_HOTEXIT, as
// LuaJIT's hotexit).  traceExit notes the request; traceEnter starts the
// recorder once the frame is restored and the trace frame is gone.
static uint32_t hotexit = 10;
static uint32_t pendingParent, pendingExit;
// Parent/exit of the side session the recorder is running (for LJ_JITLOG).
static uint32_t curSideParent, curSideExit;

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

// Overwrite the 5-byte jmp at `site` with a rel32 jump to `target`.  Both live
// in the arena, so the displacement always fits.  The page is flipped RW for
// the write and back to RX (patched code is still reachable from a trace that
// sits on the C stack: single-threaded, its instruction bytes are not the
// ones being rewritten).
static bool mcPatchJump(void *site, const void *target) {
    int64_t rel = (int64_t)((uintptr_t)target - ((uintptr_t)site + 5));
    if (rel < -2147483647LL - 1 || rel > 2147483647LL) return false;
    void *page = (void *)((uintptr_t)site & ~(uintptr_t)(MC_PAGE - 1));
    if (mprotect(page, MC_PAGE, PROT_READ | PROT_WRITE) != 0) return false;
    uint8_t *p = (uint8_t *)site;
    p[0] = 0xE9;
    int32_t r = (int32_t)rel;
    memcpy(p + 1, &r, 4);
    return mprotect(page, MC_PAGE, PROT_READ | PROT_EXEC) == 0;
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

// The frame the recorder is reading slots through (NULL outside recording).
Frame *traceRecordedFrame(void) { return recFrame; }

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
    // Lua's type() classes: every callable object is "function" (bound FFI
    // functions and C natives included) and every cdata-like object is
    // "cdata".  readUpvalue's guard compares this against valueClass, so the
    // two must agree for FFI callees stored in upvalues.
    case O_CLO: case O_NAT: case O_FFN: return 5;
    case O_CD: case O_CDV: case O_CT: case O_VSTRUCT: return 6;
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
static uint64_t traceExitToSide(ExitState *st);
static Value decodeEntry(const Trace *t, const ExitState *st, uint32_t word);

// Upvalue helpers: the recorder guards the value class with uvtype, then reads
// the value with uvnum/uvobj.  No calls into Lua happen in between, so the
// upvalue cannot change.
// The recorder hands these the address of the closure's uv slot (Closure.uv
// is a flexible array of raw Upval*, so AREF yields Upval**).
static int uvType(Upval **p) { return typeCode(*(*p)->v); }
static double uvNum(Upval **p) { return asNum(*(*p)->v); }
static void *uvObj(Upval **p) { return asObj(*(*p)->v); }

// A C-initiated recorder entry (a hook, the bundle loader) pushes a Lua frame
// at G.top.  G.top is normally the recorded frame's end, but a multret call
// leaves it above that (base + a + n): its results are live registers of the
// frame, and the recorder's own frame must start above them, or it overwrites
// results the next instruction (SETLIST, a nested call) is about to consume.
static Value *raiseTop(Frame *fr) {
    Value *min = fr->base + fr->cl->p->framesize;
    return G.top > min ? G.top : min;
}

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
    RET(4, t->meta ? obj(t->meta) : NIL);
    return 5;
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

// Trace lookup for the recorder's link and side-trace decisions:
// used, patched pc, is-side, snapshot count.
NAT(nativeTraceInfo) {
    (void)nargs;
    if (!isNum(ARG(0))) fail("trace: vm.traceinfo wants a number");
    uint32_t no = (uint32_t)asNum(ARG(0));
    if (no == 0 || no >= LJ_MAXTRACE || !G.traces[no].used) {
        RET(0, FALSE);
        return 1;
    }
    Trace *t = &G.traces[no];
    RET(0, TRUE);
    RET(1, num((double)t->pc));
    RET(2, boo(t->isSide != 0));
    RET(3, num((double)t->nexit));
    RET(4, num((double)t->ssize));
    return 5;
}

// vm.exitsnap(trace, exit) -> array of {slot, kind, loc, hi, lo} | false.
// The side-trace fast stub reads the parent's live locations directly instead
// of saving/decoding all of ExitState.  Only a single-frame exit is expressible
// that way; anything else returns false and the C path is used.
NAT(nativeTraceExitSnap) {
    (void)nargs;
    if (!isNum(ARG(0)) || !isNum(ARG(1)))
        fail("trace: vm.exitsnap wants two numbers");
    uint32_t no = (uint32_t)asNum(ARG(0));
    uint32_t exitno = (uint32_t)asNum(ARG(1));
    if (no == 0 || no >= LJ_MAXTRACE || !G.traces[no].used) {
        RET(0, FALSE);
        return 1;
    }
    Trace *t = &G.traces[no];
    if (exitno >= t->nexit) { RET(0, FALSE); return 1; }
    const uint32_t *snap = t->snap + t->snapOff[exitno];
    uint32_t nframes = snap[1], nent = snap[2];
    if (nframes > 1) { RET(0, FALSE); return 1; }
    Table *arr = newTablePrealloc(nent, 0);
    const uint32_t *words = snap + 3 + 3 * nframes;
    for (uint32_t i = 0; i < nent; i++) {
        uint32_t word = words[i];
        uint32_t slot = word >> 16, kind = (word >> 12) & 15, loc = word & 4095;
        if (kind > 7) { RET(0, FALSE); return 1; }
        uint64_t hi = 0, lo = 0;
        if (kind == 0) {
            if (loc >= t->nconst) { RET(0, FALSE); return 1; }
            hi = (uint64_t)t->consts[loc] >> 32;
            lo = (uint64_t)t->consts[loc] & 0xFFFFFFFFu;
        }
        if (G.jitlog >= 3)
            fprintf(stderr, "  exitsnap slot %u kind %u loc %u\n", slot, kind, loc);
        Table *row = newTablePrealloc(0, 5);
        tabSet(row, str("slot"), num((double)slot));
        tabSet(row, str("kind"), num((double)kind));
        tabSet(row, str("loc"), num((double)loc));
        tabSet(row, str("hi"), num((double)hi));
        tabSet(row, str("lo"), num((double)lo));
        tabSet(arr, num((double)i + 1), obj(row));
    }
    RET(0, obj(arr));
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
    LN("tab_acap", offsetof(Table, acap));
    LN("tab_node", offsetof(Table, node));
    LN("tab_hmask", offsetof(Table, hmask));
    LN("tab_meta", offsetof(Table, meta));
    LN("node_size", sizeof(Node));
    LN("node_key", offsetof(Node, key));
    LN("node_val", offsetof(Node, val));
    LN("kind_TAB", O_TAB); LN("kind_STR", O_STR); LN("kind_CLO", O_CLO);
    LN("kind_CD", O_CD);
    LN("kind_NAT", O_NAT); LN("kind_FFN", O_FFN);
    LN("kind_CDV", O_CDV); LN("kind_VSTRUCT", O_VSTRUCT);
    LN("kind_CT", O_CT);
    LN("cdata_ct", offsetof(CData, ct));
    LN("cdata_data", offsetof(CData, data));
    LN("up_v", offsetof(Upval, v)); LN("up_val", offsetof(Upval, closed));
    LN("clo_uv", offsetof(Closure, uv));
    LN("clo_p", offsetof(Closure, p));
    LN("str_len", offsetof(Str, len)); LN("str_hash", offsetof(Str, hash));
    LN("str_data", offsetof(Str, data));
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

// The ctx table is built once and kept alive by a GC root: its construction
// allocates (interned key strings, helper address pairs) and the conservative
// C-stack scan does not always see a table pointer held only in a register.
static Value ctxTableRoot = NIL;

NAT(nativeTraceCtx) {
    (void)args; (void)nargs;
    if (!isNil(ctxTableRoot)) { RET(0, ctxTableRoot); return 1; }
    Table *t = newTablePrealloc(0, 8);
    gcRoot(&ctxTableRoot);
    ctxTableRoot = obj(t);
    Table *h = newTablePrealloc(0, 24);
    tabSet(h, str("pow"), addrPair((uint64_t)(uintptr_t)&pow));
    tabSet(h, str("fmod"), addrPair((uint64_t)(uintptr_t)&traceMod));
    tabSet(h, str("tabLen"), addrPair((uint64_t)(uintptr_t)&tabLen));
    tabSet(h, str("tbar"), addrPair((uint64_t)(uintptr_t)&traceTbar));
    tabSet(h, str("tabNew"), addrPair((uint64_t)(uintptr_t)&traceTabNew));
    tabSet(h, str("tabDup"), addrPair((uint64_t)(uintptr_t)&traceTabDup));
    tabSet(h, str("tabGetRef"), addrPair((uint64_t)(uintptr_t)&traceTabGetRef));
    tabSet(h, str("tabGetRefObj"), addrPair((uint64_t)(uintptr_t)&traceTabGetRefObj));
    tabSet(h, str("tabGetRefVal"), addrPair((uint64_t)(uintptr_t)&traceTabGetRefVal));
    tabSet(h, str("tabNewKey"), addrPair((uint64_t)(uintptr_t)&traceTabNewKey));
    tabSet(h, str("tabNewKeyObj"), addrPair((uint64_t)(uintptr_t)&traceTabNewKeyObj));
    tabSet(h, str("tabNewKeyVal"), addrPair((uint64_t)(uintptr_t)&traceTabNewKeyVal));
    tabSet(h, str("tabSetNum"), addrPair((uint64_t)(uintptr_t)&traceTabSetNum));
    tabSet(h, str("tabSetObj"), addrPair((uint64_t)(uintptr_t)&traceTabSetObj));
    tabSet(h, str("tabSetVal"), addrPair((uint64_t)(uintptr_t)&traceTabSetVal));
    tabSet(h, str("tabCaches"), addrPair((uint64_t)(uintptr_t)&traceTabCaches));
    tabSet(h, str("setListDone"), addrPair((uint64_t)(uintptr_t)&traceTabSetListDone));
    tabSet(h, str("iterNext"), addrPair((uint64_t)(uintptr_t)&traceIterNext));
    tabSet(h, str("uvtype"), addrPair((uint64_t)(uintptr_t)&uvType));
    tabSet(h, str("uvnum"), addrPair((uint64_t)(uintptr_t)&uvNum));
    tabSet(h, str("uvobj"), addrPair((uint64_t)(uintptr_t)&uvObj));
    traceCallHelpers(h);
    tabSet(h, str("sin"), addrPair((uint64_t)(uintptr_t)&sin));
    tabSet(h, str("cos"), addrPair((uint64_t)(uintptr_t)&cos));
    tabSet(h, str("tan"), addrPair((uint64_t)(uintptr_t)&tan));
    tabSet(h, str("exp"), addrPair((uint64_t)(uintptr_t)&exp));
    tabSet(h, str("log"), addrPair((uint64_t)(uintptr_t)&log));
    tabSet(h, str("atan"), addrPair((uint64_t)(uintptr_t)&atan));
    tabSet(h, str("numstr"), addrPair((uint64_t)(uintptr_t)&traceNumStr));
    tabSet(h, str("objstr"), addrPair((uint64_t)(uintptr_t)&traceObjStr));
    tabSet(h, str("concat2"), addrPair((uint64_t)(uintptr_t)&traceConcat2));
    tabSet(h, str("concat3"), addrPair((uint64_t)(uintptr_t)&traceConcat3));
    tabSet(h, str("concat4"), addrPair((uint64_t)(uintptr_t)&traceConcat4));
    tabSet(h, str("concat5"), addrPair((uint64_t)(uintptr_t)&traceConcat5));
    tabSet(h, str("concat6"), addrPair((uint64_t)(uintptr_t)&traceConcat6));
    tabSet(h, str("strsub"), addrPair((uint64_t)(uintptr_t)&traceStrSub));
    tabSet(h, str("strchar1"), addrPair((uint64_t)(uintptr_t)&traceStrChar1));
    tabSet(h, str("strchar2"), addrPair((uint64_t)(uintptr_t)&traceStrChar2));
    tabSet(h, str("strchar3"), addrPair((uint64_t)(uintptr_t)&traceStrChar3));
    tabSet(h, str("strchar4"), addrPair((uint64_t)(uintptr_t)&traceStrChar4));
    tabSet(h, str("findplain"), addrPair((uint64_t)(uintptr_t)&traceFindPlain));
    tabSet(h, str("bitop"), addrPair((uint64_t)(uintptr_t)&traceBitOp));
    tabSet(h, str("bitnot"), addrPair((uint64_t)(uintptr_t)&traceBitNot));
    tabSet(h, str("modint"), addrPair((uint64_t)(uintptr_t)&traceModInt));
    tabSet(h, str("getmeta"), addrPair((uint64_t)(uintptr_t)&traceGetMeta));
    tabSet(h, str("setmeta"), addrPair((uint64_t)(uintptr_t)&traceSetMeta));
    tabSet(h, str("setmetanil"), addrPair((uint64_t)(uintptr_t)&traceSetMetaNil));
    tabSet(h, str("exitToSide"), addrPair((uint64_t)(uintptr_t)&traceExitToSide));
    tabSet(t, str("exitState"), addrPair((uint64_t)(uintptr_t)&exitState));
    tabSet(t, str("exitHandler"), addrPair((uint64_t)(uintptr_t)&traceExit));
    // A LINK tail-jump must make the target the current trace for its exits.
    tabSet(t, str("curTrace"), addrPair((uint64_t)(uintptr_t)&G.curTrace));
    tabSet(t, str("helpers"), obj(h));
    traceFfiCtxInit(t);
    RET(0, obj(t));
    return 1;
}

// install(fn, pc, out, side?): copy the backend's output into the arena,
// store the snapshot blob and constants, patch the loop op (root/path trace)
// or the parent's exit stub (side trace) and return the trace number.
// `side` = { parent = traceno, exit = exitno } marks a side trace; such a
// trace is not reachable through a loop op, only from the patched exit.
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

    // Side-trace install: validate the parent and its exit before allocating.
    int isSide = 0;
    uint32_t sideParent = 0, sideExit = 0;
    Value sideV = ARG(3);
    if (isKind(sideV, O_TAB)) {
        Table *st = (Table *)asObj(sideV);
        Value pv = tabGet(st, str("parent")), ev = tabGet(st, str("exit"));
        if (!isNum(pv) || !isNum(ev)) fail("trace: install: bad side info");
        sideParent = (uint32_t)asNum(pv);
        sideExit = (uint32_t)asNum(ev);
        if (sideParent == 0 || sideParent >= LJ_MAXTRACE) return 0;
        Trace *pt = &G.traces[sideParent];
        if (!pt->used || !pt->sides || sideExit >= pt->nexit || !pt->exitOff)
            return 0;
        if (pt->sides[sideExit] != 0 && pt->sides[sideExit] != 0xFFFFFFFFu)
            return 0;
        isSide = 1;
    }

    // Relocatable 8-byte immediates: a LINK target's mcode address (no >= 0)
    // or the installed trace's own number for a direct side stub (no == -1).
    // A LINK target must exist and survive the install (a flush would free it,
    // and the arena may be flushed by mcAlloc below).
    Value relocsV = tabGet(out, str("relocs"));
    Table *relocsT = isKind(relocsV, O_TAB) ? (Table *)asObj(relocsV) : NULL;
    uint32_t *relocOff = NULL, *relocNo = NULL, nreloc = 0;
    if (relocsT) {
        nreloc = (uint32_t)tabLen(relocsT);
        if (nreloc) {
            relocOff = malloc(nreloc * sizeof *relocOff);
            relocNo = malloc(nreloc * sizeof *relocNo);
            if (!relocOff || !relocNo) {
                free(relocOff); free(relocNo);
                return 0;
            }
        }
        for (uint32_t i = 0; i < nreloc; i++) {
            Value rv = tabGet(relocsT, num((double)i + 1));
            if (!isKind(rv, O_TAB)) { free(relocOff); free(relocNo); fail("trace: install: bad reloc"); }
            Table *rt = (Table *)asObj(rv);
            Value ov = tabGet(rt, str("off")), nv = tabGet(rt, str("no"));
            if (!isNum(ov) || !isNum(nv)) { free(relocOff); free(relocNo); fail("trace: install: bad reloc"); }
            relocOff[i] = (uint32_t)asNum(ov);
            int32_t rno = (int32_t)asNum(nv);
            relocNo[i] = (uint32_t)rno;
            if (relocOff[i] + 8 > code->len) { free(relocOff); free(relocNo); return 0; }
            if (rno >= 0) {
                if (rno == 0 || rno >= LJ_MAXTRACE || !G.traces[rno].used) {
                    free(relocOff); free(relocNo);
                    return 0;
                }
            }
        }
    }

    // The backend's per-exit stub offsets, needed to patch a hot exit later.
    Value exitsV = tabGet(out, str("exits"));
    Table *exitsT = isKind(exitsV, O_TAB) ? (Table *)asObj(exitsV) : NULL;
    Value entryV = tabGet(out, str("entry"));
    Value bodyV = tabGet(out, str("body"));
    Value ssizeV = tabGet(out, str("ssize"));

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
    } else if (!isSide) {
        switch (p->code[pci] & 0xFF) {
        case OP_FORL: jop = OP_JFORL; break;
        case OP_LOOP: jop = OP_JLOOP; break;
        case OP_ITERL: jop = OP_JITERL; break;
        default: fail("trace: install: not a loop op");
        }
    }

    // Snapshot blob: copy the words and compute the per-exit offsets.
    Value snapV = tabGet(out, str("snap"));
    Table *snapT = isKind(snapV, O_TAB) ? (Table *)asObj(snapV) : NULL;
    Value nexitV = tabGet(out, str("nexit"));
    uint32_t nexit = isNum(nexitV) ? (uint32_t)asNum(nexitV) : 0;
    uint32_t nwords = snapT ? (uint32_t)tabLen(snapT) : 0;
    uint32_t *snap = NULL, *off = NULL, *exitOff = NULL, *sides = NULL;
    if (nwords) {
        snap = malloc((size_t)nwords * sizeof *snap);
        off = malloc((size_t)(nexit ? nexit : 1) * sizeof *off);
        if (!snap || !off) { free(snap); free(off); free(relocOff); free(relocNo); return 0; }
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
    if (nexit) {
        exitOff = calloc(nexit, sizeof *exitOff);
        sides = calloc(nexit, sizeof *sides);
        if (!exitOff || !sides) { free(snap); free(off); free(exitOff); free(sides); return 0; }
        if (exitsT && (uint32_t)tabLen(exitsT) >= nexit) {
            for (uint32_t i = 0; i < nexit; i++) {
                Value v = tabGet(exitsT, num((double)i + 1));
                if (isNum(v)) exitOff[i] = (uint32_t)asNum(v);
            }
        } else if (isSide) {
            // Patching the parent needs every exit's stub offset.
            free(snap); free(off); free(exitOff); free(sides);
            return 0;
        }
    }

    // Constants: the backend hands over the boxed Value bits, 8 bytes each.
    Value constsV = tabGet(out, str("consts64"));
    Table *constsT = isKind(constsV, O_TAB) ? (Table *)asObj(constsV) : NULL;
    uint32_t nconst = constsT ? (uint32_t)tabLen(constsT) : 0;
    Value *consts = NULL;
    if (nconst) {
        consts = malloc((size_t)nconst * sizeof *consts);
        if (!consts) { free(snap); free(off); free(exitOff); free(sides);
            free(relocOff); free(relocNo); return 0; }
        for (uint32_t i = 0; i < nconst; i++) {
            Value bv = tabGet(constsT, num((double)i + 1));
            if (!isKind(bv, O_STR) || ((Str *)asObj(bv))->len != 8) {
                free(snap); free(off); free(exitOff); free(sides); free(consts);
                fail("trace: install: bad consts64");
            }
            Str *s = (Str *)asObj(bv);
            uint64_t v = 0;
            for (int k = 7; k >= 0; k--) v = (v << 8) | (uint8_t)s->data[k];
            consts[i] = v;
        }
    }
    uint32_t *exits = nexit ? calloc(nexit, sizeof *exits) : NULL;
    if (nexit && !exits) {
        free(snap); free(off); free(exitOff); free(sides); free(consts);
        return 0;
    }

    // Code pages last: this is the only allocation that can flush the arena,
    // which would free a LINK target or a side-trace parent.
    uint8_t *mem = mcAlloc(code->len);
    if (!mem) {
        traceFlushAll();
        mem = mcAlloc(code->len);
        if (!mem) {
            free(snap); free(off); free(exitOff); free(sides); free(consts); free(exits);
            free(relocOff); free(relocNo);
            return 0;
        }
    }
    if (isSide && !G.traces[sideParent].used) {
        free(relocOff); free(relocNo);
        free(snap); free(off); free(exitOff); free(sides); free(consts); free(exits);
        return 0;
    }
    for (uint32_t i = 0; i < nreloc; i++) {
        if ((int32_t)relocNo[i] >= 0 && !G.traces[relocNo[i]].used) {
            free(relocOff); free(relocNo);
            free(snap); free(off); free(exitOff); free(sides);
            free(consts); free(exits);
            return 0;
        }
    }
    memcpy(mem, code->data, code->len);

    if (G.jitlog >= 2)
        fprintf(stderr, "---- TRACE code %u bytes, %u snaps, %u consts%s\n",
                code->len, nexit, nconst, isSide ? " (side)" : "");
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
    t->exitOff = exitOff;
    t->sides = sides;
    t->entryOff = isNum(entryV) ? (uint32_t)asNum(entryV) : 0;
    t->bodyOff = isNum(bodyV) ? (uint32_t)asNum(bodyV) : t->entryOff;
    t->ssize = isNum(ssizeV) ? (uint32_t)asNum(ssizeV) : 0;
    t->nconst = nconst;
    t->consts = consts;
    t->isSide = (uint8_t)isSide;
    t->parent = sideParent;
    t->pexit = sideExit;
    t->used = 1;
    for (uint32_t i = 0; i < nreloc; i++) {
        int32_t rno = (int32_t)relocNo[i];
        uint64_t a;
        if (rno < 0) {
            a = (uint64_t)no;  // this side trace's number
        } else {
            // A LINK tail-jump enters the target's body, past its prologue:
            // both traces already share one native frame.
            a = (uint64_t)(uintptr_t)(G.traces[rno].mcode + G.traces[rno].bodyOff);
            G.traces[rno].nlinkers++;
        }
        memcpy(mem + relocOff[i], &a, 8);
    }
    free(relocOff); free(relocNo);
    if (!mcSeal(mem, code->len)) return 0;
    if (isSide) {
        Trace *pt = &G.traces[sideParent];
        if (!mcPatchJump(pt->mcode + pt->exitOff[sideExit], mem)) return 0;
        pt->sides[sideExit] = no;
        if (G.jitlog)
            fprintf(stderr, "side link %u/%u -> %u\n", sideParent, sideExit, no);
    } else if (root) {
        p->jtrace = no;
    } else {
        p->code[pci] = (uint32_t)jop | (t->origIns & 0x0000FF00u) | (no << 16);
    }
    lastInstalled = (int)no;
    RET(0, num((double)no));
    return 1;
}

// --- trace entry and exit --------------------------------------------------

static int recorderCall(Value fn, Value *args, int nargs, Value *res, int nres);
static void traceStartSide(uint32_t parent, uint32_t exitno);

// True while an exit is still warming towards LJ_HOTEXIT: dropping the trace
// now would throw away the side-trace opportunity the counter is building.
static bool traceWantsSides(Trace *t) {
    if (!t->sides) return false;
    uint32_t half = hotexit / 2 ? hotexit / 2 : 1;
    for (uint32_t i = 0; i < t->nexit; i++)
        if (t->sides[i] == 0 && t->exits[i] >= half) return true;
    return false;
}

// Give up on a trace that almost always exits immediately: entering it costs
// more than the interpreter iteration it replaces.  Only called with no trace
// on the C stack; the machine code stays in the arena until a flush.  A trace
// other traces LINK into is never dropped: their tail-jumps would land in a
// Trace record that no longer describes the code.
static void traceUninstall(uint32_t no) {
    Trace *t = &G.traces[no];
    if (!t->used || t->nlinkers) return;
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
    free(t->exitOff);
    free(t->sides);
    free(t->consts);
    memset(t, 0, sizeof *t);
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

// Restore the Lua stack and frames from the snapshot of the exit in `st`.
// Called with the trace frame still live (its spill slots are readable), from
// the common exit stub or from the exit-to-side stub.  Rebuilds every frame
// the snapshot names: the interpreter may exit deep inside inlined calls, and
// each pending RETURN must land its results in the right place.
static uint32_t restoreExit(uint32_t no, Trace *t, ExitState *st) {
    uint32_t exitno = st->exitno;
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
    if (nframes == 1) {  // TEST: master-style single-frame restore
        Frame *fr = G.frame;
        if (G.jitlog >= 3) {
            fprintf(stderr, "trace %u exit %u: off %u pc %u nf 1 ne %u\n",
                    no, exitno, t->snapOff[exitno], pcIndex, nent);
            for (uint32_t i = 0; i < nent; i++) {
                uint32_t word = words[i];
                fprintf(stderr, "  slot %u = %016llx (num %g)\n", word >> 16,
                        (unsigned long long)base[word >> 16],
                        asNum(base[word >> 16]));
            }
        }
        if (!fr || !fr->cl) fail("trace: no frame");
        fr->base = base;
        fr->pc = (uint32_t *)fr->cl->p->code + snap[4];
        fr->end = base + fr->cl->p->framesize;
        fr->hb = (uintptr_t)fr->cl->p->hint - (uintptr_t)fr->cl->p->code - 4;
        G.top = fr->end;
        return exitno;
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
        // The entry frame keeps the closure the interpreter is actually
        // running (a loop trace's proto can be shared by several closures);
        // only frames the trace entered virtually take the snapshot's
        // closure (a constant, or the call slot of an FNEW closure).
        Closure *cl = (k == 0) ? tmpl.cl : frameClosure(t, base, cw);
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
    return exitno;
}

// Called from a trace's common exit stub with the trace frame still live.
uint32_t traceExit(ExitState *st) {
    uint32_t no = G.curTrace;
    Trace *t = &G.traces[no];
    uint32_t exitno = restoreExit(no, t, st);
    t->exits[exitno]++;
    pendingParent = pendingExit = 0;
    // A Lua error raised inside a callback invoked by a traced CALLXS was
    // caught by the trampoline; with the foreign frames gone, rethrow it here
    // exactly as ffiCallCode would (PLAN.md §FFI re-entrancy).
    if (ffiCbHasError()) throwValue(ffiCbTakeError());
    // First time this exit is hot: the interpreter records a side trace from
    // the restored pc once the trace has returned (see traceEnter).
    // Only a one-frame exit can start a side trace: its restored frame is
    // the parent's start frame (a multi-frame exit lands in an inlined
    // callee, whose frame the side session does not model as the start).
    if (!t->isSide && t->sides && exitno < t->nexit && t->sides[exitno] == 0
        && exitno < t->nsnap && t->snap[t->snapOff[exitno] + 1] == 1
        && t->exits[exitno] == hotexit) {
        pendingParent = no;
        pendingExit = exitno;
    }
    if (G.jitlog)
        fprintf(stderr, "trace %u exit %u\n", no, exitno);
    return exitno;
}

// Called from the fallback stub of a side trace whose parent exit snapshot the
// inherited path cannot express (a multi-frame exit): restore the parent's
// snapshot into the Lua stack, make the side trace current and return BASE.
// The stub then unwinds the parent frame and enters the side trace through its
// normal prologue with rdi = BASE.
uint64_t traceExitToSide(ExitState *st) {
    uint32_t no = G.curTrace, exitno = st->exitno;
    Trace *t = &G.traces[no];
    if (!t->used || !t->sides || exitno >= t->nexit || !t->sides[exitno])
        fail("trace: no side trace");
    uint32_t side = t->sides[exitno];
    restoreExit(no, t, st);
    t->exits[exitno]++;
    Trace *s = &G.traces[side];
    s->entries++;
    G.curTrace = side;
    if (G.jitlog)
        fprintf(stderr, "trace %u exit %u -> side %u\n", no, exitno, side);
    return st->gpr[14];
}

// The interpreter is back at the restored pc of a hot exit: record a side
// trace from there.  Recording runs the real handlers, so the session observes
// the same state the compiled trace would have seen from this exit.
static void traceStartSide(uint32_t parent, uint32_t exitno) {
    if (!G.jitOn || G.jitPaused || G.recording || G.inRecorder) return;
    if (parent == 0 || parent >= LJ_MAXTRACE) return;
    Trace *pt = &G.traces[parent];
    if (!pt->used || pt->isSide || !pt->sides || exitno >= pt->nexit) return;
    if (pt->sides[exitno] != 0) return;
    Frame *fr = G.frame;
    if (!fr || !fr->cl) return;
    Proto *p = fr->cl->p;
    if (fr->pc < p->code) return;
    uint32_t pci = (uint32_t)(fr->pc - p->code);
    if (pci >= p->ncode) return;
    loadTraceBundle();
    if (isNil(G.traceFn) || !isKind(G.traceFn, O_TAB)) return;
    Value sidefn = tabGetRaw((Table *)asObj(G.traceFn), str("side"));
    if (isNil(sidefn)) return;
    Value *savedTop = G.top;
    G.top = raiseTop(fr);
    recFrame = fr;
    Value args[4] = { obj(fr->cl), num((double)parent), num((double)exitno),
                      num((double)pci) };
    Value res[3];
    G.inRecorder = 1;
    recorderCall(sidefn, args, 4, res, 3);
    G.inRecorder = 0;
    G.top = savedTop;
    recFrame = NULL;
    if (!isFalsy(res[0])) {
        // One attempt per exit: the sentinel means "tried", so a failed
        // recording neither retries forever nor blocks the drop heuristic.
        pt->sides[exitno] = 0xFFFFFFFFu;
        curSideParent = parent;
        curSideExit = exitno;
        G.recording = 1;
        if (G.jitlog) {
            Proto *p2 = fr->cl->p;
            Str *name = p2->name;
            uint32_t line = (p2->lines && pci < p2->ncode) ? p2->lines[pci] : 0;
            fprintf(stderr, "side start %u/%u %.*s:%u\n", parent, exitno,
                    name ? (int)name->len : 1, name ? name->data : "?", line);
        }
        return;
    }
    if (G.jitlog) {
        Proto *p2 = fr->cl->p;
        Str *name = p2->name;
        uint32_t line = (p2->lines && pci < p2->ncode) ? p2->lines[pci] : 0;
        if (isKind(res[2], O_STR)) {
            Str *s = (Str *)asObj(res[2]);
            fprintf(stderr, "side abort %u/%u %.*s at %.*s:%u\n", parent,
                    exitno, (int)s->len, s->data, name ? (int)name->len : 1,
                    name ? name->data : "?", line);
        } else {
            fprintf(stderr, "side abort %u/%u %.*s:%u\n", parent, exitno,
                    name ? (int)name->len : 1, name ? name->data : "?", line);
        }
    }
}

uint32_t traceEnter(uint32_t traceno, Value *base) {
    if (traceno == 0 || traceno >= LJ_MAXTRACE || !G.traces[traceno].used)
        fail("trace: bad trace number");
    uint32_t prev = G.curTrace;
    int prevBase = G.traceBaseFrame;
    Trace *t = &G.traces[traceno];
    uint32_t (*fn)(Value *) =
        (uint32_t (*)(Value *))(void *)(t->mcode + t->entryOff);
    G.curTrace = traceno;
    if (G.jitlog >= 2) { // ENTERDBG
        fprintf(stderr, "ENTER %u base %td slots:", traceno, base - G.stack);
        for (int z = 0; z < 14; z++)
            fprintf(stderr, " %016llx", (unsigned long long)base[z]);
        fprintf(stderr, "\n");
    }
    G.traceBaseFrame = G.nframes - 1;  // frame the snapshot list starts at
    G.traceDepth++;
    t->entries++;
    uint32_t exitno = fn(base);
    // A LINK may have made another trace the one that actually exited.
    uint32_t fin = G.curTrace;
    if (fin < LJ_MAXTRACE && G.traces[fin].used) G.traces[fin].exitsTotal++;
    G.traceDepth--;
    G.traceBaseFrame = prevBase;
    G.curTrace = prev;
    uint32_t pp = pendingParent, pe = pendingExit;
    pendingParent = pendingExit = 0;
    if (pp) traceStartSide(pp, pe);
    // A trace that exits on (nearly) every entry is a net loss.  Do not drop
    // one a side trace is about to be recorded for.
    if (!G.recording && G.traceDepth == 0 && !t->isSide && t->pc != LJ_TRACE_ROOT
        && t->entries >= 16
        && !traceWantsSides(t)
        && (uint64_t)t->exitsTotal * 4 >= (uint64_t)t->entries * 3)
        traceUninstall(traceno);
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
        } else if (!t->isSide) {
            t->proto->code[t->pc] = t->origIns;
        }
        free(t->snap); free(t->snapOff); free(t->exits);
        free(t->exitOff); free(t->sides); free(t->consts);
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
    G.top = raiseTop(fr);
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

// A recorded run can enter already-compiled code whose exit starts a side
// trace (a nested recorder call).  Such a call may finish and clear the
// bridge state while the outer session is still recording: only the outermost
// call owns G.recording and the frame.
static int recInsDepth;
int traceRecordIns(uint32_t pcIndex) {
    if (isNil(G.traceIns)) return 2;
    Frame *fr = G.frame;
    Frame *savedRec = recFrame;
    int outer = (recInsDepth++ == 0);
    recFrame = fr;
    Value arg = num((double)pcIndex), res[4];
    Value *savedTop = G.top;
    G.top = raiseTop(fr);
    G.inRecorder = 1;
    int n = recorderCall(G.traceIns, &arg, 1, res, 4);
    G.inRecorder = 0;
    G.top = savedTop;
    recInsDepth--;
    int code = (n >= 1 && isNum(res[0])) ? (int)asNum(res[0]) : 2;
    if (code != 0) {
        // A phase-dependent recording abort names a new hot-counter period
        // and the loop op it belongs to: reset that slot so the next attempt
        // starts at a later iteration instead of the same exiting one.
        if (code == 2 && n >= 4 && isNum(res[2]) && isNum(res[3])) {
            double bd = asNum(res[2]);
            double ld = asNum(res[3]);
            Proto *p = fr->cl->p;
            if (bd >= 1 && bd <= 65535 && ld >= 0 && ld < p->ncode) {
                const uint32_t *lp = p->code + (uint32_t)ld + 1;
                G.hotcount[((uintptr_t)lp >> 2) & 63] = (uint16_t)bd;
            }
        }
        if (outer) {
            G.recording = 0;
            recFrame = NULL;
        } else {
            recFrame = savedRec;
        }
        if (G.jitlog) {
            Proto *p = fr->cl->p;
            Str *name = p->name;
            uint32_t line = (p->lines && pcIndex < p->ncode) ? p->lines[pcIndex] : 0;
            if (curSideParent) {
                if (code == 1) {
                    fprintf(stderr, "side stop %d (%u/%u) %.*s:%u\n",
                            lastInstalled, curSideParent, curSideExit,
                            name ? (int)name->len : 1, name ? name->data : "?", line);
                } else if (n >= 2 && isKind(res[1], O_STR)) {
                    Str *s = (Str *)asObj(res[1]);
                    fprintf(stderr, "side abort %u/%u %.*s at %.*s:%u\n",
                            curSideParent, curSideExit, (int)s->len, s->data,
                            name ? (int)name->len : 1, name ? name->data : "?", line);
                } else {
                    fprintf(stderr, "side abort %u/%u %.*s:%u\n", curSideParent,
                            curSideExit, name ? (int)name->len : 1,
                            name ? name->data : "?", line);
                }
                curSideParent = curSideExit = 0;
            } else if (code == 1) {
                fprintf(stderr, "trace stop %d %.*s:%u\n", lastInstalled,
                        name ? (int)name->len : 1, name ? name->data : "?", line);
            } else if (n >= 2 && isKind(res[1], O_STR)) {
                logReason("trace abort", p, pcIndex, res[1]);
            } else {
                logProto("trace abort", p, pcIndex);
            }
        } else {
            curSideParent = curSideExit = 0;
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
    NATIVE("traceinfo", nativeTraceInfo);
    NATIVE("exitsnap", nativeTraceExitSnap);
    NATIVE("iterprobe", traceIterProbeNative);
#undef NATIVE
    traceCallNatives(t);
    traceFfiVmInit(t);
    tabSet(t, str("globals"), G.globals);
    tabSet(t, str("nextFn"), G.nextFn);
    tabSet(t, str("ipairsAux"), G.ipairsAux);
    tabSet(t, str("jitlog"), num((double)G.jitlog));
    tabSet(t, str("hotloop"), num((double)G.hotloop));
    return v;
}

void traceInit(void) {
    size_t i;
    const char *he = getenv("LJ_HOTEXIT");
    if (he) {
        long v = strtol(he, NULL, 10);
        if (v >= 1 && v <= 1000000) hotexit = (uint32_t)v;
    }
    pendingParent = pendingExit = 0;
    for (i = 0; i < sizeof G.hotcount / sizeof G.hotcount[0]; i++)
        G.hotcount[i] = G.jitOn ? G.hotloop : 0xFFFFu;
    // Function-entry root traces are opt-in (LJ_HOTCALL=1): their remaining
    // defects are documented in PLAN.  A zero period disables them.
    const char *hc = getenv("LJ_HOTCALL");
    G.hotcall = (hc && atoi(hc) > 0) ? (uint16_t)atoi(hc) : 0;
    for (i = 0; i < sizeof G.hotcallCount / sizeof G.hotcallCount[0]; i++)
        G.hotcallCount[i] = (G.jitOn && G.hotcall) ? G.hotcall : 0xFFFFu;
    G.traceBaseFrame = 0;
    G.traceFn = NIL;
    G.traceStart = NIL;
    G.traceIns = NIL;
    G.curTrace = 0;
    gcAtMark(traceMarkGC);
}
