// lj — calls, closures, upvalues, frames, errors and tracebacks.
//
// Interpreted calls do not recurse through C: the callee's registers live above
// the caller's in G.stack, ljPushFrame moves the parameters into place and
// interpLoop switches frames.  C recursion remains only for natives,
// metamethods and pcall, and callDepth bounds it.

#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "lj.h"

// ASan grows C frames several times over; keep the guard reachable there so a
// runaway native/metamethod chain raises a catchable "stack overflow".
#if defined(__SANITIZE_ADDRESS__)
#define LJ_ASAN_BUILD 1
#elif defined(__has_feature)
#if __has_feature(address_sanitizer)
#define LJ_ASAN_BUILD 1
#endif
#endif
#ifndef LJ_ASAN_BUILD
#define LJ_ASAN_BUILD 0
#endif

#if LJ_ASAN_BUILD
#define LJ_CCALL_LIMIT 512
#else
#define LJ_CCALL_LIMIT 4000
#endif

GState G;

void callDepthEnter(void) {
    if (++G.callDepth > LJ_CCALL_LIMIT) fail("stack overflow");
}

void callDepthLeave(void) {
    if (G.callDepth > 0) G.callDepth--;
}

// --- errors ----------------------------------------------------------------

void throwValue(Value v) {
    if (G.errJmp) {
        G.errValue = v;
        longjmp(*G.errJmp, 1);
    }
    fputs("lj: ", stderr);
    writeValue(stderr, v);
    fputc('\n', stderr);
    if (G.nframes) fputs("stack traceback:\n", stderr);
    for (int i = G.nframes - 1; i >= 0; i--) {
        Frame *f = &G.frames[i];
        Proto *p = f->cl->p;
        int pc = f->pc ? (int)(f->pc - p->code) : -1;
        const char *name = p->name ? p->name->data : "?";
        if (p->lines && pc >= 0 && (uint32_t)pc < p->ncode && p->lines[pc])
            fprintf(stderr, "  at %s:%u:%u\n", name, p->lines[pc],
                    p->cols ? p->cols[pc] : 0);
        else
            fprintf(stderr, "  at %s: (unknown position)\n", name);
    }
    exit(1);
}

void fail(const char *msg) { throwValue(newStr(msg, (uint32_t)strlen(msg))); }

// --- closures and upvalues -------------------------------------------------

Closure *newClosure(Proto *proto) {
    size_t bytes = sizeof(Closure) + (size_t)proto->nupvals * sizeof(Upval *);
    Closure *cl = gcAlloc(bytes, O_CLO);
    cl->p = proto;
    if (proto->nupvals) memset(cl->uv, 0, (size_t)proto->nupvals * sizeof(Upval *));
    return cl;
}

// One sorted list, descending by stack address (PUC Lua's layout).  The head is
// the highest open slot, so closing at a level is a prefix walk.
Upval *findUpval(Value *slot) {
    Upval *u = G.openupval;
    Upval **link = &G.openupval;
    while (u && u->v > slot) {
        link = &u->next;
        u = u->next;
    }
    if (u && u->v == slot) return u;
    Upval *n = gcAlloc(sizeof(Upval), O_UPV);
    n->v = slot;
    n->closed = NIL;
    n->next = u;
    *link = n;
    return n;
}

void closeUpvals(Value *level) {
    Upval *u = G.openupval;
    while (u && u->v >= level) {
        u->closed = *u->v;
        u->v = &u->closed;
        G.openupval = u->next;
        u = G.openupval;
    }
}

// --- frames ----------------------------------------------------------------

void ljPushFrame(Closure *cl, Value *func, int nargs, int32_t nres) {
    Proto *p = cl->p;
    if (G.nframes >= LJ_MAXFRAMES) fail("stack overflow");
    int need = 1 + nargs + (int)p->framesize;
    if (func + need > G.stack + LJ_STACK) fail("stack overflow");

    Value *base;
    if (p->isvararg) {
        // PUC 5.1 scheme: the actuals stay where they are, the fixed parameters
        // are copied above all of them, and the registers start after that.
        // Extra actuals therefore sit at func+1+numparams, below base.
        int actual = nargs;
        if (actual < p->numparams) {
            for (int i = actual; i < p->numparams; i++) func[1 + i] = NIL;
            actual = p->numparams;
        }
        base = func + 1 + actual;
        if (base + p->framesize > G.stack + LJ_STACK) fail("stack overflow");
        for (int i = 0; i < p->numparams; i++) base[i] = func[1 + i];
    } else {
        base = func + 1;
        for (int i = nargs; i < p->numparams; i++) base[i] = NIL;
    }
    if (base + p->framesize > G.stack + LJ_STACK) fail("stack overflow");

    Frame *f = &G.frames[G.nframes++];
    f->cl = cl;
    f->pc = p->code;
    f->base = base;
    f->func = func;
    f->nres = nres;
    f->inrbo = 0;
    G.frame = f;
    G.top = base + p->framesize;

    if (G.tier > 0 && --p->hot <= 0) tierUp(p, p->code);
}

int ljRunFrame(Closure *cl, Value *func, int nargs, int32_t nres) {
    int baseFrames = G.nframes;
    ljPushFrame(cl, func, nargs, nres);
    return interpLoop(baseFrames);
}

// --- C-initiated calls -----------------------------------------------------

// A pooled argument buffer for __call hops.  The slots are static so deep
// metamethod recursion does not put REGS-sized arrays on the C stack.
#define LJ_MAX_ARGS 256
typedef struct Scratch { Value args[LJ_MAX_ARGS]; } Scratch;
#define SCRATCH_INLINE 32
static Scratch scratchInline[SCRATCH_INLINE];
static Scratch **scratchSpill;
static size_t scratchSpillCap, scratchDepth;

static Scratch *scratchEnter(void) {
    size_t level = scratchDepth++;
    if (level < SCRATCH_INLINE) return &scratchInline[level];
    if (level >= scratchSpillCap) {
        size_t cap = level + 16;
        Scratch **grown = realloc(scratchSpill, cap * sizeof *grown);
        if (!grown) fail("out of memory");
        for (size_t i = scratchSpillCap; i < cap; i++) grown[i] = NULL;
        scratchSpill = grown;
        scratchSpillCap = cap;
    }
    if (!scratchSpill[level]) {
        scratchSpill[level] = malloc(sizeof(Scratch));
        if (!scratchSpill[level]) fail("out of memory");
    }
    return scratchSpill[level];
}

static void scratchLeave(Scratch *s) { (void)s; scratchDepth--; }

size_t ljScratchDepth(void) { return scratchDepth; }
void ljScratchRestore(size_t depth) { scratchDepth = depth; }

static int callRec(Value fn, Value *args, int nargs, Value *ret, int nres, int cap, int hops);

static int callMeta(Value fn, Value *args, int nargs, Value *ret, int nres, int cap, int hops) {
    if (hops > 64) fail("'__call' chain too long");
    Value handler = getmeta(fn, MM_CALL);
    if (isNil(handler)) fail("attempt to call a non-function value");
    Scratch *s = scratchEnter();
    if (nargs + 1 > LJ_MAX_ARGS) fail("too many arguments");
    s->args[0] = fn;
    if (nargs) memcpy(s->args + 1, args, (size_t)nargs * sizeof(Value));
    int n = callRec(handler, s->args, nargs + 1, ret, nres, cap, hops + 1);
    scratchLeave(s);
    return n;
}

static int callRec(Value fn, Value *args, int nargs, Value *ret, int nres, int cap, int hops) {
    if (isKind(fn, O_CLO)) {
        Closure *cl = (Closure *)asObj(fn);
        Proto *p = cl->p;
        Value *savedTop = G.top;
        Value *func = G.top;
        size_t need = 1 + (size_t)nargs + p->framesize;
        if (func + need > G.stack + LJ_STACK) fail("stack overflow");
        *func = fn;
        if (nargs) memcpy(func + 1, args, (size_t)nargs * sizeof(Value));
        G.top = func + 1 + nargs;
        int n = ljRunFrame(cl, func, nargs, nres < 0 ? -1 : nres);
        int want = nres < 0 ? n : nres;
        if (want > cap) want = cap;
        for (int i = 0; i < want; i++) ret[i] = i < n ? func[i] : NIL;
        G.top = savedTop;
        return n;
    }
    if (isKind(fn, O_NAT)) {
        Native *nat = (Native *)asObj(fn);
        G.nativeRetCap = cap < 0 ? 0 : cap;
        return nat->fn(args, nargs, ret);
    }
    if (isKind(fn, O_FFN)) return callForeign((FFun *)asObj(fn), args, nargs, ret, cap);
    if (isKind(fn, O_CT)) {
        // A ctype is callable through its shared metatable's __call.
        return callMeta(fn, args, nargs, ret, nres, cap, hops);
    }
    return callMeta(fn, args, nargs, ret, nres, cap, hops);
}

int callBound(Value fn, Value *args, int nargs, Value *ret, int nres, int cap) {
    if (nargs < 0) nargs = 0;
    callDepthEnter();
    int n = callRec(fn, args, nargs, ret, nres, cap, 0);
    callDepthLeave();
    return n;
}

int call(Value fn, Value *args, int nargs, Value *ret, int nres) {
    int cap = nres >= 0 ? nres : LJ_MAX_ARGS;
    return callBound(fn, args, nargs, ret, nres, cap);
}

Value call1(Value fn, Value a, Value b) {
    Value args[2] = { a, b }, r = NIL;
    call(fn, args, 2, &r, 1);
    return r;
}
