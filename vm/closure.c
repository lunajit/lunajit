// lj — closure construction and open-upvalue closing for generated code.

#include <stdlib.h>
#include <string.h>

#include "error.h"
#include "gc.h"
#include "interp.h"
#include "jitruntime.h"
#include "prof.h"

#define PROF_RT(kind) do { if (profEnabled) profRt(kind); } while (0)

Closure *newClosure(Proto *proto) {
    // A closure and its fixed-size upvalue pointer array have the same lifetime,
    // so keep them contiguous.  The header is written before this returns and
    // no allocation happens in between, so only the upvalue array needs
    // clearing: the next allocation (one per captured upvalue) can collect, and
    // the collector traces every entry the proto declares.
    size_t bytes = sizeof(Closure) + (size_t)proto->numUpvals * sizeof(Upval *);
    Closure *cl = gcAlloc(bytes, O_CLO);
    cl->proto = proto;
    cl->upvals = (Upval **)(cl + 1);
    if (proto->numUpvals)
        memset(cl->upvals, 0, (size_t)proto->numUpvals * sizeof(Upval *));
    return cl;
}

// Allocates and initializes an open upvalue over `slot`.  Everything the
// collector traces is stored before the next allocation (`gcAlloc` can only
// collect before the object exists), so no zeroing is needed.
static Upval *newUpval(Value *slot, Upval *next) {
    Upval *upval = gcAlloc(sizeof(Upval), O_UPV);
    upval->slot = slot;
    upval->closed = NIL;
    upval->next = next;
    return upval;
}

// ---------------------------------------------------------------------------
// Open-upvalue lists owned by compiled frames (P0-5)
//
// A whole-function compile keeps its list head in the machine frame at
// `openOff` (src/jit/emit/init.lua) and only generated code can see it.  A
// longjmp out of that frame -- a native it called raised -- skips the epilogue,
// so the closures created there would keep pointing at a dead stack frame once
// pcall reuses it.  jitRtClosure publishes every head it touches; pcall takes a
// serial before the protected call and jitOpenUnwind closes every head
// registered after it.  Heads belonging to frames below the boundary have older
// serials and are left open.  The entry is retired when generated code closes
// the whole list on return or bail.
// ---------------------------------------------------------------------------

typedef struct {
    Upval **head;
    uint64_t serial;
    bool live;
} JitOpenHead;

static JitOpenHead *jitOpens;
static size_t jitOpensCount, jitOpensCap;
static uint64_t jitOpenSerial;
static int jitOpensHooked;

// The registry lives outside the GC heap, so the collector cannot see the
// Upvals it points at; this hook marks them.  A stale head can only be read
// while its frame is alive (it is retired on every close-all), and gcMarkObj
// rejects anything that is not a live heap object anyway.
static void jitMarkOpens(void) {
    for (size_t i = 0; i < jitOpensCount; i++)
        if (jitOpens[i].live && *jitOpens[i].head)
            gcMarkObj(*jitOpens[i].head);
}

static void jitRegisterOpen(Upval **open) {
    // The overwhelmingly common call repeats the current frame's head, which is
    // the most recent live entry.
    for (size_t i = jitOpensCount; i-- > 0;)
        if (jitOpens[i].live && jitOpens[i].head == open) return;
    size_t slot;
    for (slot = 0; slot < jitOpensCount; slot++)
        if (!jitOpens[slot].live) break;
    if (slot == jitOpensCount) {
        if (jitOpensCount == jitOpensCap) {
            size_t cap = jitOpensCap ? jitOpensCap * 2 : 16;
            JitOpenHead *grown = realloc(jitOpens, cap * sizeof *grown);
            if (!grown) fail("out of memory");
            jitOpens = grown;
            jitOpensCap = cap;
        }
        jitOpensCount++;
    }
    jitOpens[slot] = (JitOpenHead){ open, jitOpenSerial++, true };
    if (!jitOpensHooked) {
        jitOpensHooked = 1;
        gcAtMark(jitMarkOpens);
    }
}

static void jitForgetOpen(Upval **open) {
    for (size_t i = jitOpensCount; i-- > 0;)
        if (jitOpens[i].live && jitOpens[i].head == open) jitOpens[i].live = false;
}

void jitOpenForgetList(Upval *open) {
    if (!open) return;
    for (size_t i = jitOpensCount; i-- > 0;)
        if (jitOpens[i].live && *jitOpens[i].head == open) {
            jitOpens[i].live = false;
            return;
        }
}

static void jitCloseList(Upval *upval) {
    while (upval) {
        upval->closed = *upval->slot;
        upval->slot = &upval->closed;
        upval = upval->next;
    }
}

uint64_t jitOpenMark(void) { return jitOpenSerial; }

void jitOpenUnwind(uint64_t mark) {
    for (size_t i = 0; i < jitOpensCount; i++) {
        JitOpenHead *entry = &jitOpens[i];
        if (!entry->live || entry->serial < mark) continue;
        jitCloseList(*entry->head);
        *entry->head = NULL;
        entry->live = false;
    }
}

Value jitRtClosure(Value proto, Closure *parent, Value *slot0, Upval **open) {
    Proto *sub = asObj(proto);
    // Rooted across the allocation: generated code passes the proto in a
    // register, which the collector is not obliged to find.
    gcPushRoot(sub);
    Closure *cl = newClosure(sub);
    gcPopRoot();
    for (int j = 0; j < sub->numUpvals; j++) {
        int16_t d = sub->upvals[j];
        if (d < 0) { cl->upvals[j] = parent->upvals[-d - 1]; continue; }
        // Reuse the open upvalue for this slot, so closures over the same local
        // share it.
        Value *slot = &slot0[-d];
        Upval *upval = *open;
        while (upval && upval->slot != slot) upval = upval->next;
        if (!upval) {
            upval = newUpval(slot, *open);
            *open = upval;
        }
        cl->upvals[j] = upval;
    }
    // The list head lives in the compiled frame and a longjmp out of it loses
    // the only pointer to the Upvals (P0-5).  Publishing the head here lets
    // jitOpenUnwind close them before the machine frame is reused.
    if (open && sub->numUpvals) jitRegisterOpen(open);
    return obj(cl);
}

void jitRtClose(Upval **open, Value *slotA) {
    PROF_RT(RT_CLOSE);
    Upval **link = open;
    while (*link) {
        Upval *upval = *link;
        if (slotA && upval->slot < slotA) { link = &upval->next; continue; }
        upval->closed = *upval->slot;
        upval->slot = &upval->closed;
        *link = upval->next;
    }
    // A NULL boundary is the close-all generated code runs on return and on a
    // bail: the frame is leaving its machine frame, so the head must not stay
    // registered for a later unwind (or a GC of a reused frame).
    if (!slotA) jitForgetOpen(open);
}
