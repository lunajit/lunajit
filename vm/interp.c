#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "cdata.h"
#include "convert.h"
#include "error.h"
#include "ffi.h"
#include "gc.h"
#include "interp.h"
#include "meta.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

Value stack[STACK];
size_t stackTop;

// The open-upvalue list of every live frame, one per frame slot.
//
// An Upval on such a list is reachable from nothing else: while it is open its
// only owners are the list and the closures that captured it, and a closure
// built before the Upval was linked (or a frame holding an Upval no closure
// references yet) leaves the list as the sole reference.  The interpreter runs
// with a C stack frame whose local would be the natural home for the head, but
// the collector cannot reliably find a local — the conservative scan is a
// heuristic, and its failure mode here is silent: the Upval is freed, its slot
// freed, the arena recycles the object, and the frame later dereferences a null
// slot pointer.
//
// So the heads live here instead, indexed the same way frames are (by their
// offset in stack[]), and the collector marks the whole array.  The list a
// frame owns is empty whenever the frame is not running, so a stale entry is
// harmless: it is either NULL or an Upval some live frame still owns.
#define MAXFRAMES (STACK / REGS)
static Upval *openLists[MAXFRAMES];

static void markOpenLists(void) {
    for (size_t i = 0; i < MAXFRAMES; i++)
        for (Upval *u = openLists[i]; u; u = u->next)
            gcMarkObj(u);
}
Value globals = NIL;
Value compilerFn = NIL;
const CType *jitType;

// A JIT-compiled function's machine code uses this calling convention: rdi =
// argument Values, esi = nargs, rdx = result Value slot, rcx = the constant
// Values, r8 = the closure the code was compiled from (for GETUPV/SETUPV/
// CLOSURE), r9 = nres (for truncating dynamic returns). It returns the number
// of results written, or -1 to bail out to the interpreter. A function that
// keeps bailing is blacklisted and stays in the interpreter.
typedef int (*JitFn)(Value *args, int nargs, Value *ret, const void *consts,
                     void *cl, long nres);

#define JIT_MAX_BAILS 16
// Its address is published to generated code (jit.rt), which makes the same
// check inline; a macro cannot be taken the address of.

// Registered once, from run()'s first entry: the collector must mark
// openLists (see its definition) on every collection.
static int openListsHooked;

// ---------------------------------------------------------------- hot calls
//
// Like every method JIT (and LuaJIT's and V8's counters), a closure's proto
// counts its calls; when the count crosses the threshold, the VM hands the
// proto to the Lua-side jit (jit._hot), which compiles it or fails. The
// result lives on the proto: future call()s of any closure sharing it go
// straight to the machine code. LJ_NOJIT turns the counters off;
// LJ_JIT_HOT tunes the threshold.

#define JIT_HOT 56

static int jitThreshold = -1;   // <0: unresolved
static int jitEnabled = 1;      // jit.on()/jit.off() flip this; LJ_NOJIT starts it off
// Compiling runs Lua helpers (the bundled compiler, JIT reflection, and FFI).
// Those helpers must not recursively become hot while they inspect VM memory.
int jitCompiling;

static int jitThresholdGet(void) {
    if (jitThreshold < 0) {
        const char *s = getenv("LJ_JIT_HOT");
        if (getenv("LJ_NOJIT")) jitEnabled = 0;
        jitThreshold = s ? atoi(s) : JIT_HOT;
    }
    return jitThreshold;
}

// jit.on()/jit.off() (see natJitOn/natJitOff): 0 turns off both the hot
// counters and dispatch into already-compiled machine code.
void jitSetEnabled(int on) { jitEnabled = on != 0; }

// Runs one invocation of `j`'s machine code for the calling closure `cl`
// (NULL: the fallback). The code is shared by every closure of the proto, so
// it reads upvalues through r8 — that is why the actual calling closure is
// passed, not the fallback. Returns the code's raw result (a result count, a
// region continuation pc, or <0 for a bail); the caller decides what counts
// as a bail and bumps `bails` itself. When the JIT is off or the bail limit
// is already spent the code is not run and -1 is returned.
static int jitRunCode(Jit *j, Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    if (!jitEnabled || j->bails > JIT_MAX_BAILS) return -1;
    j->calls++;
    Closure *use = cl ? cl : asObj(j->fallback);
    return ((JitFn)j->code)(args, nargs, ret, j->consts, use, nres);
}

static void jitHot(Closure *cl, int fromLoop) {
    Proto *p = cl->proto;
    // A trigger during another compile must not recursively start a compile
    // (the compiler itself is running, so this proto is a helper it called).
    // Reset instead of blacklisting: the blacklist is permanent, and a
    // helper like table.concat would then never compile in user code.
    if (jitCompiling) { p->calls = 0; return; }
    // The JIT implementation is compilation infrastructure. Its helper
    // closures can recursively trigger hot compilation, so keep only this
    // bundle interpreted. The compiler and standard library remain eligible.
    const char *name = p->srcName;
    if (name && (!strcmp(name, "<jit>") || !strcmp(name, "<compiler>"))) {
        p->jit = FALSE;
        p->region = FALSE;
        p->region2 = FALSE;
        return;
    }
    // jit._hot is resolved fresh: at startup the counters can cross the
    // threshold before the jit bundle has published the global, and a cached
    // failure would turn the jit off for the whole process.
    Value m = tabGet(asObj(globals), str("jit"));
    Value h = isKind(m, O_TAB) ? tabGet(asObj(m), str("_hot")) : NIL;
    if (!isKind(h, O_CLO)) {
        // Not loaded yet.  Pulling the bundle in here is the whole reason it
        // can stay out of startup: this is the first moment anything has asked
        // for it.  The counter is reset so the burst that triggered it does not
        // also count towards a whole-function compile.
        loadJitBundle();
        m = tabGet(asObj(globals), str("jit"));
        h = isKind(m, O_TAB) ? tabGet(asObj(m), str("_hot")) : NIL;
        if (!isKind(h, O_CLO)) { p->calls = 0; return; }
    }
    p->jit = FALSE;   // blacklist first: a failing compile never retries
    // The Lua-side compiler lowers declared parameters into its generated
    // frame, so ordinary hot calls and whole-function fallbacks may compile
    // parameterized closures too.
    Value args[2] = { obj(cl), boo(fromLoop) }, ret[1];
    int n = fromLoop ? 2 : 1;
    jitCompiling++;
    int got = call(h, args, n, ret, 1);
    jitCompiling--;
    if (got == 1 && isKind(ret[0], O_CD)) {
        p->jit = ret[0];
        if (profEnabled) profCompiledFn();
    }
}

// A numeric for-loop's back-edge crossed the hot threshold: hand the closure
// and the FLOOP's pc (1-based) to jit._hotloop, which compiles the loop
// region to machine code. From then on the FLOOP case runs the region
// directly; a guard failure inside returns to the interpreter at the FPREP
// (the region body has no observable side effects, so re-running it is
// exact). Two region slots per proto: the two most common hot loops per
// function each get their own region; a further hot loop stays interpreted.
static void jitHotLoop(Closure *cl, int floopPc) {
    Proto *p = cl->proto;
    // Pick a free slot before the blacklist checks, so a failure only
    // blacklists the slot this loop would have used.
    Value *slot;
    int32_t *slotPc;
    if (isNil(p->region)) { slot = &p->region; slotPc = &p->regionPc; }
    else if (isNil(p->region2)) { slot = &p->region2; slotPc = &p->regionPc2; }
    else { p->calls = 0; return; }   // both slots taken: stay interpreted
    // A trigger during another compile must not recursively start a compile
    // (the compiler itself is running, so this proto is a helper it called).
    // Reset instead of blacklisting: the blacklist is permanent, and a
    // helper like table.concat would then never compile in user code.
    if (jitCompiling) { p->calls = 0; return; }
    // The JIT implementation's own loops must never compile themselves
    // (the compiler inspects VM memory while it runs).
    const char *name = p->srcName;
    if (name && (!strcmp(name, "<jit>") || !strcmp(name, "<compiler>"))) {
        *slot = FALSE;
        return;
    }
    Value m = tabGet(asObj(globals), str("jit"));
    Value h = isKind(m, O_TAB) ? tabGet(asObj(m), str("_hotloop")) : NIL;
    if (!isKind(h, O_CLO)) {
        // See jitHot: this is the first moment anything has asked for the
        // bundle, and it is why the bundle can stay out of startup.
        loadJitBundle();
        m = tabGet(asObj(globals), str("jit"));
        h = isKind(m, O_TAB) ? tabGet(asObj(m), str("_hotloop")) : NIL;
        if (!isKind(h, O_CLO)) { p->calls = 0; return; }
    }
    *slot = FALSE;   // blacklist first: a failing compile never retries
    Value args[2] = { obj(cl), num(floopPc + 1) }, ret[1];
    jitCompiling++;
    int got = call(h, args, 2, ret, 1);
    jitCompiling--;
    if (got == 1 && isKind(ret[0], O_CD)) {
        *slot = ret[0];
        *slotPc = floopPc;
        if (profEnabled) profCompiledRegion();
        // The region owns the loop now; zero the counter so the back-edge
        // bursts that triggered it don't immediately also trigger a
        // whole-function compile (wasteful for one-shot calls like a
        // single strBytes over a long string).
        p->calls = 0;
    } else {
        // The region could not be compiled (dynamic calls, closures, ...):
        // fall back to the whole-function compiler, whose restartable
        // invocation covers those ops.
        jitHot(cl, 1);
    }
}

// no_sanitize("function"): the call target is raw machine code on an mmap'd
// page; clang's function sanitizer would look for a CFI cookie in front of it.
#if defined(__clang__)
__attribute__((no_sanitize("function")))
#endif
// Runs the compiled proto's machine code for the calling closure `cl` (NULL
// when the jit cdata itself was called directly). A guard failure re-runs
// the invocation with the closure that was actually called, so its upvalues
// are the right ones; run() interprets directly, so the shared proto->jit
// cannot re-enter this function.
static int callJit(CData *j, Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    Jit *jit = (Jit *)j->data;
    int got = jitRunCode(jit, cl, args, nargs, ret, nres);
    if (got >= 0) {
        if (nres >= 0 && got > nres) got = nres;
        if (profEnabled) profJitCall();
        return got;
    }
    // The code ran and bailed (when it was skipped, jitRunCode left bails
    // alone): count the bail and fall back to the interpreter.
    if (jitEnabled && jit->bails <= JIT_MAX_BAILS) jit->bails++;
    Closure *use = cl ? cl : asObj(jit->fallback);
    return run(use, args, nargs, ret, nres);
}

// ---------------------------------------------------------------- jit runtime
//
// The helpers below are the generated code's window into the VM: the
// Lua-side jit reads their addresses through the jit.rt native (see
// natJitRt in natives.c) and emits bare SysV calls to them for the ops
// that need VM services (tables, strings, globals). Signatures take and
// return Values by value, so a call needs no marshalling. A helper may
// allocate or run metamethods; a collection triggered under it stays safe
// because the GC scans the C stack conservatively, and the generated
// code's register slots live in an ordinary stack frame on it.
// The interpreter's own op cases call the same helpers, so the two never
// drift apart.

// The generated code's slow path: every jitRt* helper is a call out of
// machine code, counted per helper so the report shows which VM services
// the compiled code leans on.
#define PROF_RT(k) do { if (profEnabled) profRt(k); } while (0)

// The GETTAB/GETFIELD fast paths: a plain table answers directly, and so
// does the common one-level __index chain (instance -> class table).  Fills
// *out and returns true when handled; false sends the caller to index().
static inline bool gettabFast(Value t, Value k, Value *out) {
    if (!isKind(t, O_TAB)) return false;
    Table *tt = asObj(t);
    Value v = tabGet(tt, k);
    if (!isNil(v)) { *out = v; return true; }
    if (!tt->meta) { *out = NIL; return true; }
    Value h = tabGet(tt->meta, mmName[MM_INDEX]);
    if (isKind(h, O_TAB)) {
        Table *t2 = asObj(h);
        v = tabGet(t2, k);
        if (!isNil(v) || !t2->meta) { *out = v; return true; }
    }
    return false;
}

// GETTAB on a byte-pointer cdata (the pattern engine's zero-copy string
// scan): p[key] for a non-negative integer key, boxed as a number — the
// same read the generic cdataGet performs.  Mirrors the JIT's
// emitFastGetByte fast path, so both engines read pattern bytes as raw
// memory instead of table slots.
static inline bool getByteCdata(Value t, Value k, Value *out) {
    if (!isKind(t, O_CD) || !isNum(k)) return false;
    CData *c = asObj(t);
    if (c->ct->ct != CT_PTR || !c->ct->base || c->ct->base->ct != CT_U8) return false;
    double d = asNum(k);
    int64_t i = (int64_t)d;
    if (i < 0 || (double)i != d) return false;
    void *p;
    memcpy(&p, c->data, 8);
    *out = num((double)((uint8_t *)p)[i]);
    return true;
}

// The SETTAB/SETFIELD fast path: a raw write when the slot already holds a
// value or no metatable could route the store through __newindex.  The
// common paths — an occupied array slot and a hash write on a table without
// a metatable — write inline, so the interpreter's hot table stores never
// call out to tabSet.  Returns true when handled; false sends the caller to
// newindex().  always_inline: the interpreter's SETTAB/SETFIELD cases are
// its hottest stores, and gcc -O2 otherwise emits this as a call (it calls
// the non-inlinable tabSet on its slow paths), which cost ~12% of the
// tables benchmark.
#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline bool settabFast(Value t, Value k, Value v) {
    if (!isKind(t, O_TAB)) return false;
    Table *tt = asObj(t);
    // Sealed/frozen tables write through tabSet, which enforces the flags
    // (existing keys stay writable on a sealed table).  The check is a byte
    // load from the header's cache line, next to the kind check above.
    if (tt->flags & (TB_FROZEN | TB_SEALED)) { tabSet(tt, k, v); return true; }
    if (isNil(k) || (isNum(k) && asNum(k) != asNum(k))) { tabSet(tt, k, v); return true; }
    uint32_t ai;
    if (arrayKey(k, &ai)) {
        if (ai <= tt->alen) {
            if (!tt->meta || !isNil(tt->arr[ai - 1])) {
                gcSet(&tt->arr[ai - 1], v);
                return true;
            }
            // A nil slot behind a metatable: the key is absent, so __newindex
            // decides (unless the key lives in the hash part).
            if (!isNil(tabGet(tt, k))) { tabSet(tt, k, v); return true; }
            return false;
        }
        // A plain append past the border with room in the array part needs no
        // tabSet call: write the slot and extend the border, exactly like
        // tabSet's append path (which still handles growth).  Metatables
        // route through __newindex instead, as tabSet would.
        if (!tt->meta && ai == tt->alen + 1 && !isNil(v) && ai <= tt->acap) {
            gcSet(&tt->arr[ai - 1], v);
            tt->alen = ai;
            return true;
        }
        // Growth, sparse keys, or deletes: tabSet's full rules apply.
        if (!tt->meta || !isNil(tabGet(tt, k))) { tabSet(tt, k, v); return true; }
        return false;
    }
    if (!tt->meta) {
        // Raw hash write: probe inline, growing only when the table is
        // actually full (tabSet then applies its full rules).
        Value nk = normKey(k);
        if (tt->n >= (tt->cap + 1) / 2) { tabSet(tt, k, v); return true; }
        Slot *s = findSlot(tt->slots, tt->cap, nk);
        if (isNil(s->key)) { gcSet(&s->key, nk); tt->n++; }
        gcSet(&s->val, v);
        return true;
    }
    if (!isNil(tabGet(tt, k))) { tabSet(tt, k, v); return true; }
    return false;
}

// The key of a GETFIELD/SETFIELD op: the constant index in c, with the
// LOADK convention that out-of-range indices read as nil (the index is
// validated at load, so only the nil constant 0 is special-cased here).
static inline Value constKey(const Proto *p, uint8_t c) {
    return p->consts[c];
}

Value jitRtGettab(Value t, Value k) {
    PROF_RT(RT_GETTAB);
    Value v;
    if (gettabFast(t, k, &v)) return v;
    return index(t, k);
}

void jitRtSettab(Value t, Value k, Value v) {
    PROF_RT(RT_SETTAB);
    if (!settabFast(t, k, v)) newindex(t, k, v);
}

Value jitRtNewtab(int asize, int hsize) {
    PROF_RT(RT_NEWTAB);
    return obj(newTableSized((uint32_t)asize, (uint32_t)hsize));
}

Value jitRtConcat(Value x, Value y) {
    PROF_RT(RT_CONCAT);
    char xb[32], yb[32];
    uint32_t xl, yl;
    if ((!isNum(x) && !isKind(x, O_STR) && !isKind(x, O_CD)) ||
        (!isNum(y) && !isKind(y, O_STR) && !isKind(y, O_CD)))
        return metaBin(MM_CONCAT, x, y, "attempt to concatenate a non-string value");
    const char *xs = toStr(x, xb, &xl), *ys = toStr(y, yb, &yl);
    // Short concatenations (the common case) build in a stack buffer, so a
    // string concat never touches malloc/free.
    char small[64];
    char *buf = xl + yl + 1 <= sizeof small ? small : malloc(xl + yl + 1);
    if (!buf) fail("out of memory");
    memcpy(buf, xs, xl);
    memcpy(buf + xl, ys, yl);
    Value v = newStr(buf, xl + yl);
    if (buf != small) free(buf);
    return v;
}

Value jitRtGlobals(void) { PROF_RT(RT_GLOBALS); return globals; }

// pow for the POW op: not a Value helper like the others but a bare f64
// function the generated code calls with its operands already in xmm
// registers, exactly like an inlined foreign call. Calling the same libm
// pow the interpreter's ARITH macro calls keeps results bit-identical.
double jitRtPow(double x, double y) { PROF_RT(RT_POW); return pow(x, y); }

Value jitRtLen(Value x) {
    PROF_RT(RT_LEN);
    Value h = getmeta(x, MM_LEN);
    if (!isNil(h)) return call1(h, x, x);
    if (isKind(x, O_STR)) return num(((Str *)asObj(x))->len);
    if (isKind(x, O_TAB)) return num(tabLen(asObj(x)));
    fail("attempt to get length of a non-string/table value");
    return NIL;   // unreachable: fail longjmps
}

// --------------------------------------------------- jitRtCall scratch
//
// Marshalling buffers for jitRtCall.  They cannot be locals: a REGS-sized
// pair is 4 KB, and generated code calls this helper once per Lua call, so
// every level of a recursive compiled function put another 4 KB on the C
// stack — deep recursion then died with SIGSEGV instead of raising "stack
// overflow", the same failure the CallState table below shows.
//
// They cannot be one shared static buffer either.  A call out of generated
// code re-enters run() (a metamethod, pcall, another compiled function), and
// that path can reach this helper again while the outer invocation is still
// using its buffer.
//
// A stack of buffers keyed by nesting depth is both reentrant and cheap: the
// first SCRATCH_INLINE levels are statics, so the ordinary non-reentrant call
// allocates nothing, and the rest spill to the heap.  Depth is tracked as the
// number of live slabs, so the arena is automatically back to empty when the
// outermost invocation returns.
typedef struct Scratch { Value args[REGS], out[REGS]; } Scratch;

#define SMALL_ARGS 8
#define SMALL_OUT  4

#define SCRATCH_INLINE 64
static Scratch scratchInline[SCRATCH_INLINE];
// One slab per nesting level above SCRATCH_INLINE, grown on demand.  Only the
// levels in use are dereferenced, so a longjmp that skips a release (a
// metamethod or pcall raising through generated code) leaves an entry the next
// use at that depth reclaims; the array is bounded by the deepest nesting the
// program has reached.
static Scratch **scratchSpill;
static size_t scratchSpillCap;
static size_t scratchDepth;      // live invocations, across all levels

// The spilled path, kept out of line: the inline levels are the common case,
// and this function's C stack frame would otherwise be added to every call.
__attribute__((noinline))
static Scratch *scratchSpillGet(size_t level) {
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

static inline Scratch *scratchEnter(void) {
    size_t level = scratchDepth++;
    if (level < SCRATCH_INLINE) return &scratchInline[level];
    return scratchSpillGet(level);
}

static inline void scratchLeave(Scratch *s) {
    scratchDepth--;
    (void)s;
}

// A general CALL. The generated code's register slots descend from the
// given addresses (slot r+1 is 8 bytes below slot r), so the arguments are
// marshalled into ascending buffers for the VM's call() and the results
// copied back. want < 0 keeps every result and reports the count (the
// generated code tracks it as the frame top); want >= 0 truncates and pads
// with nil, exactly like the interpreter's CALL case. maxout bounds the
// results to the slots the generated frame actually has.
// The dispatch both paths use: a compiled callee runs its machine code
// directly, skipping call()'s generic dispatch.  This is the recursion hot
// path; callJit falls back to the interpreter on a bail, exactly as call() does.
static int callDispatch(Value fn, Value *args, int nargs, Value *out, int want) {
    if (isKind(fn, O_CLO)) {
        Value j = ((Closure *)asObj(fn))->proto->jit;
        if (isKind(j, O_CD)) return callJit(asObj(j), asObj(fn), args, nargs, out, want);
    }
    return call(fn, args, nargs, out, want);
}

// The slow path: argument lists or result counts too wide for the frame-local
// buffers below.  Out of line, so its own C frame is not added to every call,
// and it draws from the shared pool, which is bounded by nesting rather than by
// frame size, so the C stack per call stays small however deep recursion goes.
__attribute__((noinline))
static int jitRtCallBig(Value fn, const Value *argA, int nargs, Value *slotA,
                        int want, int maxout) {
    Scratch *sc = scratchEnter();
    Value *restrict args = sc->args, *restrict out = sc->out;
    for (int j = 0; j < nargs; j++) args[j] = argA[-j];
    // The same direct entry the small path takes, and it is the common case
    // here: want < 0 ("keep every result") is what a call written as an
    // operand compiles to -- `s + f(i)`, `f():g()`, `return f()` -- and every
    // one of those used to leave for callDispatch, which re-recognises the
    // callee and crosses callJit and jitRunCode to reach one indirect jump.
    // Measured on `f(i)` in a hot loop: 168 instructions a call against 48 for
    // the loop body that has no call in it.
    //
    // `want` goes through unchanged, which is the whole trick and the reason
    // this is not the small path: the pool buffer is REGS-sized, so asking a
    // compiled callee for however many results it has is as safe here as it has
    // always been for the interpreter path below.  The small path cannot do
    // that -- its buffer holds four -- and clamping its request to maxout
    // measured 1.8% slower on `methods`, because a positive want makes the
    // callee pad the result slots with nils.
    int got;
    if (isKind(fn, O_CLO)) {
        Value jv = ((Closure *)asObj(fn))->proto->jit;
        if (isKind(jv, O_CD)) {
            Jit *jit = (Jit *)((CData *)asObj(jv))->data;
            if (jitEnabled && jit->bails <= JIT_MAX_BAILS) {
                jit->calls++;
                got = ((JitFn)jit->code)(args, nargs, out, jit->consts, asObj(fn), want);
                if (got >= 0) {
                    if (profEnabled) profJitCall();
                    int n = want >= 0 ? want : got;
                    if (n > maxout) fail("too many results");
                    for (int j = 0; j < n; j++) slotA[-j] = j < got ? out[j] : NIL;
                    scratchLeave(sc);
                    return n;
                }
                jit->bails++;
            }
        }
    }
    got = callDispatch(fn, args, nargs, out, want);
    int n = want >= 0 ? want : got;
    if (n > maxout) fail("too many results");
    for (int j = 0; j < n; j++) slotA[-j] = j < got ? out[j] : NIL;
    scratchLeave(sc);
    return n;
}

int jitRtCall(Value fn, const Value *argA, int nargs, Value *slotA, int want, int maxout) {
    PROF_RT(RT_CALL);
    if (nargs < 0) nargs = 0;
    if (nargs > REGS) fail("too many arguments");
    // A call with a handful of arguments and a fixed small result count —
    // every recursive numeric function — marshals in this frame.  These are
    // local arrays, so the compiler addresses them directly and keeps the
    // working set in registers; routing them through the pool instead costs
    // ~20 instructions per call, which a call-heavy benchmark notices.  The
    // arrays are deliberately small: a REGS-sized pair here would be 4 KB of C
    // stack per compiled call, and that is what made deep recursion die with
    // SIGSEGV instead of raising "stack overflow".
    // want < 0 means "keep every result", which is what a call written as an
    // operand (`f():g()`, `acc + f()`) compiles to — so it is the common case,
    // not the exception.  The result buffer only has to hold as many results as
    // the generated frame has slots, which is what maxout is, so that case fits
    // the small buffers too; requiring want >= 0 pushed it through the pool's
    // slower path for nothing.
    if (nargs <= SMALL_ARGS && want > 0 && want <= SMALL_OUT) {
        Value args[SMALL_ARGS];
        for (int j = 0; j < nargs; j++) args[j] = argA[-j];
        if (want > maxout) fail("too many results");
        // A callee writes result j to out[j], *ascending*.  The generated
        // frame stores register r at a lower address the higher r is, so the
        // caller's own slots run backwards: slotA[-j] is register a+j, and no
        // ascending pointer walks that.  Handing the callee the caller's slot
        // range therefore reverses the results -- `local a, b = f()` gave
        // b, a, and a three-result call was a rotation that left the first
        // result in the last slot.  With one result there is nothing to
        // reverse, so that case still avoids the copy; anything more lands in
        // a small local buffer and is copied into place below.
        Value results[SMALL_OUT];
        Value *out = want == 1 ? slotA : results;
        int got;
        // A call to compiled code is the common case by a very wide margin,
        // and it used to cross three C frames to reach one indirect jump:
        // callDispatch to recognise the callee, callJit to wrap jitRunCode,
        // and jitRunCode to load `code` and `consts`.  Recognising and
        // entering here keeps one frame, and this is the only caller that can
        // afford to: callDispatch is the generic path's front door and cannot
        // be moved.  Measured on `fib(30)`: 52% of cycles were in those three
        // functions, against 10% in the generated code they exist to reach.
        if (isKind(fn, O_CLO)) {
            Value jv = ((Closure *)asObj(fn))->proto->jit;
            if (isKind(jv, O_CD)) {
                Jit *jit = (Jit *)((CData *)asObj(jv))->data;
                if (jitEnabled && jit->bails <= JIT_MAX_BAILS) {
                    jit->calls++;
                    got = ((JitFn)jit->code)(args, nargs, out, jit->consts, asObj(fn), want);
                    if (got >= 0) {
                        if (got > want) got = want;
                        if (profEnabled) profJitCall();
                    } else {
                        jit->bails++;
                        got = run(asObj(fn), args, nargs, out, want);
                    }
                    // want == 1 needs no copy -- out *is* slotA -- but a callee
                    // returning no values must still be padded with nil.  That
                    // padding is what the old unconditional loop did; dropping
                    // it left the previous value in the slot, so a generic-for
                    // iterator that returned nothing appeared to return its own
                    // function (`#w` then read a closure) and the loop never
                    // terminated.
                    if (want == 1) {
                        if (got < 1) slotA[0] = NIL;
                        return want;
                    }
                    for (int j = 0; j < want; j++) slotA[-j] = j < got ? results[j] : NIL;
                    return want;
                }
            }
        }
        got = callDispatch(fn, args, nargs, out, want);
        if (want == 1) {
            if (got < 1) slotA[0] = NIL;
            return want;
        }
        for (int j = 0; j < want; j++) slotA[-j] = j < got ? results[j] : NIL;
        return want;
    }
    return jitRtCallBig(fn, argA, nargs, slotA, want, maxout);
}

// VARARG with a dynamic count: copies the nva varargs into the descending
// slots at slotA and returns the count (the generated code turns it into
// its frame top).
int jitRtVararg(Value *slotA, const Value *va, int nva) {
    PROF_RT(RT_VARARG);
    if (nva < 0) nva = 0;
    for (int j = 0; j < nva; j++) slotA[-j] = va[j];
    return nva;
}

// VARARG packing (`function f(...xs)`): the varargs as a table with an `n`
// field, like the interpreter's VARARG case.
Value jitRtVarargPack(const Value *va, int nva) {
    PROF_RT(RT_VPACK);
    if (nva < 0) nva = 0;
    Table *t = newTable();
    for (int j = 0; j < nva; j++) tabSet(t, num(j + 1), va[j]);
    tabSet(t, newStr("n", 1), num(nva));
    return obj(t);
}

// SETLIST: t[idx + j] = slotB[-j] for j in 0..count-1, like the
// interpreter's case but reading the generated code's descending slots.
// R[a][1..c] = R[b..b+c-1] for generated code: the same write the SETLISTK
// handler makes, on the generated code's descending slots.
// NEWREC for compiled code.  The field values sit above the record slot and
// descend, so the helper walks them with stride -1 (see newRecord).
Value jitRtNewrec(Value fn, const Value *vals, int n, const Value *names) {
    PROF_RT(RT_NEWREC);
    return newRecord(fn, vals, -1, n, names);
}

Value jitRtSetlistK(Value t, const Value *src, int count) {
    PROF_RT(RT_SETLIST);
    tabSetListPrefix(asObj(t), src, count, -1);
    return NIL;
}

void jitRtSetlist(Value t, Value idx, const Value *slotB, int count) {
    PROF_RT(RT_SETLIST);
    if (!isKind(t, O_TAB)) fail("attempt to index a non-table value");
    Table *tt = asObj(t);
    double base = asNum(idx);
    for (int j = 0; j < count; j++) tabSet(tt, num(base + j), slotB[-j]);
}

// CLOSURE: creates a closure over the generated code's frame. slot0 is the
// address of register 0's slot, so register d lives at slot0[-d]; upvalue
// descriptors < 0 refer to the parent closure's upvalues. Open upvalues are
// tracked in a list whose head lives in a frame slot (*open), and are
// closed by jitRtClose before the frame goes away.
Closure *newClosure(Proto *proto) {
    // A closure and its fixed-size upvalue pointer array always have the
    // same lifetime. Keeping them contiguous removes an allocator call from
    // every CLOSURE and improves locality for GETUPV/SETUPV.
    size_t bytes = sizeof(Closure) + (size_t)proto->numUpvals * sizeof(Upval *);
    Closure *cl = gcAllocZeroed(bytes, O_CLO);
    // The proto goes in first, and it must: gcAllocZeroed is an allocation, so
    // it can collect, and a collection that runs between the allocation and
    // this store marks a closure whose proto field is still nil.  `proto` is
    // then reachable only through the caller's local, which the conservative
    // scan is not obliged to find — and the proto that gets collected is the
    // one whose bytecode the closure is about to run.  Every other field here
    // is a plain scalar the collector does not follow, so only the proto has
    // to precede the rest.
    cl->proto = proto;
    cl->upvals = (Upval **)(cl + 1);
    cl->jit = NIL;
    cl->calls = 0;
    cl->region = NIL;
    cl->regionPc = -1;
    return cl;
}

Value jitRtClosure(Value proto, Closure *parent, Value *slot0, Upval **open) {
    Proto *sub = asObj(proto);
    // Rooted across the allocation, for the same reason as the interpreter's
    // CLOSURE case: generated code passes the proto in a register, which the
    // collector is not obliged to find.
    gcPushRoot(sub);
    Closure *n = newClosure(sub);
    gcPopRoot();
    for (int j = 0; j < sub->numUpvals; j++) {
        int16_t d = sub->upvals[j];
        if (d < 0) { n->upvals[j] = parent->upvals[-d - 1]; continue; }
        // Reuse the open upvalue for this slot if there is one, so two
        // closures over the same local share it.
        Value *slot = &slot0[-d];
        Upval *u = *open;
        while (u && u->slot != slot) u = u->next;
        if (!u) {
            u = gcAllocZeroed(sizeof(Upval), O_UPV);
            u->slot = slot;
            u->closed = NIL;
            u->next = *open;
            *open = u;
        }
        n->upvals[j] = u;
    }
    return obj(n);
}

// Closes every open upvalue pointing at slotA or above (slotA == NULL:
// all of them, at frame exit), like the interpreter's CLOSE case and its
// frame teardown.
void jitRtClose(Upval **open, Value *slotA) {
    PROF_RT(RT_CLOSE);
    Upval **link = open;
    while (*link) {
        Upval *u = *link;
        if (slotA && u->slot < slotA) { link = &u->next; continue; }
        u->closed = *u->slot;
        u->slot = &u->closed;
        *link = u->next;
    }
}

// Boxing helpers for inlined foreign calls with pointer or string results,
// exactly callForeign's F_PTR and F_STR cases.
Value jitRtPtrbox(void *p) { PROF_RT(RT_PTRBOX); return p ? newPtrCdata(p) : NIL; }
Value jitRtStrbox(const char *p) {
    PROF_RT(RT_STRBOX);
    return p ? newStr(p, (uint32_t)strlen(p)) : NIL;
}

// Inline Lua-to-Lua calls: L_CALL to a plain Lua closure pushes a frame on
// the VM stack and continues this loop instead of recursing through
// call()/run(), so Lua calling Lua never pays a C call per call (the same
// design LuaJIT's interpreter uses).  The caller's interpreter state is
// saved into st[depth] and restored by L_RET.  st[] lives on run()'s C
// stack; the VM stack bounds the total frame count, so a full-depth
// recursion no longer grows the C stack one run() frame per Lua call.
// The ErrFrame of each inline frame also lives in st[], so error
// tracebacks and pcall unwinding see the same chain as before.
typedef struct {
    Closure *cl;               // the caller's closure (GETUPV/CLOSURE read it)
    Value *R;                  // the caller's register base
    Proto *p;
    const uint8_t *code, *ip;  // resume right after the CALL
    Upval *open;               // the caller's open upvalue list
    Value *va;                 // the caller's varargs (past the declared params)
    size_t frame;              // the caller's stack offset
    int top, nout;             // the caller's frame top and result count
    int nva;                   // the caller's vararg count
    int retOff, want;          // results land at R[retOff..], padded to want
    ErrFrame ef;               // this frame's traceback record (see errTop)
    int efDepth;               // the st[] slot holding this frame's record
} CallState;

// Lua's `%` for the constant-operand form, without libm.
//
int run(Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    // Inline call frames; the VM stack bounds the total Lua frame count.
    CallState st[STACK / REGS];
    int depth = 0;
    Proto *p = cl->proto;
    if (stackTop + REGS > STACK) fail("stack overflow");

    Value *R = &stack[stackTop];
    size_t frame = stackTop;
    stackTop += REGS;

    // Only the registers the compiler says the chunk can touch need clearing;
    // the rest are unreachable.  numRegs == 0 means an image without the
    // field, so fall back to clearing the whole frame.
    int nregs = p->numRegs ? p->numRegs : REGS;
    for (int i = 0; i < nregs; i++) R[i] = NIL;
    R[0] = globals;
    int np = p->numParams;
    for (int i = 0; i < np && i < nargs; i++) R[i + 1] = args[i];

    // Extra arguments stay in the caller's frame, which outlives this one.
    Value *va = args + np;
    int nva = nargs > np ? nargs - np : 0;

    // Unordered list of open upvalues into this frame.  An Upval on it is
    // reachable from nothing else while it is open, so it must be a GC root —
    // but the head lives in a local, and the collector cannot reliably find a
    // local.  Its failure mode is silent: the Upval is freed, the arena
    // recycles the memory, and the frame later follows a null slot pointer.
    //
    // So the head is kept in this frame's slice of the global openLists array,
    // which the collector marks as a whole.  `open` below is only an alias for
    // that slice, kept so the handlers read like the linked list they walk.
    Upval **openCell = &openLists[frame / REGS];
    *openCell = NULL;
    Upval *open = NULL;
    if (!openListsHooked) { openListsHooked = 1; gcAtMark(markOpenLists); }
    const uint8_t *code = p->code;
    // ip points at the next instruction; jumps advance it by offset*4.  Jump
    // targets are validated when the bytecode is read, so the hot handlers
    // need no per-jump bounds check.
    const uint8_t *ip = code;
    int top = 0, nout = 0;

    // The traceback frame: an uncaught error reports this pc's position.
    //
    // This frame's record is a local, and only this frame's: an inline call
    // (see the CALL case) keeps its record in the CallState slot it pushes,
    // and `curEf` is the one that is running.  A single local reused by every
    // nested frame would make each one's `prev` point at itself — the frame
    // it just left is the same object — and an uncaught error then walks that
    // cycle instead of the traceback.
    ErrFrame ef = { errTop, cl, NULL };
    ErrFrame *curEf = &ef;   // the running frame's record
    errTop = &ef;

    // The index of the instruction i is currently executing.
#define CURPC ((int)((i - code) / 4))

    // Threaded dispatch: each op ends with NEXT(), which fetches the next
    // instruction and jumps straight to its handler.  Computed goto is a
    // gcc/clang extension; the switch it replaced had one entry per op.  The
    // table covers all 256 opcode bytes: the GNU range designator fills the
    // no-handler bytes with the fail label (later entries override it), so
    // the hot dispatch needs no range check and no runtime initialization.
    // -Woverride-init is scoped off: the range-then-explicit pattern is the
    // point, and the designator ordering makes the intent unambiguous.
#if defined(__GNUC__)
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Woverride-init"
#endif
    static const void *dispatch[256] = {
        [0 ... 255] = &&L_BADOP,
        [MOVE] = &&L_MOVE, [LOADK] = &&L_LOADK,
        [GETTAB] = &&L_GETTAB, [SETTAB] = &&L_SETTAB,
        [GETFIELD] = &&L_GETFIELD, [SETFIELD] = &&L_SETFIELD,
        [SELF] = &&L_SELF, [SETLISTK] = &&L_SETLISTK, [NEWREC] = &&L_NEWREC,
        [NEWTAB] = &&L_NEWTAB, [LEN] = &&L_LEN,
        [NOT] = &&L_NOT, [UNM] = &&L_UNM, [BNOT] = &&L_BNOT,
        [ADD] = &&L_ADD, [SUB] = &&L_SUB, [MUL] = &&L_MUL,
        [DIV] = &&L_DIV, [IDIV] = &&L_IDIV, [MOD] = &&L_MOD,
        [POW] = &&L_POW,
        [ADDK] = &&L_ADDK, [SUBK] = &&L_SUBK, [MULK] = &&L_MULK, [MODK] = &&L_MODK,
        [BAND] = &&L_BAND, [BOR] = &&L_BOR, [BXOR] = &&L_BXOR,
        [SHL] = &&L_SHL, [SHR] = &&L_SHR, [SAR] = &&L_SAR,
        [CONCAT] = &&L_CONCAT, [EQ] = &&L_EQ, [LT] = &&L_LT,
        [LE] = &&L_LE,
        [JMP] = &&L_JMP, [JF] = &&L_JF, [CALL] = &&L_CALL,
        [RET] = &&L_RET,
        [CLOSURE] = &&L_CLOSURE, [GETUPV] = &&L_GETUPV,
        [SETUPV] = &&L_SETUPV,
        [CLOSE] = &&L_CLOSE, [VARARG] = &&L_VARARG,
        [SETLIST] = &&L_SETLIST, [FPREP] = &&L_FPREP,
        [FLOOP] = &&L_FLOOP, [FFLOOP] = &&L_FFLOOP,
    };
#if defined(__GNUC__)
#pragma GCC diagnostic pop
#endif
    const uint8_t *i;
    uint8_t a, b, c;
    // Fetches the next instruction and jumps to its handler.  fail never
    // returns, so a bad opcode cannot get past the check below.
#define NEXT()                                                  \
    do {                                                        \
        i = ip; ip += 4;                                        \
        a = i[1]; b = i[2]; c = i[3];                           \
        profExec(p, i[0], (uint32_t)CURPC);                     \
        goto *dispatch[i[0]];                                   \
    } while (0)

    NEXT();
L_MOVE: R[a] = R[b]; NEXT();
L_LOADK: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            R[a] = p->consts[bc];   // index validated at load (readProto)
            NEXT();
        }
L_GETTAB: {
            curEf->ip = i;
            Value t = R[b], k = R[c];
            if (!gettabFast(t, k, &R[a]) && !getByteCdata(t, k, &R[a])) R[a] = index(t, k);
            NEXT();
        }
L_GETFIELD: {
            curEf->ip = i;
            Value t = R[b], k = constKey(p, c);
            if (!gettabFast(t, k, &R[a])) R[a] = index(t, k);
            NEXT();
        }
L_SELF: {
            curEf->ip = i;
            // The receiver is the table itself, not the result of the lookup:
            // a method reached through __index still gets the original object
            // as self.  It is stored before the lookup, because that can run a
            // metamethod that allocates, and R[b] may be the slot being
            // overwritten when the table already sits in the call's base.
            Value t = R[b];
            R[a + 1] = t;
            Value k = constKey(p, c);
            if (!gettabFast(t, k, &R[a])) R[a] = index(t, k);
            NEXT();
        }
L_SETTAB: {
            curEf->ip = i;
            Value t = R[a], k = R[b], v = R[c];
            if (!settabFast(t, k, v)) newindex(t, k, v);
            NEXT();
        }
L_SETFIELD: {
            curEf->ip = i;
            Value t = R[a], v = R[b], k = constKey(p, c);
            if (!settabFast(t, k, v)) newindex(t, k, v);
            NEXT();
        }
L_NEWTAB: {
            curEf->ip = i;
            // b/c are the compiler's size hints; both zero is the plain form
            // and newTableSized reduces to it.
            R[a] = obj(newTableSized(b, c));
            NEXT();
        }
L_LEN: curEf->ip = i; R[a] = isKind(R[b], O_STR) ? num(((Str *)asObj(R[b]))->len) : jitRtLen(R[b]); NEXT();
L_NOT: R[a] = boo(isFalsy(R[b])); NEXT();
L_UNM: {
    	        double x;
    	        if (isNum(R[b])) R[a] = num(-asNum(R[b]));
    	        else {
    	            curEf->ip = i;
    	            if (coerce(R[b], &x)) R[a] = arithResult(R[b], R[b], ARITH_UNM, -x);
    	            else R[a] = metaBin(MM_UNM, R[b], R[b], "attempt to negate a non-number");
    	        }
    	        NEXT();
    	    }
L_BNOT:
            curEf->ip = i;
            R[a] = bitResult(R[b], R[b], ~toInt(R[b], "attempt to complement a non-number"));
            NEXT();

// Fast path: both operands are plain numbers, so the result is a plain
// number and no metamethod can apply.  Only the slow path needs the
// out-of-line coerce/arithResult helpers (strings, cdata, metamethods)
// and the traceback pc.
#define ARITH(expr) { double x, y; \
    	                  if (isNum(R[b]) && isNum(R[c])) { \
    	                      x = asNum(R[b]); y = asNum(R[c]); R[a] = num((expr)); \
    	                  } \
    	                  else { \
    	                      curEf->ip = i; \
    	                      if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = arithResult(R[b], R[c], (int)(i[0] - ADD), (expr)); \
    	                      else R[a] = metaBin(MM_ADD + (i[0] - ADD), R[b], R[c], \
    	                                          "attempt to perform arithmetic on a non-number"); \
    	                  } \
    	                  NEXT(); }
#define BITOP(expr) { curEf->ip = i; \
                      int64_t x = toInt(R[b], "attempt to perform bitwise op on a non-number"), \
                              y = toInt(R[c], "attempt to perform bitwise op on a non-number"); \
                      R[a] = bitResult(R[b], R[c], (expr)); NEXT(); }
// Constant-operand arithmetic (ADDK/SUBK/MULK): R[a] = R[b] <op> K[c], where
// the constant follows the LOADK convention (index 0 reads as nil).  The
// fast path checks only the register operand — the constant is a compiled
// number — and the slow path shares the coerce/arithResult/metamethod
// machinery with ARITH, with the constant as the second operand.
#define ARITHK(mm, arith, expr) { Value kv = p->consts[c]; \
    double x, y; \
    if (isNum(R[b]) && isNum(kv)) { \
        x = asNum(R[b]); y = asNum(kv); R[a] = num((expr)); \
    } else { \
        curEf->ip = i; \
        if (coerce(R[b], &x) && coerce(kv, &y)) R[a] = arithResult(R[b], kv, arith, (expr)); \
        else R[a] = metaBin(mm, R[b], kv, \
                            "attempt to perform arithmetic on a non-number"); \
    } \
    NEXT(); }

L_ADD: ARITH(x + y)
L_SUB: ARITH(x - y)
L_MUL: ARITH(x * y)
L_DIV: ARITH(x / y)
L_IDIV: ARITH(floor(x / y))
L_MOD: ARITH(x - floor(x / y) * y)
L_POW: ARITH(pow(x, y))
L_ADDK: ARITHK(MM_ADD, ARITH_ADD, x + y)
L_SUBK: ARITHK(MM_ADD + 1, ARITH_SUB, x - y)
L_MULK: ARITHK(MM_ADD + 2, ARITH_SUB + 1, x * y)
L_MODK: ARITHK(MM_ADD + 5, ARITH_ADD + 5, x - floor(x / y) * y)
L_BAND: BITOP(x & y)
L_BOR: BITOP(x | y)
L_BXOR: BITOP(x ^ y)
L_SHL: BITOP((int64_t)((uint64_t)x << (y & 63)))
L_SHR: BITOP((int64_t)((uint64_t)x >> (y & 63)))
L_SAR: BITOP(x >> (y & 63))
L_CONCAT: curEf->ip = i; R[a] = jitRtConcat(R[b], R[c]); NEXT();
L_EQ:
            if (R[b] == R[c]) R[a] = TRUE;
            else if ((isKind(R[b], O_CD) || isKind(R[c], O_CD))) {
                // Numeric cdata compares with numbers by value.
                double x, y;
                R[a] = boo(coerce(R[b], &x) && coerce(R[c], &y) && x == y);
            }
            else if (isKind(R[b], O_TAB) && isKind(R[c], O_TAB) && !isNil(getmeta(R[b], MM_EQ))) {
                curEf->ip = i;
                R[a] = boo(!isFalsy(call1(getmeta(R[b], MM_EQ), R[b], R[c])));
            }
            else R[a] = FALSE;
            NEXT();
L_LT:
            // Numbers first: hot numeric loops (comparisons in fib, for-loop
            // tests) skip the string kind checks; mixed types fall through to
            // the same coerce/metamethod path either way.
            if (isNum(R[b]) && isNum(R[c])) {
                R[a] = boo(asNum(R[b]) < asNum(R[c]));
            } else if (isKind(R[b], O_STR) && isKind(R[c], O_STR)) {
                // Strings may contain NUL bytes, so compare by length, not strcmp.
                Str *x = asObj(R[b]), *y = asObj(R[c]);
                int d = memcmp(x->data, y->data, x->len < y->len ? x->len : y->len);
                R[a] = boo(d ? d < 0 : x->len < y->len);
            } else {
                curEf->ip = i;
                double x, y;
                if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = boo(x < y);
                else R[a] = boo(!isFalsy(metaBin(MM_LT, R[b], R[c],
                                                 "attempt to compare incompatible values")));
            }
            NEXT();
L_LE:
            // A native <=, not !(b < a): the latter would report NaN <= x as
            // true.  Lua's metamethod fallback: __le, or `not (b < a)`.
            if (isNum(R[b]) && isNum(R[c])) {
                R[a] = boo(asNum(R[b]) <= asNum(R[c]));
            } else if (isKind(R[b], O_STR) && isKind(R[c], O_STR)) {
                Str *x = asObj(R[b]), *y = asObj(R[c]);
                int d = memcmp(x->data, y->data, x->len < y->len ? x->len : y->len);
                R[a] = boo(d ? d < 0 : x->len <= y->len);
            } else {
                curEf->ip = i;
                double x, y;
                if (coerce(R[b], &x) && coerce(R[c], &y)) R[a] = boo(x <= y);
                else {
                    Value h = getmeta(R[b], MM_LE);
                    if (isNil(h)) h = getmeta(R[c], MM_LE);
                    if (isNil(h)) {
                        // Lua's fallback: a <= b is `not (b < a)`.
                        R[a] = boo(!isFalsy(metaBin(MM_LT, R[c], R[b],
                                                     "attempt to compare incompatible values")));
                    } else {
                        R[a] = boo(!isFalsy(call1(h, R[b], R[c])));
                    }
                }
            }
            NEXT();
L_JMP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            int16_t off = (int16_t)bc;
            // A backwards jump is a while/repeat back edge: the same hot-loop
            // trigger the numeric-for ops use, so those loops get a compiled
            // region too instead of waiting for a whole-function compile (which
            // is slower than the interpreter for a loop-heavy function — see
            // docs/jit.md).
            if (jitEnabled && off < 0) {
                Proto *pp = cl->proto;
                int thisPc = CURPC;
                int which = -1;
                if (isKind(pp->region, O_CD) && pp->regionPc == thisPc) which = 0;
                else if (isKind(pp->region2, O_CD) && pp->regionPc2 == thisPc) which = 1;
                if (which >= 0) {
                    Value reg = which ? pp->region2 : pp->region;
                    Jit *j = (Jit *)((CData *)asObj(reg))->data;
                    if (j->bails > JIT_MAX_BAILS) {
                        if (which) pp->region2 = FALSE; else pp->region = FALSE;
                    } else {
                        ef.ip = i;
                        int cont = jitRunCode(j, cl, R, 0, R, 0);
                        // The region runs the loop to completion and returns
                        // the pc after the loop, or <= 0 after a guard failure
                        // (which resumed at the failing op).
                        ip = code + (size_t)(cont > 0 ? cont - 1 : thisPc) * 4;
                        if (cont <= 0) { if (profEnabled) profBail(); j->bails++; }
                        NEXT();
                    }
                } else if ((isNil(pp->region) || isNil(pp->region2)) && ++pp->calls >= jitThresholdGet()) {
                    jitHotLoop(cl, thisPc);
                }
            }
            ip += off * 4;   // target validated at load (readProto)
            NEXT();
        }
L_JF: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            if (isFalsy(R[a])) {
                ip += (int16_t)bc * 4;
            }
            NEXT();
        }
L_CALL: {
            curEf->ip = i;
            int nargs2 = b ? b - 1 : top - a - 1;
            int want = c ? c - 1 : -1;
            if (a + 1 + nargs2 > REGS) fail("too many arguments");
            int got;
            Value fn = R[a];
            if (isKind(fn, O_CLO)) {
                Closure *cal = asObj(fn);
                Proto *pp = cal->proto;
                Value j = pp->jit;
                if (isKind(j, O_CD)) {
                    got = callJit(asObj(j), cal, &R[a + 1], nargs2, &R[a], want);
                } else {
                    // Inline: no C call and no run() re-entry — save the
                    // caller's state, push a frame and continue the loop.
                    // The hot counter still runs, so a closure that becomes
                    // hot compiles and is dispatched through machine code
                    // from its next call on.
                    if (jitEnabled && isNil(j) && ++pp->calls >= jitThresholdGet()) jitHot(cal, 0);
                    if (stackTop + REGS > STACK) fail("stack overflow");
                    CallState *s = &st[depth++];
                    s->cl = cl; s->R = R; s->p = p; s->code = code; s->ip = ip;
                    s->open = open; s->frame = frame;
                    s->va = va; s->nva = nva;
                    s->top = top; s->nout = nout;
                    s->retOff = a; s->want = want;
                    // A frame's traceback record lives in its own CallState
                    // slot: it must outlive the frame, because the frames
                    // below it link to it.  `efDepth` names the slot the
                    // running record is in, so resuming a caller can point
                    // the chain back at the caller's record again.
                    s->efDepth = depth - 1;
                    // The arguments live in the caller's frame, which
                    // outlives the callee (see the vararg note below).
                    Value *argp = &R[a + 1];
                    R = &stack[stackTop];
                    frame = stackTop;
                    stackTop += REGS;
                    p = pp;
                    cl = cal;
                    int nregs2 = p->numRegs ? p->numRegs : REGS;
                    for (int i = 0; i < nregs2; i++) R[i] = NIL;
                    R[0] = globals;
                    int np2 = p->numParams;
                    for (int i = 0; i < np2 && i < nargs2; i++) R[i + 1] = argp[i];
                    // Extra arguments stay in the caller's frame; they are
                    // this frame's varargs.
                    va = argp + np2;
                    nva = nargs2 > np2 ? nargs2 - np2 : 0;
                    open = NULL;
                    *openCell = NULL;   // the callee frame takes its own slot
                    code = p->code;
                    ip = code;
                    top = 0; nout = 0;
                    curEf = &s->ef;
                    *curEf = (ErrFrame){ errTop, cal, NULL };
                    errTop = curEf;
                    NEXT();
                }
            } else {
                got = call(fn, &R[a + 1], nargs2, &R[a], want);
            }
            if (a + got > REGS) fail("too many results");
            if (want < 0) top = a + got;
            else for (int j = got; j < want; j++) R[a + j] = NIL;
            NEXT();
        }
L_RET: {
            nout = b ? b - 1 : top - a;
            if (depth > 0) {
                // Inline return: write the results into the caller's frame
                // and resume it, with no C call.
                CallState *s = &st[depth - 1];
                if (s->want >= 0 && nout > s->want) nout = s->want;
                if (s->retOff + nout > REGS) fail("too many results");
                Value *dst = &s->R[s->retOff];
                for (int j = 0; j < nout; j++) dst[j] = R[a + j];
                if (s->want < 0) s->top = s->retOff + nout;
                else for (int j = nout; j < s->want; j++) dst[j] = NIL;
                // The frame is going away: close its open upvalues.
                while (open) {
                    open->closed = *open->slot;
                    open->slot = &open->closed;
                    open = open->next;
                }
                stackTop = frame;
                depth--;
                cl = s->cl; R = s->R; p = s->p; code = s->code; ip = s->ip;
                open = s->open; frame = s->frame;
                openCell = &openLists[frame / REGS];
                *openCell = open;
                va = s->va; nva = s->nva;
                top = s->top; nout = s->nout;
                // Back in the caller: the record at the head of the chain is
                // the caller's — a CallState slot, or this run()'s local when
                // the caller is the frame run() pushed itself.  The head must
                // say so, or the next call in the caller would link its own
                // record to the callee's, which has already returned.
                curEf = s->efDepth <= 0 ? &ef : &st[s->efDepth - 1].ef;
                errTop = curEf;
                NEXT();
            }
            if (nres >= 0 && nout > nres) nout = nres;
            for (int j = 0; j < nout; j++) ret[j] = R[a + j];
            goto done;
        }
L_CLOSURE: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            curEf->ip = i;
            Proto *sub = asObj(p->consts[bc]);
            // Rooted across the allocation: newClosure may collect, and until it
            // returns the only reference to `sub` is this local (the constants
            // array belongs to `p`, which the collector reaches through the
            // running closure — not through this instruction).  A collection
            // that misses it frees the proto whose code is about to run.
            gcPushRoot(sub);
            Closure *n = newClosure(sub);
            gcPopRoot();
            for (int j = 0; j < sub->numUpvals; j++) {
                int16_t d = sub->upvals[j];
                if (d < 0) { n->upvals[j] = cl->upvals[-d - 1]; continue; }
                // Reuse the open upvalue for this slot if there is one, so two
                // closures over the same local share it.
                Upval *u = open;
                while (u && u->slot != &R[d]) u = u->next;
                if (!u) {
                    u = gcAllocZeroed(sizeof(Upval), O_UPV);
                    u->slot = &R[d];
                    u->closed = NIL;
                    u->next = open;
                    open = u;
                }
                n->upvals[j] = u;
            }
            R[a] = obj(n);
            NEXT();
        }
L_GETUPV: R[a] = *cl->upvals[b - 1]->slot; NEXT();
L_SETUPV: *cl->upvals[a - 1]->slot = R[b]; NEXT();
L_CLOSE: {
            Upval **link = &open;
            while (*link) {
                Upval *u = *link;
                if (u->slot < &R[a]) { link = &u->next; continue; }
                u->closed = *u->slot;
                u->slot = &u->closed;
                *link = u->next;
            }
            NEXT();
        }
L_VARARG: {
            curEf->ip = i;
            if (b == 1) {   // pack into a table: `function f(...xs)`
                Table *t = newTable();
                for (int j = 0; j < nva; j++) tabSet(t, num(j + 1), va[j]);
                tabSet(t, newStr("n", 1), num(nva));
                R[a] = obj(t);
                NEXT();
            }
            int want = b ? b - 1 : nva;
            if (a + want > REGS) fail("too many varargs");
            for (int j = 0; j < want; j++) R[a + j] = j < nva ? va[j] : NIL;
            if (!b) top = a + nva;
            NEXT();
        }
L_FPREP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            // Coerce once and write back, so FLOOP stays on the number path.
            curEf->ip = i;
            double it = toNum(R[a], "'for' initial value must be a number");
            double fin = toNum(R[a + 1], "'for' limit must be a number");
            double step = toNum(R[a + 2], "'for' step must be a number");
            R[a] = num(it); R[a + 1] = num(fin); R[a + 2] = num(step);
            if (step < 0 ? it < fin : it > fin) {
                ip += (int16_t)bc * 4;
                NEXT();
            }
            NEXT();
        }
// The shared back-edge of the numeric-for ops (FLOOP and FFLOOP): run a
// compiled region when one owns this loop, count towards compilation
// otherwise, then jump.  The jump target was validated when the bytecode
// was read (see readProto), so no per-iteration bounds check.
#define LOOP_BACKEDGE(bc) do {                                         \
            if (jitEnabled) {                                           \
                curEf->ip = i;                                          \
                int thisPc = CURPC;                                     \
                Proto *pp = cl->proto;                                  \
                /* Which slot owns this loop's region: 0, 1, or -1 (none). */ \
                int which = -1;                                         \
                if (isKind(pp->region, O_CD) && pp->regionPc == thisPc) which = 0; \
                else if (isKind(pp->region2, O_CD) && pp->regionPc2 == thisPc) which = 1; \
                if (which >= 0) {                                       \
                    Value reg = which ? pp->region2 : pp->region;      \
                    Jit *j = (Jit *)((CData *)asObj(reg))->data;       \
                    if (j->bails > JIT_MAX_BAILS) {                    \
                        if (which) pp->region2 = FALSE; else pp->region = FALSE;   /* bails out too often: blacklist */ \
                        /* fall through to the ordinary back-edge below */ \
                    } else {                                            \
                        /* The region reads and writes the registers in  */ \
                        /* place; it returns the continuation pc (1-based) */ \
                        /* after the loop, or <= 0 after a guard failure. */ \
                        if (profEnabled && isNum(R[a]) && isNum(R[a + 1]) && isNum(R[a + 2])) { \
                            /* The remaining iterations, from the loop state */ \
                            /* at the back-edge: attribute the region's body */ \
                            /* ops back to the proto's pcs.  The region runs */ \
                            /* the loop to completion, so this is the exact */ \
                            /* body count unless it bails (the rerun then   */ \
                            /* double-counts; profiling is approximate).    */ \
                            double fin = asNum(R[a + 1]), step = asNum(R[a + 2]), it = asNum(R[a]); \
                            uint64_t iters = 1;                         \
                            if (step > 0 && it <= fin) iters = (uint64_t)((fin - it) / step) + 1; \
                            else if (step < 0 && it >= fin) iters = (uint64_t)((it - fin) / (-step)) + 1; \
                            profRegion(pp, thisPc, iters);              \
                        }                                               \
                        int cont = jitRunCode(j, cl, R, 0, R, 0);      \
                        if (cont > 0) {                                 \
                            /* Completing the loop and bailing both return a */ \
                            /* positive pc: completion is the one after the  */ \
                            /* FLOOP, which is thisPc + 2.  A bail has to be */ \
                            /* counted here or a region that fails every     */ \
                            /* iteration is never blacklisted and silently   */ \
                            /* runs one iteration per entry forever -- which */ \
                            /* is exactly how a comparison that bailed on    */ \
                            /* every input stayed invisible.                 */ \
                            if (cont != thisPc + 2) {                   \
                                if (profEnabled) profBail();            \
                                j->bails++;                             \
                            }                                           \
                            ip = code + (size_t)(cont - 1) * 4; NEXT();  \
                        }                                               \
                        if (profEnabled) profBail();                    \
                        j->bails++;                                     \
                        /* Fallback: resume at the FPREP (the back-edge */ \
                        /* targets the body's first op; the FPREP precedes it). */ \
                        ip = i + (int64_t)(int16_t)(bc) * 4;            \
                        NEXT();                                         \
                    }                                                   \
                } else if ((isNil(pp->region) || isNil(pp->region2)) && ++pp->calls >= jitThresholdGet()) { \
                    jitHotLoop(cl, thisPc);                             \
                }                                                       \
            }                                                           \
            ip += (int16_t)(bc) * 4;                                    \
            NEXT();                                                     \
        } while (0)
L_FLOOP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            int looping;
            if (isNum(R[a]) && isNum(R[a + 1]) && isNum(R[a + 2])) {
                double fin = asNum(R[a + 1]), step = asNum(R[a + 2]);
                double it = asNum(R[a]) + step;
                R[a] = num(it);
                looping = step < 0 ? it >= fin : it <= fin;
            } else {
                curEf->ip = i;
                double it = toNum(R[a], "'for' counter must be a number");
                double fin = toNum(R[a + 1], "'for' limit must be a number");
                double step = toNum(R[a + 2], "'for' step must be a number");
                it += step;
                R[a] = num(it);
                looping = step < 0 ? it >= fin : it <= fin;
            }
            if (!looping) NEXT();
            LOOP_BACKEDGE(bc);
        }
L_FFLOOP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            // The compiler proved the body never writes R[a..a+2], so the
            // FPREP's coerced numbers survive: no per-iteration type checks.
            double fin = asNum(R[a + 1]), step = asNum(R[a + 2]);
            double it = asNum(R[a]) + step;
            R[a] = num(it);
            if (!(step < 0 ? it >= fin : it <= fin)) NEXT();
            LOOP_BACKEDGE(bc);
        }
#undef LOOP_BACKEDGE
L_SETLIST: {
            curEf->ip = i;
            if (!isKind(R[a], O_TAB)) fail("attempt to index a non-table value");
            Table *t = asObj(R[a]);
            double idx = asNum(R[c]);
            for (int j = b; j < top; j++) tabSet(t, num(idx + (j - b)), R[j]);
            NEXT();
        }
L_SETLISTK: {
            curEf->ip = i;
            if (!isKind(R[a], O_TAB)) fail("attempt to index a non-table value");
            tabSetListPrefix(asObj(R[a]), &R[b], c, 1);
            NEXT();
        }
L_NEWREC: {
            curEf->ip = i;
            // A struct ctype fills its fields in place, so `X { a = 1 }` never
            // allocates the table the call used to build; anything else gets
            // that table.  The values live in the frame, which is a GC root,
            // so no extra rooting is needed across the allocations inside.
            R[a + 1] = newRecord(R[a], &R[a + 2], 1, b, &p->consts[c]);
            NEXT();
        }
L_BADOP: fail("bad opcode");

#undef NEXT
#undef CURPC
done:
    errTop = curEf->prev;
    // Anything still open points into this frame, which is about to go away.
    while (open) {
        open->closed = *open->slot;
        open->slot = &open->closed;
        open = open->next;
    }
    stackTop = frame;
    openLists[frame / REGS] = NULL;
    // An empty stack is a safe point for queued finalizers: no frame is
    // mid-flight, so the callbacks may run arbitrary Lua.
    if (frame == 0) gcDrainFinalizers();
    return nout;
}

int call(Value fn, Value *args, int nargs, Value *ret, int nres) {
    if (isKind(fn, O_CLO)) {
        Closure *c = asObj(fn);
        Proto *pp = c->proto;
        Value j = pp->jit;
        if (isKind(j, O_CD)) return callJit(asObj(j), c, args, nargs, ret, nres);
        if (jitEnabled && isNil(j) && ++pp->calls >= jitThresholdGet()) jitHot(c, 0);
        return run(c, args, nargs, ret, nres);
    }
    if (isKind(fn, O_FFN)) return callForeign(asObj(fn), args, nargs, ret, nres);
    if (isKind(fn, O_NAT)) {
        Value out[NRET];
        int got = ((Native *)asObj(fn))->fn(args, nargs, out);
        if (nres >= 0 && got > nres) got = nres;
        for (int i = 0; i < got; i++) ret[i] = out[i];
        return got;
    }
    if (isKind(fn, O_CD) && jitType && ((CData *)asObj(fn))->ct == jitType)
        return callJit(asObj(fn), NULL, args, nargs, ret, nres);
    Value h = getmeta(fn, MM_CALL);
    if (!isNil(h)) {
        // A REGS-sized frame local would be 2 KB on every call(), including
        // the native and foreign calls that never reach here; taking it from
        // the shared scratch pool keeps the frame small and stays reentrant
        // (the __call chain can run arbitrary Lua, which calls back in).
        Scratch *sc = scratchEnter();
        Value *buf = sc->args;
        if (nargs > REGS - 1) fail("too many arguments");
        buf[0] = fn;
        for (int i = 0; i < nargs; i++) buf[i + 1] = args[i];
        // The buffer must live for the whole nested call: __call receives it as
        // its argument list, and a vararg callee reads them from it.
        int got = call(h, buf, nargs + 1, ret, nres);
        scratchLeave(sc);
        return got;
    }
    fail("attempt to call a non-function value");
    return 0;
}
