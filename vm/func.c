// lj — calls, closures, upvalues, frames, errors and tracebacks (PLAN.md).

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
        const uint32_t *fpc = f->pc;
        int pc = fpc ? (int)(fpc - p->code) : -1;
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

Closure *newClosure(Proto *proto) {
    size_t bytes = sizeof(Closure) + (size_t)proto->nupvals * sizeof(Upval *);
    Closure *cl = gcAlloc(bytes, O_CLO);
    cl->p = proto;
    if (proto->nupvals) memset(cl->uv, 0, (size_t)proto->nupvals * sizeof(Upval *));
    return cl;
}

// One sorted list, descending by stack address; closing is a prefix walk.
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

// Defined in interp.c beside the dispatch loop: the interpreted call path has
// to inline this, and a cross-unit call per Lua call is measurable.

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

// The libm-binding shape `double f(double, ...)`: every argument is a Lua
// number and every parameter is a double, so the call needs no conversion, no
// temporary and no per-class register assignment -- SysV passes doubles in
// xmm0-7 and returns the result in xmm0.  ffiCallCode's general marshalling
// costs an order of magnitude more than the callee itself.
static inline bool ffiFastDouble(FFun *f, Value *args, int nargs, int nres, Value *ret) {
    if (nres == 0 || !ret || f->ret != F_DOUBLE || nargs != (int)f->nargs || nargs > 4)
        return false;
    double a[8];
    for (int i = 0; i < nargs; i++) {
        if (f->args[i] != F_DOUBLE || !isNum(args[i])) return false;
        a[i] = asNum(args[i]);
    }
    // A double argument cannot carry a Lua callback, so no reentry can need
    // G.top, but keep the frame's registers above it anyway: cheap and it
    // keeps the invariant for anything the callee reaches indirectly.
    Value *savedTop = G.top;
    Frame *fr = G.frame;
    if (fr && fr->end > G.top) G.top = fr->end;
    double r;
    switch (nargs) {
    case 0: r = ((double (*)(void))f->fn)(); break;
    case 1: r = ((double (*)(double))f->fn)(a[0]); break;
    case 2: r = ((double (*)(double, double))f->fn)(a[0], a[1]); break;
    case 3: r = ((double (*)(double, double, double))f->fn)(a[0], a[1], a[2]); break;
    case 4: r = ((double (*)(double, double, double, double))f->fn)(a[0], a[1], a[2], a[3]); break;
    default: return false;
    }
    G.top = savedTop;
    ret[0] = numCanonical(r);
    return true;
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
    if (isKind(fn, O_FFN)) {
        FFun *ff = (FFun *)asObj(fn);
        if (ffiFastDouble(ff, args, nargs, nres, ret)) return 1;
        int r = ffiCall(ff, args, nargs, nres == 0 ? NULL : ret);
        return nres == 0 ? 0 : r;
    }
    // A callback is a function-pointer cdata; calling it is an FFI call.
    if (isKind(fn, O_CD)) {
        CData *cd = (CData *)asObj(fn);
        const CType *t = cd->ct;
        if (t->ct == CT_PTR && t->base && t->base->ct == CT_FN) t = t->base;
        if (t->ct == CT_FN) {
            void *code;
            memcpy(&code, cd->data, sizeof code);
            if (!code) fail("attempt to call a null function pointer");
            int r = ffiCallCode(t, code, args, nargs, nres == 0 ? NULL : ret);
            return nres == 0 ? 0 : r;
        }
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
