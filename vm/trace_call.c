// lj — the call-side trace pieces (PLAN.md "Calls from traces" and
// "Function-entry root traces").
//
// The recorder inlines Lua calls as virtual frames; when such a frame needs to
// allocate a closure, write an upvalue or close upvalues, the compiled trace
// calls one of the helpers here through the regular SysV ABI.  The interpreter
// counts calls to Lua closures and starts a function-entry root trace when a
// proto gets hot; a root trace is entered from the CALL handler once installed.

#include <stdlib.h>
#include <string.h>

#include "lj.h"
#include "trace_call.h"

// ---------------------------------------------------------------- helpers

// USET of one upvalue.  A closed upvalue takes the write barrier exactly as
// the interpreter's h_USET_SLOW does; an open one points into the stack, which
// the collector scans conservatively.
// The argument is the address of the closure's uv[] entry (the recorder takes
// Closure.uv + 8*idx), so the cell pointer is one indirection deeper.  The
// value arrives in the register class of its IR type, so numbers come in an
// XMM (double) and objects as a raw pointer; priority values are already
// boxed.  Each form writes the same Value.
static void uvWrite(Upval **pp, Value v) {
    Upval *u = pp ? *pp : NULL;
    if (!u) fail("trace: uvset of a null upvalue");
    if (u->v == &u->closed) gcBarrier(&u->head, v);
    *u->v = v;
}

static double traceUvsetNum(Upval **pp, double dv) {
    Value v = num(numCanonicalDouble(dv));
    uvWrite(pp, v);
    return dv;
}

static Value traceUvsetObj(Upval **pp, void *p) {
    Value v = obj(p);
    uvWrite(pp, v);
    return v;
}

static Value traceUvsetPri(Upval **pp, Value boxed) {
    uvWrite(pp, boxed);
    return boxed;
}

// UCLO: close every open upvalue at or above R[a] of the virtual frame whose
// base is `baseOff` slots above the trace's entry base.
static void traceUclo(uint32_t baseOff, uint32_t a) {
    Value *level = G.frame->base + baseOff + a;
    if (G.openupval && G.openupval->v >= level) closeUpvals(level);
}

// FNEW: mirror fnewSlow with the creating frame's base and closure passed in
// (the trace's G.frame is its entry frame, not the current virtual one).  The
// closure is stored in its call slot before any allocation can collect it.
static Value traceClosureNew(Proto *p, uint32_t baseOff, uint32_t a,
                             Closure *parent) {
    Value *fb = G.frame->base + baseOff;
    Closure *n = newClosure(p);
    fb[a] = obj(n);
    for (uint32_t j = 0; j < p->nupvals; j++) {
        int16_t desc = p->uvdesc[j];
        n->uv[j] = desc >= 0 ? findUpval(fb + (uint32_t)desc)
                             : parent->uv[(uint32_t)(-desc - 1)];
    }
    return obj(n);
}

// { hi, lo } for the ctx helper table.
static Value apair(uint64_t a) {
    Table *t = newTablePrealloc(0, 2);
    tabSet(t, str("hi"), num((double)(a >> 32)));
    tabSet(t, str("lo"), num((double)(a & 0xFFFFFFFFu)));
    return obj(t);
}

#define TH(name, fn) tabSet(h, str(name), apair((uint64_t)(uintptr_t)&fn))
void traceCallHelpers(Table *h) {
    TH("uvsetn", traceUvsetNum);
    TH("uvseto", traceUvsetObj);
    TH("uvsetp", traceUvsetPri);
    TH("uclo", traceUclo);
    TH("closureNew", traceClosureNew);
}
#undef TH

// ---------------------------------------------------------------- natives

// True for a Lua closure (a native is also a Lua `function`, so type() alone
// cannot tell the recorder which call path to take).
NAT(nativeTraceIsClo) {
    (void)nargs;
    RET(0, boo(isKind(ARG(0), O_CLO)));
    return 1;
}

// The number of extra actuals of the current vararg frame (0 for a plain
// frame): frame layout is base = func + 1 + actual.
NAT(nativeTraceVargcount) {
    (void)args; (void)nargs;
    // The frame being recorded, not the recorder's own Lua frame above it.
    Frame *rec = traceRecordedFrame();
    Frame *f = rec ? rec : G.frame;
    RET(0, num((double)((int)(f->base - f->func) - 1)));
    return 1;
}

// The upvalue descriptors of a prototype: {1-based index -> local slot >= 0,
// parent upvalue -n-1}.  The recorder spills the captured local slots before
// the capture helper reads them from the Lua stack.
NAT(nativeTraceProtoUvdesc) {
    (void)args; (void)nargs;
    if (!isKind(ARG(0), O_PRO)) fail("trace: uvdesc wants a proto");
    Proto *p = (Proto *)asObj(ARG(0));
    Table *t = newTablePrealloc(0, (int)p->nupvals);
    for (uint32_t j = 0; j < p->nupvals; j++)
        tabSet(t, num((double)j + 1), num((double)p->uvdesc[j]));
    RET(0, obj(t));
    return 1;
}

NAT(nativeTraceCloProto) {
    (void)nargs;
    Value v = ARG(0);
    if (!isKind(v, O_CLO)) fail("trace: cloproto wants a closure");
    RET(0, obj(((Closure *)asObj(v))->p));
    return 1;
}

#define TV(name, fn) tabSet(t, str(name), obj(newNative(fn)))
void traceCallNatives(Table *t) {
    TV("isclo", nativeTraceIsClo);
    TV("vargcount", nativeTraceVargcount);
    TV("cloproto", nativeTraceCloProto);
    TV("protouvdesc", nativeTraceProtoUvdesc);
}
#undef TV

// ------------------------------------------------------- function hot entry

// Log one recorded start/abort line in the same shape vm/trace.c uses.
static void logAt(const char *what, Proto *p, uint32_t pci, Str *why) {
    Str *name = p->name;
    uint32_t line = (p->lines && pci < p->ncode) ? p->lines[pci] : 0;
    if (why)
        fprintf(stderr, "%s %.*s at %.*s:%u\n", what, (int)why->len, why->data,
                name ? (int)name->len : 1, name ? name->data : "?", line);
    else
        fprintf(stderr, "%s %.*s:%u\n", what, name ? (int)name->len : 1,
                name ? name->data : "?", line);
}

// The interpreter has just pushed `cl`'s frame; its first instruction is about
// to be dispatched.  Count the call and, when the hot counter underflows, ask
// the recorder for a function-entry root trace.
bool traceHotcall(Closure *cl, int nargs) {
    if (!G.hotcall) return false;  // function-entry traces off (LJ_HOTCALL=0)
    Proto *p = cl->p;
    uint16_t *cell = &G.hotcallCount[((uintptr_t)p->code >> 2) & 63];
    *cell = G.hotcall;
    if (!G.jitOn) { *cell = 0xFFFFu; return false; }
    if (G.jitPaused || G.inRecorder || G.recording) return false;
    // One root trace per prototype: the first installed one owns the proto.
    if (p->jtrace) return false;
    Frame *fr = G.frame;
    uint32_t pci = (uint32_t)(fr->pc - p->code);
    if (pci >= p->ncode) return false;
    // The recorder runs on the C stack above this frame; keep its whole
    // register window and the arguments visible.
    Value *savedTop = G.top;
    // Above the frame window too: a multret call's results may sit above it.
    {
        Value *min = fr->base + p->framesize;
        G.top = savedTop > min ? savedTop : min;
    }
    loadTraceBundle();
    if (isNil(G.traceStart)) {
        G.top = savedTop;
        *cell = 0xFFFFu;
        return false;
    }
    Value args[4] = { obj(cl), num((double)pci), str("root"), num((double)nargs) };
    Value res[3];
    G.inRecorder = 1;
    int n = callBound(G.traceStart, args, 4, res, 3, 3);
    G.inRecorder = 0;
    G.top = savedTop;
    if (n >= 1 && !isFalsy(res[0])) {
        G.recording = 1;
        if (G.jitlog) logAt("trace start", p, pci, NULL);
        return true;
    }
    if (G.jitlog && n >= 3 && isKind(res[2], O_STR))
        logAt("trace abort", p, pci, (Str *)asObj(res[2]));
    double b = (n >= 2 && isNum(res[1])) ? asNum(res[1]) : (double)G.hotcall;
    if (!(b >= 1.0 && b <= 65535.0)) b = 65535.0;
    *cell = (uint16_t)b;
    return false;
}
