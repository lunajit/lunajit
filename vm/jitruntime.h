// lj — the JIT runtime: what generated code calls back into.

#pragma once

#include "gc.h"
#include "interp.h"
#include "meta.h"
#include "tables.h"
#include "value.h"

// The calling convention of generated machine code: rdi = argument Values,
// esi = nargs, rdx = result Value slot, rcx = the const Values, r8 = the closure
// the code was compiled from (GETUPV/SETUPV/CLOSURE read it), r9 = nres.  It
// returns the number of results written, or -1 to bail out.
typedef int (*JitFn)(Value *args, int nargs, Value *ret, const void *consts,
                     void *cl, long nres);

// A function that keeps bailing is blacklisted and stays in the interpreter.
#define JIT_MAX_BAILS 16

// jitTryRun's failures.  A machine-code result is a count, so it is never
// negative: -1 means nothing ran, -2 that the code ran and bailed.
#define JIT_SKIP (-1)
#define JIT_BAIL (-2)

// The live jit.on()/jit.off() flag.  jithot.c owns the definition; the
// header-inline call path reads it directly, as the runtime always has.
extern int jitEnabled;

bool jitOn(void);   // jit.on()/jit.off(), as a live flag

// Runs `fn`'s compiled code when its proto has any and the JIT is willing.
// Returns the code's result count, JIT_BAIL when it ran and bailed, or JIT_SKIP
// when there was nothing to run (no code, the JIT is off, or the slot is spent).
// `*outJit` receives the Jit whenever the closure has compiled code, so the
// caller can charge a bail to its budget.  The caller owns the fallback.
#if defined(__clang__)
__attribute__((no_sanitize("function")))
#endif
static inline int jitTryRun(Value fn, Value *args, int nargs, Value *ret,
                            long nres, Jit **outJit) {
    Closure *cl = asObj(fn);
    Value jitValue = cl->proto->jit;
    if (!isKind(jitValue, O_CD)) return JIT_SKIP;
    Jit *jit = (Jit *)((CData *)asObj(jitValue))->data;
    *outJit = jit;
    if (!jitEnabled || jit->bails > JIT_MAX_BAILS) return JIT_SKIP;
    jit->calls++;
    // The machine code is shared by every closure of the proto, so it reads
    // upvalues through the closure that was actually called.
    int got = ((JitFn)jit->code)(args, nargs, ret, jit->consts, cl, nres);
    return got >= 0 ? got : JIT_BAIL;
}

// GETTAB/GETFIELD fast path: a plain table, or the common one-level __index
// chain (instance -> class table).  Returns false to send the caller to tableIndex().
static inline bool getTabFast(Value t, Value k, Value *out) {
    if (!isKind(t, O_TAB)) return false;
    Table *table = asObj(t);
    Value v = tabGet(table, k);
    if (!isNil(v)) { *out = v; return true; }
    if (!table->meta) { *out = NIL; return true; }
    Value handler = tabGet(table->meta, mmName[MM_INDEX]);
    if (isKind(handler, O_TAB)) {
        Table *indexTable = asObj(handler);
        v = tabGet(indexTable, k);
        if (!isNil(v) || !indexTable->meta) { *out = v; return true; }
    }
    return false;
}

// GETTAB on a byte-pointer cdata: p[key] for a non-negative integer key.
bool getByteCdata(Value t, Value k, Value *out);

// SETTAB/SETFIELD fast path: a raw write when the slot already holds a value or
// no metatable could route the store through __newindex.  Returns false to send
// the caller to newindex().  always_inline: the dispatch loop's SETTAB/SETFIELD
// cases are its hottest stores, and gcc -O2 otherwise emits this as a call.
#if defined(__GNUC__)
__attribute__((always_inline))
#endif
static inline bool setTabFast(Value t, Value k, Value v) {
    if (!isKind(t, O_TAB)) return false;
    Table *table = asObj(t);
    // tabSet enforces the flags; existing keys stay writable on a sealed table.
    if (table->flags & (TB_FROZEN | TB_SEALED)) { tabSet(table, k, v); return true; }
    if (isNil(k) || (isNum(k) && asNum(k) != asNum(k))) { tabSet(table, k, v); return true; }
    uint32_t ai;
    if (arrayKey(k, &ai)) {
        if (ai <= table->alen) {
            if (!table->meta || !isNil(table->arr[ai - 1])) {
                gcSet(&table->arr[ai - 1], v);
                return true;
            }
            // A nil slot behind a metatable: the key is absent, so __newindex
            // decides (unless the key lives in the hash part).
            if (!isNil(tabGet(table, k))) { tabSet(table, k, v); return true; }
            return false;
        }
        // A plain append with room in the array part needs no tabSet call:
        // extend the border exactly like tabSet's append path.
        if (!table->meta && ai == table->alen + 1 && !isNil(v) && ai <= table->acap) {
            gcSet(&table->arr[ai - 1], v);
            table->alen = ai;
            return true;
        }
        if (!table->meta || !isNil(tabGet(table, k))) { tabSet(table, k, v); return true; }
        return false;
    }
    if (!table->meta) {
        // A hash-part write to the globals table can rebind a global, so it
        // invalidates the TYPEEQ cache.  Array-part writes cannot (the cache's
        // key is a field name), which is why the check lives here and not
        // above: it must cost the array-heavy store paths nothing.
        if (t == globals) globalsVersion++;
        Value key = normKey(k);
        if (table->n >= (table->cap + 1) / 2) { tabSet(table, k, v); return true; }
        Slot *slot = findSlot(table->slots, table->cap, key);
        if (isNil(slot->key)) { gcSet(&slot->key, key); table->n++; }
        gcSet(&slot->val, v);
        return true;
    }
    if (!isNil(tabGet(table, k))) { tabSet(table, k, v); return true; }
    return false;
}

// Runs `jit`'s machine code for the calling closure `cl` (NULL: the fallback)
// and returns its raw result: a result count, a region continuation pc, or <0
// for a bail.  When the JIT is off or the bail limit is spent, -1 is returned
// without running the code.
int jitRunCode(Jit *jit, Closure *cl, Value *args, int nargs, Value *ret, int nres);

// Runs `j`'s machine code for the calling closure `cl`, which is NULL when the
// jit cdata itself was called directly.
int callJit(CData *j, Closure *cl, Value *args, int nargs, Value *ret, int nres);

// Counts one call or loop back-edge of a closure that has no compiled code yet
// and reports whether its proto has now crossed the hot threshold.
int jitTick(Closure *cl);

// The hot triggers hand the region/function compiler a read-only view of the
// live frame: `regs` is an array of live Values and `nregs` its length, or
// NULL when nothing is fed (LJ_NOREGFEEDBACK=1, or a direct Lua-side call).
// For a loop trigger `regs` is the interpreter's register base, so index i is
// VM register i (R[0] is the globals slot, 1.. the Lua registers).  For a
// whole-function trigger from a call, `regs` points at the call's argument
// vector, so index i is argument i + 1; `fromLoop` selects the loop-fallback
// form, where it is a register base like jitHotLoop's.
void jitHot(Closure *cl, int fromLoop, Value *regs, int nregs);
void jitHotLoop(Closure *cl, int floopPc, Value *regs, int nregs);

// Allocates the closure and its upvalue-pointer array as one GC object.  The
// `upvals` field stays a pointer to keep the JIT's reflected layout.
Closure *newClosure(Proto *proto);

Value jitRtGettab(Value t, Value k);
void jitRtSettab(Value t, Value k, Value v);
Value jitRtNewtab(int arraySize, int hashSize);
Value jitRtConcat(Value x, Value y);
Value jitRtGlobals(void);
Value jitRtLen(Value x);
double jitRtPow(double x, double y);
int jitRtCall(Value fn, const Value *argA, int nargs, Value *slotA, int want, int maxout);
int jitRtVararg(Value *slotA, const Value *va, int nva);
Value jitRtVarargPack(const Value *va, int nva);
void jitRtSetlist(Value t, Value idx, const Value *slotB, int count);
Value jitRtSetlistK(Value t, const Value *src, int count);
Value jitRtClosure(Value proto, Closure *parent, Value *slot0, Upval **open);
Value jitRtNewrec(Value fn, const Value *vals, int n, const Value *names);
void jitRtClose(Upval **open, Value *slotA);
Value jitRtPtrbox(void *p);
Value jitRtStrbox(const char *p);
// Exact F_I64/F_U64 returns for inlined foreign calls: the raw payload becomes
// a builtin i64/u64 cdata, never a double.
Value jitRtBoxI64(uint64_t bits);
Value jitRtBoxU64(uint64_t bits);
// A pointer field/element read keeps its refined pointee type, unlike the
// generic F_PTR return box (jitRtPtrbox).
Value jitRtPtrBoxOf(const CType *ct, void *p);
