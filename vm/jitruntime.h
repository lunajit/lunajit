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

bool jitOn(void);   // jit.on()/jit.off(), as a live flag

// GETTAB/GETFIELD fast path: a plain table, or the common one-level __index
// chain (instance -> class table).  Returns false to send the caller to index().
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

void jitHot(Closure *cl, int fromLoop);
void jitHotLoop(Closure *cl, int floopPc);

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
