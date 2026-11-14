// lj — the bytecode interpreter: the dispatch loop, and the state it owns.
//
// Every call frame gets a fixed window of REGS registers, so any register byte
// in the bytecode is in bounds by construction.  R[0] holds the globals table.

#pragma once

#include <stddef.h>

#include "gc.h"
#include "meta.h"
#include "tables.h"
#include "value.h"

typedef struct CType CType;

extern Value stack[STACK];
extern size_t stackTop;      // first free register slot
extern Value globals;        // the globals table
// Bumped whenever the globals table's contents or its metatable can change.
// A cached lookup into it (TYPEEQ's `_G.type`) then needs one compare to
// validate, instead of a field-cache probe per comparison.
extern uint32_t globalsVersion;
extern Value compilerFn;     // the embedded compiler's compile(), or NIL

// Runs the embedded compiler bundle, once, on demand.
void loadCompilerBundle(void);

// Non-zero while the compiler runs: call-depth headroom grows, so compiling
// from deep inside a program is not a spurious stack overflow.
extern int compiling;

// The open-upvalue list of every live frame, one per frame slot, indexed by the
// frame's offset in stack[]/REGS.  A frame's open Upvals are reachable from
// nothing else, so interpMarkRoots walks the whole array.
#define MAXFRAMES (STACK / REGS)
extern Upval *openLists[MAXFRAMES];

// Closes every open upvalue belonging to a frame at or above `stackOffset`,
// including the lists suspended in inline-call states, and clears those
// publication cells.  pcall uses it before restoring stackTop after an error:
// the abandoned frames' slots are about to stop being marked (P0-5), so an
// upvalue left pointing into them would dangle.  Called with the stackTop the
// protected call started from, so frames below it keep their open lists.
void closeUpvalsFrom(size_t stackOffset);

// Executes `fn` with `nargs` arguments at `args`, writing at most `nres`
// results into `ret` (nres < 0 means "all of them") and returning how many
// results there were.
int call(Value fn, Value *args, int nargs, Value *ret, int nres);

int run(Closure *cl, Value *args, int nargs, Value *ret, int nres);

// GETTAB/GETFIELD fast path: a plain table, or the common one-level __index
// chain (instance -> class table).  Returns false to send the caller to
// tableIndex().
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
                gcSet(&table->gc, &table->arr[ai - 1], v);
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
            gcSet(&table->gc, &table->arr[ai - 1], v);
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
        if (isNil(slot->key)) { gcSet(&table->gc, &slot->key, key); table->n++; }
        gcSet(&table->gc, &slot->val, v);
        return true;
    }
    if (!isNil(tabGet(table, k))) { tabSet(table, k, v); return true; }
    return false;
}
