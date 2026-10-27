#include <math.h>
#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "cdata.h"
#include "call.h"
#include "convert.h"
#include "error.h"
#include "gc.h"
#include "interp.h"
#include "jitruntime.h"
#include "meta.h"
#include "natives.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

// 64-byte alignment keeps the register-file base out of the same cache set
// as unrelated BSS and makes lane benchmarks repeatable; the stack is written
// by every frame, and its placement previously moved 2-4% with unrelated
// object files.
#if defined(__GNUC__)
__attribute__((aligned(64)))
#endif
Value stack[STACK];
size_t stackTop;
Value globals = NIL;
// See interp.h: bumped by every write to the globals table and by a metatable
// set on it, so the TYPEEQ cache can be validated with one compare.
uint32_t globalsVersion;
Value compilerFn = NIL;
const CType *jitType;

Upval *openLists[MAXFRAMES];

// Constant-key GETFIELD/SELF cache, one entry per bytecode pc (mod the table
// size) for the whole interpreter; see TabFieldIC in tables.h.  Shared by every
// frame and proto, which is safe because each lookup revalidates the entry
// against the table actually being indexed.  BSS, 8 bytes per entry.
static TabFieldIC fieldIC[TABFIELD_IC_SIZE];
static int fieldICEnabled = -1;   // lazy: LJ_NOIC=1 disables the cache

void gcMarkOpenLists(void) {
    for (size_t i = 0; i < MAXFRAMES; i++)
        for (Upval *upval = openLists[i]; upval; upval = upval->next)
            gcMarkObj(upval);
}

// GETFIELD/SETFIELD key: the constant index in c.
static inline Value constKey(const Proto *proto, uint8_t c) {
    return proto->consts[c];
}

// One inline Lua-to-Lua call frame: L_CALL pushes the caller's interpreter state
// here instead of recursing through call()/run(), and L_RET restores it.  The
// slots live in the array below rather than on run()'s C stack, so a full-depth
// recursion grows neither the C stack (one run() frame per Lua call) nor the
// collector's conservative stack scan.  Each frame's traceback record lives here
// too, so tracebacks and pcall unwinding see the same chain as before.
// The caller's register base, code pointer and traceback slot need no fields:
// the first two follow from the frame offset and the proto (R == &stack[frame],
// code == p->code), and the caller's record is this frame's own record->prev,
// which L_CALL's ErrFrame already links.  Nor is the caller's result count
// saved -- L_RET recomputes nout from b/top before either of its readers sees
// it.  That is four fields fewer than the original slot: four stores less on
// the per-call path and four loads less on the return.
typedef struct {
    Closure *cl;               // the caller's closure
    Proto *p;
    const uint8_t *ip;         // resume right after the CALL
    Upval *open;               // the caller's open upvalue list
    Value *va;                 // the caller's varargs (past the declared params)
    size_t frame;              // the caller's stack offset
    // Adjacent so one store covers all four.
    int top, nva;              // the caller's frame top and vararg count
    int retOff, want;          // results land at R[retOff..], padded to want
    ErrFrame ef;               // this frame's traceback record
} CallState;

// The inline frames' saved caller state, one slot per frame, keyed like
// openLists[] by the frame's offset in stack[]/REGS.  It must not live on run()'s
// C stack: at 4096 slots it is ~400 KB, which the collector's conservative
// C-stack scan would walk in full on every collection (~61k words) no matter how
// few frames are live, and which every nested run() would multiply.  Nested
// run() invocations own disjoint frame slices -- a nested run starts at its own
// stackTop, above every frame of its caller -- so one array serves them all.
// Slots outside the C stack are outside the conservative scan, so whatever a
// live slot references has to be marked explicitly; gcMarkCallStates does that.
static CallState callStates[MAXFRAMES];

static void gcMarkCallStates(void) {
    // Slots are frame-indexed and a push fills in the frame below the one it
    // creates, so everything written is below stackTop/REGS.  Stale slots above
    // that are not marked: gcMarkObj rejects a pointer the sweep already freed,
    // and the rest is at most one dead frame's retention.
    size_t slots = (stackTop + REGS - 1) / REGS;   // round up: never miss a slot
    if (slots > MAXFRAMES) slots = MAXFRAMES;
    for (size_t i = 0; i < slots; i++) {
        CallState *s = &callStates[i];
        // ef.cl is the running frame's closure and differs from s->cl; the
        // caller's closure is reachable from nothing else while it is saved
        // here, and open is the caller's open-upvalue list (its openLists cell
        // is cleared for the duration of the call).
        gcMarkObj(s->cl);
        gcMarkObj(s->ef.cl);
        gcMarkObj(s->open);
    }
}

// See interp.h.  A frame publishes its head in openLists[] while it is the
// running frame, and the head moves into its CallState while it waits for an
// inline callee, so both arrays have to be walked.  Closing moves the value out
// of the stack slot before pcall lowers stackTop over it.
static void closeUpvalList(Upval *upval) {
    while (upval) {
        upval->closed = *upval->slot;
        upval->slot = &upval->closed;
        upval = upval->next;
    }
}

void closeUpvalsFrom(size_t stackOffset) {
    size_t first = stackOffset / REGS;
    if (first >= MAXFRAMES) return;
    for (size_t i = first; i < MAXFRAMES; i++) {
        Upval *upval = openLists[i];
        openLists[i] = NULL;
        closeUpvalList(upval);
        upval = callStates[i].open;
        callStates[i].open = NULL;
        closeUpvalList(upval);
    }
}

// The running closure of every interpreted frame (the run() caller and each
// inline callee) is reachable only from the ErrFrame chain and, at best, from a
// conservative C-stack scan.  Sanitizers move the closure to a register or an
// ASan-poisoned slot the scan does not recognise, which freed a live Proto
// under ASan (P0-5/GC).  Mark the chain explicitly; no allocation, no ordering
// assumptions.
static void gcMarkErrFrames(void) {
    for (ErrFrame *f = errTop; f; f = f->prev) gcMarkObj(f->cl);
}

// Registers the interpreter's mark hooks once, on the first run().
static int rootsHooked;
// What runRegion found for a loop back edge.  `jit` is NULL when the slot was
// just blacklisted; otherwise `cont` is jitRunCode's continuation, and the
// caller applies its own completion test (the two callers differ on purpose).
typedef struct {
    Jit *jit;
    int cont;
} RegionRun;

// Charges a region bail to the slot: the profile counter and the permanent
// blacklist budget, which every completion failure shares.
static inline void regionBail(Jit *jit) {
    if (profEnabled) profBail();
    jit->bails++;
}

// The region dispatch shared by L_JMP and the numeric-for back edge: pick the
// compiled region that owns thisPc, blacklist a slot whose bail budget is spent,
// and run it.  `ef->ip` becomes the current instruction first, so a traceback
// from inside the code points at the back edge (V12).  `floopA` is the FLOOP's
// register base for profile attribution, or -1 for a plain JMP.  Returns false
// when no region owns the pc, so the caller counts a hot tick instead.
// always_inline: this is the back-edge fast path, and the constant floopA lets
// the JMP call site drop the profile block entirely.
#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline bool runRegion(Closure *cl, Proto *proto, int thisPc, Value *regs,
                             ErrFrame *ef, const uint8_t *curIp, int floopA,
                             RegionRun *run) {
    int which;
    if (isKind(proto->region, O_CD) && proto->regionPc == thisPc) which = 0;
    else if (isKind(proto->region2, O_CD) && proto->regionPc2 == thisPc) which = 1;
    else return false;
    Value reg = which ? proto->region2 : proto->region;
    Jit *jit = (Jit *)((CData *)asObj(reg))->data;
    if (jit->bails > JIT_MAX_BAILS) {
        if (which) proto->region2 = FALSE; else proto->region = FALSE;
        run->jit = NULL;
        return true;
    }
    if (profEnabled && floopA >= 0 &&
        isNum(regs[floopA]) && isNum(regs[floopA + 1]) && isNum(regs[floopA + 2])) {
        // attribute the region's body ops to the proto's pcs
        double fin = asNum(regs[floopA + 1]), step = asNum(regs[floopA + 2]);
        double it = asNum(regs[floopA]);
        uint64_t iters = 1;
        if (step > 0 && it <= fin) iters = (uint64_t)((fin - it) / step) + 1;
        else if (step < 0 && it >= fin) iters = (uint64_t)((it - fin) / (-step)) + 1;
        profRegion(proto, thisPc, iters);
    }
    ef->ip = curIp;
    run->jit = jit;
    run->cont = jitRunCode(jit, cl, regs, 0, regs, 0);
    return true;
}

// One `x <op> K[k]` step as an expression, following ARITHK exactly: the
// numeric fast path, then coerce (which also covers cdata operands, whose
// result arithResult wraps), then the metamethod.  The metamethod index lines
// up with the ARITH_* kind -- both run ADD, SUB, MUL, DIV, IDIV, MOD -- so `op`
// alone selects it.  The fused two-constant ops keep their intermediate in a C
// Lua `%` is a - floor(a/b)*b.  The common numeric-for shape is two
// integer-valued, non-negative doubles; an integer remainder avoids the divide,
// floor call and multiply.  Every other sign, fraction, zero, NaN or large
// value takes the exact floating-point expression.
static inline double modDouble(double x, double y) {
    if (x >= 0.0 && y > 0.0 && x < 9223372036854775808.0 && y < 9223372036854775808.0) {
        int64_t ix = (int64_t)x, iy = (int64_t)y;
        if ((double)ix == x && (double)iy == y) return (double)(ix % iy);
    }
    return x - floor(x / y) * y;
}

// value instead of a register, which is why they cannot use the ARITHK macro:
// that one writes R[a] and dispatches.
#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline Value arithKStep(Value x, Value kv, int op) {
    double p, q;
    bool plain = isNum(x) && isNum(kv);
    if (plain) {
        p = asNum(x); q = asNum(kv);
    } else if (!coerce(x, &p) || !coerce(kv, &q)) {
        return metaBin(MM_ADD + op, x, kv,
                       "attempt to perform arithmetic on a non-number");
    }
    double res;
    switch (op) {
    case ARITH_SUB: res = p - q; break;
    case ARITH_SUB + 1: res = p * q; break;
    case ARITH_ADD + 5: res = p - floor(p / q) * q; break;   // MODK's form
    default: res = p + q; break;
    }
    // A plain-number pair cannot need cdata wrapping, exactly as ARITHK's fast
    // path stores num(res) directly.
    if (plain) return num(res);
    return arithResult(x, kv, op, res);
}

// `x == y` as CMPEQ spells it out: numbers compare as IEEE doubles (-0.0 == 0.0,
// NaN != NaN), identical values are equal without a call, cdata coerces, and two
// tables with __eq ask the metamethod.  The caller sets curEf->ip first, because
// __eq can run Lua and raise.
#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline Value valueEq(Value x, Value y) {
    if (isNum(x) && isNum(y)) return boo(asNum(x) == asNum(y));
    if (x == y) return TRUE;
    if (isCdata(x) || isCdata(y)) {
        int r = cdataCompare(x, y, CDATA_CMP_EQ);
        if (r >= 0) return boo(r != 0);
        double a, b;
        if (coerce(x, &a) && coerce(y, &b)) return boo(a == b);
    }
    if (isKind(x, O_TAB) && isKind(y, O_TAB) && !isNil(getmeta(x, MM_EQ)))
        return boo(!isFalsy(call1(getmeta(x, MM_EQ), x, y)));
    return FALSE;
}

// R[a] < y as CMPLT spells it out (numbers as IEEE doubles, strings by
// memcmp/length, then coerce, then __lt).  The branch-only fusions LTKJF/LEKJF
// must not write a result register, so they cannot use the macro: keep this in
// step with CMPLT.
#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline bool valueLt(Value lhs, Value y) {
    if (isNum(lhs) && isNum(y)) return asNum(lhs) < asNum(y);
    if (isKind(lhs, O_STR) && isKind(y, O_STR)) {
        Str *x = asObj(lhs), *z = asObj(y);
        int d = memcmp(x->data, z->data, x->len < z->len ? x->len : z->len);
        return d ? d < 0 : x->len < z->len;
    }
    if (isCdata(lhs) || isCdata(y)) {
        int r = cdataCompare(lhs, y, CDATA_CMP_LT);
        if (r >= 0) return r != 0;
    }
    double a, b;
    if (coerce(lhs, &a) && coerce(y, &b)) return a < b;
    return !isFalsy(metaBin(MM_LT, lhs, y, "attempt to compare incompatible values"));
}

// R[a] <= y, exactly as CMPLE has it: a native <= (not !(y < x), which would
// call NaN <= x true), and the __le fallback is `not (y < x)` reversed.
#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline bool valueLe(Value lhs, Value y) {
    if (isNum(lhs) && isNum(y)) return asNum(lhs) <= asNum(y);
    if (isKind(lhs, O_STR) && isKind(y, O_STR)) {
        Str *x = asObj(lhs), *z = asObj(y);
        int d = memcmp(x->data, z->data, x->len < z->len ? x->len : z->len);
        return d ? d < 0 : x->len <= z->len;
    }
    if (isCdata(lhs) || isCdata(y)) {
        int r = cdataCompare(lhs, y, CDATA_CMP_LE);
        if (r >= 0) return r != 0;
    }
    double a, b;
    if (coerce(lhs, &a) && coerce(y, &b)) return a <= b;
    Value h = getmeta(lhs, MM_LE);
    if (isNil(h)) h = getmeta(y, MM_LE);
    if (isNil(h))
        return !isFalsy(metaBin(MM_LT, y, lhs, "attempt to compare incompatible values"));
    return !isFalsy(call1(h, lhs, y));
}

// The fused ops' field lookup, kept out of run()'s body: see the note where the
// call-state slots are declared for why run()'s code size is worth hoarding.
static Value fieldLookup(Value t, Value k, uint32_t pc, const uint8_t *code);

// Direct array-part access for the table fusions.  They are the hot path of a
// numeric loop over a dense array, and keeping them small is the point: the
// generic getTabFast/setTabFast code is large, and inlining it into a handler
// that also carries the loop control or an arithmetic step cost more in CPI
// than the dispatch it saved.  Anything these reject -- a non-table, a key that
// is not a positive integer, a nil slot (so __index/__newindex may answer), a
// grow, a metatable where a store could reach __newindex -- goes to the
// out-of-line generic path, which is exactly getTabFast/setTabFast and
// tableIndex/newindex.
#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline bool tabArrayGet(Value t, Value k, Value *out) {
    if (!isKind(t, O_TAB)) return false;
    Table *tab = asObj(t);
    if (!isNum(k)) return false;
    double d = asNum(k);
    if (!(d >= 1 && d <= (double)tab->alen)) return false;
    uint32_t i = (uint32_t)d;
    if ((double)i != d) return false;
    Value v = tab->arr[i - 1];
    if (isNil(v)) return false;
    *out = v;
    return true;
}

#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline bool tabArraySet(Value t, Value k, Value v) {
    if (!isKind(t, O_TAB)) return false;
    Table *tab = asObj(t);
    if (!isNum(k)) return false;
    double d = asNum(k);
    if (!(d >= 1 && d <= (double)tab->alen + 1)) return false;
    uint32_t i = (uint32_t)d;
    if ((double)i != d) return false;
    if (i <= tab->alen) {
        // An existing array slot: only a nil slot behind a metatable can need
        // __newindex, and setTabFast leaves that to the generic path too.
        if (tab->meta && isNil(tab->arr[i - 1])) return false;
        gcSet(&tab->arr[i - 1], v);
        return true;
    }
    // The append: metatable-free, room in the array part, non-nil value.
    if (!tab->meta && !isNil(v) && i <= tab->acap) {
        gcSet(&tab->arr[i - 1], v);
        tab->alen = i;
        return true;
    }
    return false;
}

// The generic halves of the table fusions, out of line for the reason above.
static Value tabIndexSlow(Value t, Value k);
static void tabSetSlow(Value t, Value k, Value v);

// TYPEEQ's view of the global `type`: which value _G["type"] resolves to, and
// whether it is the registered native.  Validated by globalsVersion, so a
// rebinding (or a metatable on _G) costs a re-resolution on the next compare
// instead of a field-cache probe on every one.
static Value typeCache = NIL;
static uint32_t typeCacheVersion;
static bool typeCacheNative;
static bool typeCacheValid;     // false until the first resolution
static Value typeKey = NIL;      // interned "type", rooted on first use
static bool typeKeyInit;

// Resolves the cache if it is stale, then answers `type(arg)` or calls the
// rebound global with that one argument.  Cold: the handler only calls it when
// the version moved or the cached value is not the native.
static Value typeEqSlow(Value arg) {
    if (!typeCacheValid || typeCacheVersion != globalsVersion) {
        if (!typeKeyInit) { typeKeyInit = true; typeKey = str("type"); gcRoot(&typeKey); }
        Value fn = NIL;
        if (isKind(globals, O_TAB)) {
            // The same resolution GETFIELD performs on _G: a metatable's
            // __index counts, so an absent entry is not cached as "absent".
            if (!getTabFast(globals, typeKey, &fn)) fn = tableIndex(globals, typeKey);
        }
        typeCache = fn;
        typeCacheNative = isKind(fn, O_NAT) && ((Native *)asObj(fn))->fn == ljTypeNativeFn;
        typeCacheVersion = globalsVersion;
        typeCacheValid = true;
    }
    if (typeCacheNative) return ljTypeName(arg);
    // A rebound or wrapped `type` is called with the one argument, exactly as
    // the GETFIELD; CALL pair did, so a non-function raises the call's own error.
    Value one = arg, res = NIL;
    call(typeCache, &one, 1, &res, 1);
    return res;
}
// The field lookup the fused call preludes need (CALLG, CALLG1, SELFCALL1):
// the per-pc field cache for a metatable-free table, then the same helpers
// GETFIELD and SELF fall back to.  Declared here and defined after run() so the
// superinstructions' code stays out of run()'s body: run() is one huge
// computed-goto function whose hot handler layout moves with every byte added
// inside it, and the fib benchmark changes by several percent when it does.
static Value fieldLookup(Value t, Value k, uint32_t pc, const uint8_t *code);

static int runEngine(Closure *cl, Value *args, int nargs, Value *ret, int nres,
                     const JitResume *resume) {
    Proto *p = cl->proto;
    if (stackTop + REGS > STACK) fail("stack overflow");

    Value *R = &stack[stackTop];
    size_t frame = stackTop;
    // The slots this invocation owns start here, one frame each: nested run()
    // invocations start above every frame of their caller, so their slices
    // never collide.  `depth` counts the inline frames pushed so far, and a
    // return at depth 0 leaves run() itself.
    CallState *st = &callStates[frame / REGS];
    int depth = 0;
    stackTop += REGS;

    // Only the registers the compiler says the chunk can touch need clearing;
    // numRegs == 0 means an image without the field.
    int nregs = p->numRegs ? p->numRegs : REGS;
    Value *va;
    int nva, top;
    if (!resume) {
        for (int i = 0; i < nregs; i++) R[i] = NIL;
        R[0] = globals;
        int numParams = p->numParams;
        for (int i = 0; i < numParams && i < nargs; i++) R[i + 1] = args[i];
        // Extra arguments stay in the caller's frame, which outlives this one.
        va = args + numParams;
        nva = nargs > numParams ? nargs - numParams : 0;
        top = 0;
    } else {
        // Resume from a whole-function JIT bail: the machine frame's registers
        // are the authoritative state, including the completed prefix's side
        // effects in its locals.  Copy them into the fresh frame instead of
        // replaying the prefix.
        if (resume->pc < 1 || resume->pc > p->numOps)
            fail("invalid resume pc");
        int copy = resume->nregs;
        if (copy < 0 || copy > REGS || (copy && !resume->regs))
            fail("invalid resume registers");
        for (int i = 0; i < copy; i++) R[i] = resume->regs[i];
        // Slots the compiled frame never wrote are dead; clear them as a
        // normal frame entry would.
        for (int i = copy; i < nregs; i++) R[i] = NIL;
        R[0] = globals;
        va = resume->va;
        nva = resume->nva;
        top = resume->top;
    }

    // The open-upvalue list head lives in this frame's slice of the global
    // openLists array, not in a local: an Upval on the list is reachable from
    // nothing else while it is open, and the conservative scan is not obliged to
    // find a local, whose failure mode is silent.
    Upval **openCell = &openLists[frame / REGS];
    *openCell = NULL;
    // A CallState slot is only written when its frame pushes an inline callee;
    // one left behind by an earlier frame at this offset must not be read by
    // closeUpvalsFrom after an unwind (its Upvals may already be swept).
    callStates[frame / REGS].open = NULL;
    Upval *open = NULL;
    if (resume && resume->open) {
        // Ownership of the machine frame's chain moves to this interpreter
        // frame: rebind each slot that points into the copied register buffer
        // and publish the chain here, so CLOSE/RET and the collector see it.
        // The machine head must stop being a registered JIT-owned list.
        jitOpenForgetList(resume->open);
        uintptr_t base = (uintptr_t)resume->regs;
        uintptr_t limit = base + (uintptr_t)resume->nregs * sizeof(Value);
        for (Upval *upval = resume->open; upval; ) {
            Upval *next = upval->next;
            uintptr_t slot = (uintptr_t)upval->slot;
            if (resume->regs && slot >= base && slot < limit &&
                (slot - base) % sizeof(Value) == 0)
                upval->slot = &R[(slot - base) / sizeof(Value)];
            upval->next = open;
            open = upval;
            upval = next;
        }
        *openCell = open;
    }
    if (!rootsHooked) {
        rootsHooked = 1;
        gcAtMark(gcMarkOpenLists);
        gcAtMark(gcMarkCallStates);
        gcAtMark(gcMarkErrFrames);
    }
    if (fieldICEnabled < 0) fieldICEnabled = getenv("LJ_NOIC") == NULL;
    const uint8_t *code = p->code;
    // ip points at the next instruction; jumps advance it by offset*4, and the
    // targets are validated when the bytecode is read.
    const uint8_t *ip = resume ? code + (size_t)(resume->pc - 1) * 4 : code;
    int nout = 0;

    // This frame's traceback record is a local, and only this frame's: an inline
    // call keeps its record in the CallState slot it pushes, and `curEf` is the
    // one that is running.
    ErrFrame ef = { errTop, cl, resume ? ip : NULL };
    ErrFrame *curEf = &ef;
    errTop = &ef;

#define CURPC ((int)((i - code) / 4))

    // Threaded dispatch: computed goto is a gcc/clang extension.  The range
    // designator fills every byte with no handler, so the hot dispatch needs no
    // range check.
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
        [LE] = &&L_LE, [EQK] = &&L_EQK, [LTK] = &&L_LTK, [LEK] = &&L_LEK,
        [JMP] = &&L_JMP, [JF] = &&L_JF, [CALL] = &&L_CALL,
        [RET] = &&L_RET,
        [CLOSURE] = &&L_CLOSURE, [GETUPV] = &&L_GETUPV,
        [SETUPV] = &&L_SETUPV,
        [CLOSE] = &&L_CLOSE, [VARARG] = &&L_VARARG,
        [SETLIST] = &&L_SETLIST, [FPREP] = &&L_FPREP,
        [FLOOP] = &&L_FLOOP, [FFLOOP] = &&L_FFLOOP,
        [TFORCALL] = &&L_TFORCALL, [JNIL] = &&L_JNIL,
        [GETUPVSELF] = &&L_GETUPVSELF, [GETUPV2] = &&L_GETUPV2,
        [JT] = &&L_JT, [MOVE2] = &&L_MOVE2,
        [CALLG] = &&L_CALLG, [CALL1] = &&L_CALL1,
        [GETUPVFIELD] = &&L_GETUPVFIELD,
        [CALLG1] = &&L_CALLG1, [CALLU] = &&L_CALLU,
        [CALLU1SUB] = &&L_CALLU1SUB, [SELFCALL1] = &&L_SELFCALL1,
        [MODKADDK] = &&L_MODKADDK, [MULKMODK] = &&L_MULKMODK,
        [NEWTAB2] = &&L_NEWTAB2,
        [EQKJF] = &&L_EQKJF, [ADDLOOP] = &&L_ADDLOOP, [TYPEEQ] = &&L_TYPEEQ,
        [TABADD] = &&L_TABADD, [LTKJF] = &&L_LTKJF, [LEKJF] = &&L_LEKJF,
        [MULSETTAB] = &&L_MULSETTAB, [GETFIELD2] = &&L_GETFIELD2,
        [UPVADD] = &&L_UPVADD, [FIELDADD] = &&L_FIELDADD, [FIELDMUL] = &&L_FIELDMUL,
        [CALL0] = &&L_CALL0,
        [MULSETTABLOOP] = &&L_MULSETTABLOOP,
        [TABADDLOOP] = &&L_TABADDLOOP,
        [MULKMODADDLOOP] = &&L_MULKMODADDLOOP,
    };
#if defined(__GNUC__)
#pragma GCC diagnostic pop
#endif
    const uint8_t *i;
    uint8_t a, b, c;
#define NEXT()                                                  \
    do {                                                        \
        i = ip; ip += 4;                                        \
        a = i[1]; b = i[2]; c = i[3];                           \
        profExec(p, i[0], (uint32_t)CURPC);                     \
        goto *dispatch[i[0]];                                   \
    } while (0)

    NEXT();
L_MOVE: R[a] = R[b]; NEXT();
L_MOVE2: R[a] = R[b]; R[a + 1] = R[c]; NEXT();
L_LOADK: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            R[a] = p->consts[bc];
            NEXT();
        }
L_GETTAB: {
            curEf->ip = i;
            Value t = R[b], k = R[c];
            if (!getTabFast(t, k, &R[a]) && !getByteCdata(t, k, &R[a])) R[a] = tableIndex(t, k);
            NEXT();
        }
L_SETTAB: {
            curEf->ip = i;
            Value t = R[a], k = R[b], v = R[c];
            if (!setTabFast(t, k, v)) newindex(t, k, v);
            NEXT();
        }
L_SETFIELD: {
            curEf->ip = i;
            Value t = R[a], v = R[b], k = constKey(p, c);
            if (!setTabFast(t, k, v)) newindex(t, k, v);
            NEXT();
        }
L_NEWTAB: {
            curEf->ip = i;
            R[a] = obj(newTablePrealloc(b, c));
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
            R[a] = bitResult(R[b], R[b], ~cdataToI64(R[b], "attempt to complement a non-number"));
            NEXT();

// Both operands plain numbers: no metamethod can apply, so only the slow path
// needs the out-of-line helpers and the traceback pc.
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
                      int64_t x = cdataToI64(R[b], "attempt to perform bitwise op on a non-number"), \
                              y = cdataToI64(R[c], "attempt to perform bitwise op on a non-number"); \
                      R[a] = bitResult(R[b], R[c], (expr)); NEXT(); }
// R[a] = R[b] == y, where y is R[c] or K[c].  Shared by EQ and EQK so the two
// forms cannot drift: numbers compare as IEEE doubles (-0.0 == 0.0, NaN !=
// NaN), a constant is never a table, so the __eq branch can only fire for the
// register form.
#define CMPEQ(y) { Value rv = (y); \
            if (isNum(R[b]) && isNum(rv)) { \
                R[a] = boo(asNum(R[b]) == asNum(rv)); \
            } \
            else if (R[b] == rv) R[a] = TRUE; \
            else if (isCdata(R[b]) || isCdata(rv)) { \
                int cr = cdataCompare(R[b], rv, CDATA_CMP_EQ); \
                if (cr >= 0) R[a] = boo(cr != 0); \
                else { double x, z; \
                       R[a] = boo(coerce(R[b], &x) && coerce(rv, &z) && x == z); } \
            } \
            else if (isKind(R[b], O_TAB) && isKind(rv, O_TAB) && !isNil(getmeta(R[b], MM_EQ))) { \
                curEf->ip = i; \
                R[a] = boo(!isFalsy(call1(getmeta(R[b], MM_EQ), R[b], rv))); \
            } \
            else R[a] = FALSE; \
            NEXT(); }
// R[a] = R[b] < y, where y is R[c] or K[c].  The comparison semantics are
// spelled out once per form so LT/LTK (and LE/LEK) cannot drift.
#define CMPLT(y) { Value rv = (y); \
            if (isNum(R[b]) && isNum(rv)) { \
                R[a] = boo(asNum(R[b]) < asNum(rv)); \
            } else if (isKind(R[b], O_STR) && isKind(rv, O_STR)) { \
                Str *x = asObj(R[b]), *z = asObj(rv); \
                int d = memcmp(x->data, z->data, x->len < z->len ? x->len : z->len); \
                R[a] = boo(d ? d < 0 : x->len < z->len); \
            } else { \
                curEf->ip = i; \
                int cr = (isCdata(R[b]) || isCdata(rv)) \
                    ? cdataCompare(R[b], rv, CDATA_CMP_LT) : -1; \
                if (cr >= 0) R[a] = boo(cr != 0); \
                else { double x, z; \
                if (coerce(R[b], &x) && coerce(rv, &z)) R[a] = boo(x < z); \
                else R[a] = boo(!isFalsy(metaBin(MM_LT, R[b], rv, \
                                                 "attempt to compare incompatible values"))); } \
            } \
            NEXT(); }
// A native <=, not !(b < a): the latter would report NaN <= x as true.  The
// __le fallback is `not (b < a)` reversed, so it stays explicit.
#define CMPLE(y) { Value rv = (y); \
            if (isNum(R[b]) && isNum(rv)) { \
                R[a] = boo(asNum(R[b]) <= asNum(rv)); \
            } else if (isKind(R[b], O_STR) && isKind(rv, O_STR)) { \
                Str *x = asObj(R[b]), *z = asObj(rv); \
                int d = memcmp(x->data, z->data, x->len < z->len ? x->len : z->len); \
                R[a] = boo(d ? d < 0 : x->len <= z->len); \
            } else { \
                curEf->ip = i; \
                int cr = (isCdata(R[b]) || isCdata(rv)) \
                    ? cdataCompare(R[b], rv, CDATA_CMP_LE) : -1; \
                if (cr >= 0) R[a] = boo(cr != 0); \
                else { double x, z; \
                if (coerce(R[b], &x) && coerce(rv, &z)) R[a] = boo(x <= z); \
                else { \
                    Value h = getmeta(R[b], MM_LE); \
                    if (isNil(h)) h = getmeta(rv, MM_LE); \
                    if (isNil(h)) \
                        R[a] = boo(!isFalsy(metaBin(MM_LT, rv, R[b], \
                                                     "attempt to compare incompatible values"))); \
                    else R[a] = boo(!isFalsy(call1(h, R[b], rv))); \
                } } \
            } \
            NEXT(); }
// R[a] = R[b] <op> K[c], where the constant follows the LOADK convention.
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
L_EQ: CMPEQ(R[c])
L_EQK: CMPEQ(p->consts[c])
L_LT: CMPLT(R[c])
L_LTK: CMPLT(p->consts[c])
L_LE: CMPLE(R[c])
L_LEK: CMPLE(p->consts[c])
L_JMP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            int16_t off = (int16_t)bc;
            // A backwards jump is a while/repeat back edge: the same hot-loop
            // trigger the numeric-for ops use.
            // The flag is read directly: jitOn() is an out-of-line call in
            // every build, and a back edge is the wrong place to pay one.
            if (jitEnabled && off < 0) {
                Proto *proto = cl->proto;
                int thisPc = CURPC;
                RegionRun run;
                if (runRegion(cl, proto, thisPc, R, curEf, i, -1, &run)) {
                    if (run.jit) {
                        int cont = run.cont;
                        // The region runs the loop to completion and returns the
                        // pc after the loop, or <= 0 after a guard failure.
                        ip = code + (size_t)(cont > 0 ? cont - 1 : thisPc) * 4;
                        if (cont <= 0) regionBail(run.jit);
                        NEXT();
                    }
                } else if ((isNil(proto->region) || isNil(proto->region2)) && jitTick(cl)) {
                    jitHotLoop(cl, thisPc, R, proto->numRegs ? proto->numRegs : REGS);
                }
            }
            ip += off * 4;
            NEXT();
        }
L_JF: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            if (isFalsy(R[a])) {
                ip += (int16_t)bc * 4;
            }
            NEXT();
        }
L_JT: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            int truthy = !isFalsy(R[a]);
            R[a] = boo(!truthy);
            if (truthy) ip += (int16_t)bc * 4;
            NEXT();
        }
L_CALL: {
            curEf->ip = i;
            int callArgs = b ? b - 1 : top - a - 1;
            int want = c ? c - 1 : -1;
            if (a + 1 + callArgs > REGS) fail("too many arguments");
            int got;
            Value fn = R[a];
            if (isKind(fn, O_CLO)) {
                Closure *callee = asObj(fn);
                Proto *calleeProto = callee->proto;
                // While the JIT is off, nothing here can run or compile machine
                // code, so the whole probe is skipped: no proto->jit load, no
                // compiled-code test and no jitTick() call per call.  With the
                // JIT on, the uncompiled proto is still the one tested first.
                if (jitEnabled) {
                    Value jitValue = calleeProto->jit;
                    if (jitValue != NIL && isKind(jitValue, O_CD)) {
                        Jit *jit = NULL;
                        // "All results" still has to stop at the frame end: the
                        // machine code writes into R[a..], so bound the count it
                        // may place there.  `want` keeps its meaning below (a
                        // negative value updates the frame top).
                        int jitWant = want >= 0 ? want : REGS - a;
                        got = jitTryRun(fn, &R[a + 1], callArgs, &R[a], jitWant, &jit);
                        if (got >= 0) {
                            if (got > jitWant) got = jitWant;
                            if (profEnabled) profJitCall();
                            goto callDone;
                        }
                        // The bail is charged exactly as callJit charges it.
                        // The code already ran, so interpret instead of asking
                        // for it again.
                        if (got == JIT_BAIL && jit->bails <= JIT_MAX_BAILS) jit->bails++;
                    } else if (jitValue == NIL && jitTick(callee)) {
                        jitHot(callee, 0, &R[a + 1], callArgs);
                    }
                }
                {
                    // Inline: no C call and no run() re-entry.  The hot counter
                    // still runs, so a closure that becomes hot is dispatched
                    // through machine code from its next call on.
                    if (stackTop + REGS > STACK) fail("stack overflow");
                    CallState *s = &st[depth++];
                    s->cl = cl; s->p = p; s->ip = ip;
                    s->open = open; s->frame = frame;
                    s->va = va;
                    s->top = top; s->nva = nva; s->retOff = a; s->want = want;
                    Value *argp = &R[a + 1];
                    R = &stack[stackTop];
                    frame = stackTop;
                    stackTop += REGS;
                    p = calleeProto;
                    cl = callee;
                    // One pass over the new frame's registers: the arguments
                    // land in R[1..], everything above them is cleared.  The
                    // separate clear-then-copy paid two stores per parameter.
                    int calleeRegs = p->numRegs ? p->numRegs : REGS;
                    int calleeParams = p->numParams;
                    int ncopy = callArgs < calleeParams ? callArgs : calleeParams;
                    R[0] = globals;
                    int j = 0;
                    for (; j < ncopy; j++) R[j + 1] = argp[j];
                    for (; j < calleeRegs - 1; j++) R[j + 1] = NIL;
                    // Extra arguments stay in the caller's frame, which outlives
                    // the callee.
                    va = argp + calleeParams;
                    nva = callArgs > calleeParams ? callArgs - calleeParams : 0;
                    open = NULL;
                    // The caller's list now lives only in s->open; the callee
                    // frame gets its own publication cell, initially empty.
                    *openCell = NULL;
                    openCell = &openLists[frame / REGS];
                    *openCell = NULL;
                    code = p->code;
                    ip = code;
                    top = 0;
                    curEf = &s->ef;
                    *curEf = (ErrFrame){ errTop, callee, NULL };
                    errTop = curEf;
                    NEXT();
                }
            } else if (isKind(fn, O_NAT) && a + 2 <= REGS) {
                // Natives write straight into the caller's result slots.
                // out[NRET] in call() is a per-call copy that made type() and
                // string functions pay an extra stack buffer plus a result
                // copy.  Fixed-result natives return at most two values, which
                // this condition reserves; the variable-result ones honour
                // nativeRetCap, set to the slots actually left in the frame.
                if (((Native *)asObj(fn))->flags & NAT_RESULT_CAP)
                    nativeRetCap = REGS - a;
                got = ((Native *)asObj(fn))->fn(&R[a + 1], callArgs, &R[a]);
                if (want >= 0 && got > want) got = want;
            } else {
                // The destination ends at R[REGS-1]; callBound checks both the
                // bounded and the all-results shape against that (P0-16).
                got = callBound(fn, &R[a + 1], callArgs, &R[a], want, REGS - a);
            }
callDone:
            if (a + got > REGS) fail("too many results");
            if (want < 0) top = a + got;
            else for (int j = got; j < want; j++) R[a + j] = NIL;
            NEXT();
        }
L_TFORCALL: {
            // B3 generic-for iteration.  Semantics are exactly the ops it
            // replaced: control = previous first result (the compiler seeds
            // R[b] with the initial control before the loop), call the
            // iterator with (state, control), and write `c` results to R[b..],
            // padding with nil.  JNIL then ends the loop on a nil first result.
            curEf->ip = i;
            R[a + 2] = R[b];
            int want = c;
            int got;
            Value fn = R[a];
            if (isKind(fn, O_CLO)) {
                Closure *callee = asObj(fn);
                Proto *calleeProto = callee->proto;
                if (jitEnabled) {
                    Value jitValue = calleeProto->jit;
                    if (jitValue != NIL && isKind(jitValue, O_CD)) {
                        Jit *jit = NULL;
                        got = jitTryRun(fn, &R[a + 1], 2, &R[b], want, &jit);
                        if (got >= 0) {
                            if (got > want) got = want;
                            if (profEnabled) profJitCall();
                            goto tforDone;
                        }
                        if (got == JIT_BAIL && jit->bails <= JIT_MAX_BAILS) jit->bails++;
                    } else if (jitValue == NIL && jitTick(callee)) {
                        jitHot(callee, 0, &R[a + 1], 2);
                    }
                }
                {
                    // Same inline-frame path as CALL, with the fixed two
                    // arguments and the results landing on the loop variables.
                    if (stackTop + REGS > STACK) fail("stack overflow");
                    CallState *s = &st[depth++];
                    s->cl = cl; s->p = p; s->ip = ip;
                    s->open = open; s->frame = frame;
                    s->va = va;
                    s->top = top; s->nva = nva; s->retOff = b; s->want = want;
                    Value *argp = &R[a + 1];
                    R = &stack[stackTop];
                    frame = stackTop;
                    stackTop += REGS;
                    p = calleeProto;
                    cl = callee;
                    int calleeRegs = p->numRegs ? p->numRegs : REGS;
                    int calleeParams = p->numParams;
                    int ncopy = 2 < calleeParams ? 2 : calleeParams;
                    R[0] = globals;
                    int j = 0;
                    for (; j < ncopy; j++) R[j + 1] = argp[j];
                    for (; j < calleeRegs - 1; j++) R[j + 1] = NIL;
                    va = argp + calleeParams;
                    nva = 2 > calleeParams ? 2 - calleeParams : 0;
                    open = NULL;
                    *openCell = NULL;
                    openCell = &openLists[frame / REGS];
                    *openCell = NULL;
                    code = p->code;
                    ip = code;
                    top = 0;
                    curEf = &s->ef;
                    *curEf = (ErrFrame){ errTop, callee, NULL };
                    errTop = curEf;
                    NEXT();
                }
            } else {
                got = callBound(fn, &R[a + 1], 2, &R[b], want, REGS - b);
            }
tforDone:
            for (int j = got; j < want; j++) R[b + j] = NIL;
            NEXT();
        }
L_JNIL: {
            // The generic-for terminator is the first value being nil, not
            // falsy: `false` keeps the loop going (as the EQ/NOT it replaced
            // did).
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            if (isNil(R[a])) ip += (int16_t)bc * 4;
            NEXT();
        }
// Third-wave handlers.  They sit just before L_RET because block order inside
// run() decides the hot handlers' addresses: this position measured neutral on
// fib (the others cost it 2-3%) at ~1% on loops.  Re-measure once the optimizer
// emits these.
L_MODKADDK: {
            // MODK t,b,k1; ADDK a,t,k2, with k1 and k2 packed into c.  The
            // intermediate value lives in a C local: neither metamethod can
            // observe a register, and each step keeps its own semantics.
            curEf->ip = i;
            unsigned packed = c;
            Value mid = arithKStep(R[b], p->consts[packed & 0x0F], ARITH_ADD + 5);
            R[a] = arithKStep(mid, p->consts[packed >> 4], ARITH_ADD);
            NEXT();
        }
L_MULKMODK: {
            // MULK t,b,k1; MODK a,t,k2, with k1 and k2 packed into c.  The
            // all-number case is folded here; anything else takes both
            // arithKStep steps, so MULK then MODK semantics are unchanged.
            unsigned packed = c;
            Value x = R[b];
            Value k1 = p->consts[packed & 0x0F], k2 = p->consts[packed >> 4];
            if (isNum(x) && isNum(k1) && isNum(k2)) {
                double prod = asNum(x) * asNum(k1), q = asNum(k2);
                R[a] = num(prod - floor(prod / q) * q);
            } else {
                curEf->ip = i;
                Value mid = arithKStep(x, k1, ARITH_SUB + 1);
                R[a] = arithKStep(mid, k2, ARITH_ADD + 5);
            }
            NEXT();
        }
L_EQKJF: {
            // EQK a,a,k; JF a,off: the boolean is written first, then the branch
            // tests it, so a traceback or a register read afterwards sees the
            // same value the pair left behind.
            curEf->ip = i;
            R[a] = valueEq(R[a], p->consts[b]);
            if (isFalsy(R[a])) ip += (int8_t)c * 4;
            NEXT();
        }
L_RET: {
            nout = b ? b - 1 : top - a;
            if (depth > 0) {
                // Inline return: write the results into the caller's frame and
                // resume it, with no C call.
                CallState *s = &st[depth - 1];
                if (s->want >= 0 && nout > s->want) nout = s->want;
                if (s->retOff + nout > REGS) fail("too many results");
                // R == &stack[frame] for every frame, so the caller's base is
                // recomputed instead of having been stored on the way in.
                Value *dst = &stack[s->frame] + s->retOff;
                if (nout == 1) dst[0] = R[a];
                else if (nout == 2) { dst[0] = R[a]; dst[1] = R[a + 1]; }
                else for (int j = 0; j < nout; j++) dst[j] = R[a + j];
                if (s->want < 0) s->top = s->retOff + nout;
                else for (int j = nout; j < s->want; j++) dst[j] = NIL;
                while (open) {
                    open->closed = *open->slot;
                    open->slot = &open->closed;
                    open = open->next;
                }
                // The callee's publication cell is dead now; its list was just
                // closed.  Clearing it keeps the cell from being read as a live
                // list after an unwind at this offset.
                openLists[frame / REGS] = NULL;
                // `frame` is still the callee's base here, which is where the
                // caller's stackTop sat before the frame was pushed.
                stackTop = frame;
                depth--;
                cl = s->cl; p = s->p; code = p->code; ip = s->ip;
                open = s->open; frame = s->frame; R = &stack[frame];
                s->open = NULL;   // now published in the caller's cell below
                openCell = &openLists[frame / REGS];
                // Nothing to publish when the caller holds no open upvalue: the
                // slot is either already NULL or holds a closed one that only
                // costs one dead mark.
                if (open) *openCell = open;
                va = s->va; nva = s->nva;
                top = s->top;
                // The head of the chain must be the caller's record, or the next
                // call in the caller would link its own record to the callee's,
                // which has already returned.  This frame's record points at it.
                curEf = s->ef.prev;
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
            // Rooted across the allocation: until newClosure returns, the only
            // reference to `sub` is this local.
            gcPushRoot(sub);
            Closure *n = newClosure(sub);
            gcPopRoot();
            for (int j = 0; j < sub->numUpvals; j++) {
                int16_t d = sub->upvals[j];
                if (d < 0) { n->upvals[j] = cl->upvals[-d - 1]; continue; }
                // Reuse the open upvalue for this slot, so closures over the same
                // local share it.
                Upval *upval = open;
                while (upval && upval->slot != &R[d]) upval = upval->next;
                if (!upval) {
                    upval = gcAlloc(sizeof(Upval), O_UPV);
                    upval->slot = &R[d];
                    upval->closed = NIL;
                    upval->next = open;
                    open = upval;
                }
                n->upvals[j] = upval;
            }
            // Published for closeUpvalsFrom: the local `open` would be lost by
            // the longjmp a pcall unwind uses (P0-5).
            *openCell = open;
            R[a] = obj(n);
            NEXT();
        }
L_GETUPV: R[a] = *cl->upvals[b - 1]->slot; NEXT();
L_GETUPV2: {
            R[a] = *cl->upvals[b - 1]->slot;
            R[a + 1] = *cl->upvals[c - 1]->slot;
            NEXT();
        }
L_SETUPV: *cl->upvals[a - 1]->slot = R[b]; NEXT();
L_CLOSE: {
            Upval **link = &open;
            while (*link) {
                Upval *upval = *link;
                if (upval->slot < &R[a]) { link = &upval->next; continue; }
                upval->closed = *upval->slot;
                upval->slot = &upval->closed;
                *link = upval->next;
            }
            *openCell = open;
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
// The shared back-edge of the numeric-for ops: run a compiled region when one
// owns this loop, count towards compilation otherwise, then jump.  The jump
// target was validated when the bytecode was read.
#define LOOP_BACKEDGE(bc) do {                                         \
            if (jitEnabled) {                                          \
                curEf->ip = i;                                          \
                int thisPc = CURPC;                                     \
                Proto *proto = cl->proto;                               \
                RegionRun run;                                          \
                if (runRegion(cl, proto, thisPc, R, curEf, i, a, &run)) { \
                    if (run.jit) {                                      \
                        int cont = run.cont;                            \
                        if (cont > 0) {                                 \
                            /* completion returns the pc after the FLOOP; any */ \
                            /* other pc is a bail, and has to be counted here */ \
                            /* or a region that fails every iteration is never */ \
                            /* blacklisted.                                 */ \
                            if (cont != thisPc + 2) regionBail(run.jit); \
                            ip = code + (size_t)(cont - 1) * 4; NEXT();  \
                        }                                               \
                        regionBail(run.jit);                            \
                        /* resume at the FPREP, which precedes the body */ \
                        ip = i + (int64_t)(int16_t)(bc) * 4;            \
                        NEXT();                                         \
                    }                                                   \
                } else if ((isNil(proto->region) || isNil(proto->region2)) && jitTick(cl)) { \
                    jitHotLoop(cl, thisPc, R,                           \
                        proto->numRegs ? proto->numRegs : REGS);        \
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
// The numeric-for control and its back edge, shared by FFLOOP and ADDLOOP so
// the two cannot drift: R[a] is the counter, R[a+1] the limit, R[a+2] the step,
// and `bc` is the loop edge's offset.  The compiler proved the body never
// writes R[a..a+2], so the FPREP's coerced numbers survive.
#define FLOOP_CONTROL(bc) do {                                     \
            double fin = asNum(R[a + 1]), step = asNum(R[a + 2]);   \
            double it = asNum(R[a]) + step;                         \
            R[a] = num(it);                                         \
            if (!(step < 0 ? it >= fin : it <= fin)) NEXT();         \
            LOOP_BACKEDGE(bc);                                      \
        } while (0)
L_FFLOOP: {
            uint16_t bc = (uint16_t)b | ((uint16_t)c << 8);
            FLOOP_CONTROL(bc);
        }
L_TYPEEQ: {
            // `type(R[b]) == K[c&15]`, then branch when it is false.  The cached
            // global is the hot case: with the registered native it is one
            // ljTypeName call, no dispatch and no frame.  Anything else is
            // called by typeEqSlow, so a rebound or wrapped type keeps its
            // behaviour (and its errors).
            curEf->ip = i;
            unsigned packed = c;
            Value tv;
            if (typeCacheValid && typeCacheVersion == globalsVersion && typeCacheNative)
                tv = ljTypeName(R[b]);
            else
                tv = typeEqSlow(R[b]);
            R[a] = valueEq(tv, p->consts[packed & 0x0F]);
            if (isFalsy(R[a])) ip += (packed >> 4) * 4;
            NEXT();
        }
L_FIELDADD: {
            // R[a] = R[b][K[k]] <op> R[c&15][K[k]]: both reads take GETFIELD's
            // path in the pair's order (own field, __index, then its error),
            // then ADD/MUL's arithmetic.  The second read uses the next cache
            // slot so the two sites do not evict each other.
            curEf->ip = i;
            unsigned packed = c;
            Value key = p->consts[packed >> 4];
            uint32_t site = (uint32_t)CURPC * 2;
            Value lhs = fieldLookup(R[b], key, site, p->code);
            Value rhs = fieldLookup(R[packed & 0x0F], key, site + 1, p->code);
            R[a] = arithKStep(lhs, rhs, ARITH_ADD);
            NEXT();
        }
L_FIELDMUL: {
            // Same shape, multiplying the two fields.
            curEf->ip = i;
            unsigned packed = c;
            Value key = p->consts[packed >> 4];
            uint32_t site = (uint32_t)CURPC * 2;
            Value lhs = fieldLookup(R[b], key, site, p->code);
            Value rhs = fieldLookup(R[packed & 0x0F], key, site + 1, p->code);
            R[a] = arithKStep(lhs, rhs, ARITH_SUB + 1);
            NEXT();
        }
L_TABADD: {
            // R[a] = R[a] + R[b][R[c]]: the element is read first, so an index
            // error or an __index metamethod happens before the arithmetic and
            // its error.  The dense-array case is decided here; everything else
            // goes to the generic path out of line.
            Value t = R[b], idx = R[c], v;
            if (!tabArrayGet(t, idx, &v)) {
                curEf->ip = i;
                v = tabIndexSlow(t, idx);
            }
            Value lhs = R[a];
            if (isNum(lhs) && isNum(v)) {
                R[a] = num(asNum(lhs) + asNum(v));
            } else {
                curEf->ip = i;
                R[a] = arithKStep(lhs, v, ARITH_ADD);
            }
            NEXT();
        }
L_GETFIELD2: {
            // R[a] = R[b][K[c>>4]]; R[a+1] = R[c&15][K[c>>4]].  Both lookups are
            // GETFIELD's (own field, then __index, then the error) in the pair's
            // order, through the shared helper; the second uses the next cache
            // slot so the two sites do not evict each other.
            curEf->ip = i;
            unsigned packed = c;
            Value key = p->consts[packed >> 4];
            uint32_t site = (uint32_t)CURPC * 2;
            R[a] = fieldLookup(R[b], key, site, p->code);
            R[a + 1] = fieldLookup(R[packed & 0x0F], key, site + 1, p->code);
            NEXT();
        }
L_MULSETTAB: {
            // R[a][R[b]] = R[b] * K[c]: the multiply first (its errors and
            // metamethods), then the store.  A dense-array store is done here;
            // anything else (grow, metatable, non-integer key, non-table) takes
            // setTabFast/newindex out of line, so the store path and its error
            // order are the pair's.
            Value t = R[a], key = R[b], kv = p->consts[c], v;
            if (isNum(key) && isNum(kv)) {
                v = num(asNum(key) * asNum(kv));
            } else {
                curEf->ip = i;
                v = arithKStep(key, kv, ARITH_SUB + 1);
            }
            if (!tabArraySet(t, key, v)) {
                curEf->ip = i;
                tabSetSlow(t, key, v);
            }
            NEXT();
        }
L_LTKJF: {
            // `if not (R[a] < K[b]) pc += off`: the comparison's result is dead
            // in the bytecode, so nothing is written to R[a].  The numeric pair
            // is the hot case and is decided here without a boolean, a store or
            // an error-frame update; everything else falls into valueLt, which
            // is CMPLT's semantics (strings, coerce, __lt).
            Value lhs = R[a], kv = p->consts[b];
            if (isNum(lhs) && isNum(kv)) {
                if (!(asNum(lhs) < asNum(kv))) ip += (int8_t)c * 4;
            } else {
                curEf->ip = i;
                if (!valueLt(lhs, kv)) ip += (int8_t)c * 4;
            }
            NEXT();
        }
L_LEKJF: {
            // `if not (R[a] <= K[b]) pc += off`, same shape as LTKJF.
            Value lhs = R[a], kv = p->consts[b];
            if (isNum(lhs) && isNum(kv)) {
                if (!(asNum(lhs) <= asNum(kv))) ip += (int8_t)c * 4;
            } else {
                curEf->ip = i;
                if (!valueLe(lhs, kv)) ip += (int8_t)c * 4;
            }
            NEXT();
        }
L_ADDLOOP: {
            // ADD a,a,b then FFLOOP a+1,off.  The add takes L_ADD's own path
            // (numeric fast path, coerce, arithmetic metamethod); the loop
            // control and back edge are FLOOP_CONTROL's, the same code FFLOOP
            // runs, so the two cannot drift.  The offset is a signed byte here
            // and a 16-bit operand in FFLOOP, which is why this side
            // sign-extends it.
            double x, y;
            if (isNum(R[a]) && isNum(R[b])) {
                x = asNum(R[a]); y = asNum(R[b]);
                R[a] = num(x + y);
            } else {
                curEf->ip = i;
                if (coerce(R[a], &x) && coerce(R[b], &y))
                    R[a] = arithResult(R[a], R[b], ARITH_ADD, x + y);
                else
                    R[a] = metaBin(MM_ADD, R[a], R[b],
                                   "attempt to perform arithmetic on a non-number");
            }
            a = (uint8_t)(a + 1);                          // the loop's base
            FLOOP_CONTROL((uint16_t)(int16_t)(int8_t)c);
        }
// Loop-body fusions: the body op runs with its own semantics, then the shared
// FLOOP_CONTROL does the numeric-for control and the back edge.  Their offsets
// are biased by 8 in the packed nibble, so each decodes to a signed
// instruction offset.
L_MULSETTABLOOP: {
            // MULSETTAB then FFLOOP base b: `for i do t[i] = i * k end`, where
            // the counter register is also the key.  Same fast store as
            // MULSETTAB, then the shared loop control.
            Value t = R[a], key = R[b], kv = p->consts[c & 0x0F], v;
            if (isNum(key) && isNum(kv)) {
                v = num(asNum(key) * asNum(kv));
            } else {
                curEf->ip = i;
                v = arithKStep(key, kv, ARITH_SUB + 1);
            }
            if (!tabArraySet(t, key, v)) {
                curEf->ip = i;
                tabSetSlow(t, key, v);
            }
            a = b;                                    // the loop base
            FLOOP_CONTROL((uint16_t)(int16_t)((c >> 4) - 8));
        }
L_TABADDLOOP: {
            // TABADD then FFLOOP base a+1, with the same array fast path.
            Value t = R[b], idx = R[c & 0x0F], v;
            if (!tabArrayGet(t, idx, &v)) {
                curEf->ip = i;
                v = tabIndexSlow(t, idx);
            }
            Value lhs = R[a];
            if (isNum(lhs) && isNum(v)) {
                R[a] = num(asNum(lhs) + asNum(v));
            } else {
                curEf->ip = i;
                R[a] = arithKStep(lhs, v, ARITH_ADD);
            }
            a = (uint8_t)(a + 1);                     // the loop base
            FLOOP_CONTROL((uint16_t)(int16_t)((c >> 4) - 8));
        }
L_MULKMODADDLOOP: {
            // R[sum] += (R[src] * K[k1]) % K[k2], then FFLOOP base sum+1.  This
            // is the numeric-for body of a loop like `s = s + (i*3) % 7`, so the
            // all-number case is computed here: it is exactly the arithmetic
            // the three arithKStep steps would perform, minus their type
            // checks.  Any other operand takes those steps, which keep
            // MULK/MODK/ADD semantics (coerce, metamethod) in that order.
            unsigned sum = a & 0x0F, src = b & 0x0F;
            int off = (int)(a >> 4) - 8;
            Value acc = R[sum], x = R[src];
            Value k1 = p->consts[b >> 4], k2 = p->consts[c & 0x0F];
            if (isNum(acc) && isNum(x) && isNum(k1) && isNum(k2)) {
                double prod = asNum(x) * asNum(k1), q = asNum(k2);
                double rem;
                if (prod >= 0.0 && q > 0.0 &&
                    prod < 9223372036854775808.0 && q < 9223372036854775808.0) {
                    // Positive operands: truncation is floor, and the double
                    // conversion is cheaper than libm's floor on this path.
                    rem = prod - (double)(int64_t)(prod / q) * q;
                } else {
                    rem = prod - floor(prod / q) * q;
                }
                R[sum] = num(asNum(acc) + rem);
            } else {
                curEf->ip = i;
                Value mid = arithKStep(x, k1, ARITH_SUB + 1);
                Value prod = arithKStep(mid, k2, ARITH_ADD + 5);
                R[sum] = arithKStep(acc, prod, ARITH_ADD);
            }
            a = (uint8_t)(sum + 1);                   // the loop base
            FLOOP_CONTROL((uint16_t)(int16_t)off);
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
            // The values live in the frame, which is a GC root, so no extra
            // rooting is needed across the allocations inside.
            R[a + 1] = newRecord(R[a], &R[a + 2], 1, b, &p->consts[c]);
            NEXT();
        }
// GETFIELD/SELF sit at the end of the handler list on purpose.  run() is one
// huge computed-goto function, so inserting the cache's code between the table
// handlers above shifted every handler after it: the tables benchmark, whose
// loop never executes either opcode, moved by 8% between two placements of the
// same code.  Only the dispatch table's labels matter to correctness.
L_GETFIELD: {
            curEf->ip = i;
            Value t = R[b], k = constKey(p, c);
            // A table with a metatable uses the cache too, but only for an own
            // hash field: that is what the entry validates, and it shadows
            // __index exactly as the full lookup would.  A negative answer is
            // never cached, because a metatable's __index could supply it.
            if (fieldICEnabled && isKind(t, O_TAB)) {
                Table *tab = (Table *)asObj(t);
                TabFieldIC *e = tabFieldEntry(fieldIC, (uint32_t)CURPC, p->code);
                Slot *s = tabFieldHit(e, tab, k, code);
                if (s) { R[a] = s->val; NEXT(); }
                // Only an own hash field is published: it is exactly what the
                // entry validates (code/cap/slot/key/non-nil) and it shadows
                // __index the way the full lookup would.  A miss is never
                // cached, so a metatable's __index and a delete keep falling
                // through to the generic path below.
                if (tab->cap && !isNum(k) && !isNil(k)) {
                    s = findSlot(tab->slots, tab->cap, k);
                    if (!isNil(s->key) && !isNil(s->val)) {
                        tabFieldSet(e, tab, s, code);
                        R[a] = s->val;
                        NEXT();
                    }
                }
                // Without a metatable nothing else can answer; with one, fall
                // through so __index is honoured.
                if (!tab->meta) { R[a] = tabGet(tab, k); NEXT(); }
            }
            if (!getTabFast(t, k, &R[a])) R[a] = tableIndex(t, k);
            NEXT();
        }
L_GETUPVSELF: {
            // Load the receiver table straight into the SELF receiver slot and
            // reuse the SELF lookup below.  The original GETUPV/SELF pair wrote
            // this same slot twice; sharing the handler keeps both the field IC
            // and metatable behavior identical.
            R[a + 1] = *cl->upvals[b - 1]->slot;
            b = a + 1;
            goto L_SELF;
        }
L_SELF: {
            curEf->ip = i;
            // The receiver is the table itself, not the result of the lookup.
            // It is stored before the lookup, which can run a metamethod that
            // allocates, and R[b] may be the slot being overwritten.
            Value t = R[b];
            R[a + 1] = t;
            Value k = constKey(p, c);
            if (fieldICEnabled && isKind(t, O_TAB)) {
                Table *tab = (Table *)asObj(t);
                TabFieldIC *e = tabFieldEntry(fieldIC, (uint32_t)CURPC, p->code);
                Slot *s = tabFieldHit(e, tab, k, code);
                if (s) { R[a] = s->val; NEXT(); }
                // Only an own hash field is published: it is exactly what the
                // entry validates (code/cap/slot/key/non-nil) and it shadows
                // __index the way the full lookup would.  A miss is never
                // cached, so a metatable's __index and a delete keep falling
                // through to the generic path below.
                if (tab->cap && !isNum(k) && !isNil(k)) {
                    s = findSlot(tab->slots, tab->cap, k);
                    if (!isNil(s->key) && !isNil(s->val)) {
                        tabFieldSet(e, tab, s, code);
                        R[a] = s->val;
                        NEXT();
                    }
                }
                // Without a metatable nothing else can answer; with one, fall
                // through so __index is honoured.
                if (!tab->meta) { R[a] = tabGet(tab, k); NEXT(); }
            }
            if (!getTabFast(t, k, &R[a])) R[a] = tableIndex(t, k);
            NEXT();
        }
// The interpreter superinstructions (vm/bytecode.h).  Each one computes the
// operands its fused pair would have produced and then enters the handler for
// the second half, so call and field semantics are CALL's and GETFIELD's rather
// than a copy of them that could drift.
L_CALL0: {
            // MOVE a,b; CALL a,1,c: the callee is copied into the call's base
            // register and the ordinary zero-argument call runs with the same
            // result encoding.
            R[a] = R[b];
            b = 1;
            goto L_CALL;
        }
L_CALL1: {
            // MOVE a+1,s; CALL a,2,c: the argument lands where the callee reads
            // it, then the ordinary call runs.
            R[a + 1] = R[b];
            b = 2;
            goto L_CALL;
        }
L_GETUPVFIELD: {
            // GETUPV a,up; GETFIELD a,a,k: the upvalue load reuses the result
            // register, exactly as the pair did, and the field handler reads it
            // back as R[b] with b == a.
            R[a] = *cl->upvals[b - 1]->slot;
            b = a;
            goto L_GETFIELD;
        }
// The second wave's handlers are written before the first wave's: the order of
// these cold blocks inside run() moves the hot handlers' addresses, and this
// order measured best for fib and methods (the wave-1-first order cost methods
// another 1.5%).  Re-measure both when the optimizer starts emitting them.
L_CALLG1: {
            // GETFIELD a,0,k; MOVE a+1,s; CALL a,2,2.  The callee is loaded
            // before the argument is copied, so an argument that reads the
            // call's own register sees the function, as the pair did.
            curEf->ip = i;
            unsigned src = c;
            Value fn = fieldLookup(R[0], p->consts[b], (uint32_t)CURPC, p->code);
            R[a] = fn;
            // `type(x)` in this fixed 1/1 shape needs no frame at all: answer it
            // here when the global really is the registered type() native.  The
            // compare is on the native's function pointer, so a rebound or
            // wrapped type -- a Lua function, another native, an __index chain --
            // has a different one and falls through to the ordinary call.
            if (isKind(fn, O_NAT) && ((Native *)asObj(fn))->fn == ljTypeNativeFn) {
                R[a] = ljTypeName(R[src]);
                NEXT();
            }
            R[a + 1] = R[src];
            b = 2;
            c = 2;
            goto L_CALL;
        }
L_UPVADD: {
            // ADDK a,<upvalue>; SETUPV up,a in one op: the value is added with
            // ADDK's semantics (arithKStep, so a metamethod is looked up on the
            // upvalue first) and the result is written back to the upvalue,
            // overwriting anything a metamethod did to it, exactly as SETUPV
            // would.
            Value cell = *cl->upvals[b - 1]->slot;
            curEf->ip = i;
            R[a] = arithKStep(cell, p->consts[c], ARITH_ADD);
            *cl->upvals[b - 1]->slot = R[a];
            NEXT();
        }
L_CALLU: {
            // GETUPV a,up; CALL a,b,c with b and c packed in `shape`.
            R[a] = *cl->upvals[b - 1]->slot;
            unsigned shape = c;
            b = (uint8_t)(shape & 0x0F);
            c = (uint8_t)(shape >> 4);
            goto L_CALL;
        }
L_CALLU1SUB: {
            // GETUPV a,up; SUBK a+1,b,k; CALL a,2,2, with the register and the
            // constant index packed into c (low/high nibble).  The subtraction
            // is L_SUBK's, slow path included: a non-number operand consults
            // coerce() and then the __sub metamethod before the call happens.
            curEf->ip = i;
            R[a] = *cl->upvals[b - 1]->slot;
            unsigned packed = c;
            unsigned src = packed & 0x0F;
            Value kv = p->consts[packed >> 4];
            double x, y;
            if (isNum(R[src]) && isNum(kv)) {
                x = asNum(R[src]); y = asNum(kv);
                R[a + 1] = num(x - y);
            } else if (coerce(R[src], &x) && coerce(kv, &y)) {
                R[a + 1] = arithResult(R[src], kv, ARITH_SUB, x - y);
            } else {
                R[a + 1] = metaBin(MM_ADD + 1, R[src], kv,
                                   "attempt to perform arithmetic on a non-number");
            }
            b = 2;
            c = 2;
            goto L_CALL;
        }
L_SELFCALL1: {
            // SELF a,b,k; MOVE a+2,s; CALL a,3,2, with the method's constant
            // index and the argument register packed into c (low/high nibble).
            // This one is hot as soon as the optimizer emits it (every `o:m(x)`
            // in a loop), so its lookup is inline: the shared fieldLookup is a
            // C call, and two of them per methods iteration cost more than the
            // two dispatches the fusion saves.
            curEf->ip = i;
            unsigned packed = c;
            unsigned src = packed >> 4;
            Value t = R[b], k = p->consts[packed & 0x0F];
            // The receiver is stored before the lookup, which can run a
            // metamethod that allocates, and R[b] may be the slot being
            // overwritten; the argument is copied after it, as the pair did.
            R[a + 1] = t;
            if (fieldICEnabled && isKind(t, O_TAB)) {
                Table *tab = (Table *)asObj(t);
                TabFieldIC *e = tabFieldEntry(fieldIC, (uint32_t)CURPC, p->code);
                Slot *s = tabFieldHit(e, tab, k, p->code);
                int own = s != NULL;
                if (s) R[a] = s->val;
                else if (tab->cap && !isNum(k) && !isNil(k)) {
                    s = findSlot(tab->slots, tab->cap, k);
                    if (!isNil(s->key) && !isNil(s->val)) {
                        tabFieldSet(e, tab, s, p->code);
                        R[a] = s->val;
                        own = 1;
                    }
                }
                // A miss is never cached: __index may answer it, and a delete
                // has to keep falling through to it.
                if (!own) {
                    if (!tab->meta) R[a] = tabGet(tab, k);
                    else if (!getTabFast(t, k, &R[a])) R[a] = tableIndex(t, k);
                }
            } else if (!getTabFast(t, k, &R[a])) R[a] = tableIndex(t, k);
            R[a + 2] = R[src];
            b = 3;
            c = 2;
            goto L_CALL;
        }
L_CALLG: {
            // GETFIELD a,0,k; CALL a,b,c with the two call operands packed in
            // `shape`.  R[0] is the frame's globals slot, so the lookup sees
            // whatever _G holds, metatable included.
            curEf->ip = i;
            unsigned shape = c;
            R[a] = fieldLookup(R[0], p->consts[b], (uint32_t)CURPC, p->code);
            b = (uint8_t)(shape & 0x0F);
            c = (uint8_t)(shape >> 4);
            goto L_CALL;
        }
L_NEWTAB2: {
            // NEWTAB a,0,2; SETFIELD a,v1,k1; SETFIELD a,v2,k2.  The table is
            // fresh and metatable-free, so the two writes cannot consult
            // __newindex; preallocate the two hash slots and store raw.
            curEf->ip = i;
            unsigned k1 = b >> 4, v1 = b & 0x0F;
            unsigned k2 = c >> 4, v2 = c & 0x0F;
            Table *t = newTablePrealloc(0, 2);
            R[a] = obj(t);
            tabSet(t, p->consts[k1], R[v1]);
            tabSet(t, p->consts[k2], R[v2]);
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

int run(Closure *cl, Value *args, int nargs, Value *ret, int nres) {
    return runEngine(cl, args, nargs, ret, nres, NULL);
}

int runResume(const JitResume *f) {
    if (!f || !f->cl) fail("invalid resume frame");
    if (f->nres < -1 || f->nres > REGS) fail("invalid resume result count");
    return runEngine(f->cl, NULL, 0, f->ret, (int)f->nres, f);
}

// See the declaration above: the fused ops' field lookup, kept out of run().
static Value fieldLookup(Value t, Value k, uint32_t pc, const uint8_t *code) {
    if (fieldICEnabled && isKind(t, O_TAB)) {
        Table *tab = (Table *)asObj(t);
        TabFieldIC *e = tabFieldEntry(fieldIC, pc, code);
        Slot *s = tabFieldHit(e, tab, k, code);
        if (s) return s->val;
        if (tab->cap && !isNum(k) && !isNil(k)) {
            s = findSlot(tab->slots, tab->cap, k);
            if (!isNil(s->key) && !isNil(s->val)) {
                tabFieldSet(e, tab, s, code);
                return s->val;
            }
        }
        // An absent own field may still resolve through __index, so only a
        // metatable-less table is answered here.
        if (!tab->meta) return tabGet(tab, k);
    }
    Value v;
    if (getTabFast(t, k, &v)) return v;
    return tableIndex(t, k);
}

// The generic halves of the table fusions: GETTAB's lookup and SETTAB's store,
// with their metamethod chains and errors, kept out of the hot handlers.
static Value tabIndexSlow(Value t, Value k) {
    Value v;
    if (!getTabFast(t, k, &v)) v = tableIndex(t, k);
    return v;
}

static void tabSetSlow(Value t, Value k, Value v) {
    if (!setTabFast(t, k, v)) newindex(t, k, v);
}
