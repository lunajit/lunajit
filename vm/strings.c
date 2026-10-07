#include <stdlib.h>
#include <string.h>

#include "error.h"
#include "gc.h"
#include "strings.h"

// Open-addressing intern table keyed by hash/bytes.
static Str **interned;
static uint32_t internCap, internCount;

// A dense list of the slots the table actually occupies, so the per-collection
// pass does not have to scan internCap slots to find internCount entries.  The
// capacity is sized for the *peak* set of distinct strings ever interned and
// never grows back down by much, so on a churn workload the table sits at 131k
// slots while holding ~20k live strings: scanning the slots to count the live
// ones cost more than everything else the pass did.  Entries removed from the
// table become NULL holes here and are compacted during a rehash.
static Str **internList;
static uint32_t internListLen, internListCap;

static void internListAdd(Str *e) {
    if (internListLen == internListCap) {
        uint32_t cap = internListCap ? internListCap * 2 : 1024;
        Str **nl = realloc(internList, cap * sizeof(Str *));
        if (!nl) fail("out of memory");
        internList = nl;
        internListCap = cap;
    }
    internList[internListLen++] = e;
}

static void freeInternTable(void) {
    free(interned); interned = NULL; internCap = internCount = 0;
    free(internList); internList = NULL; internListLen = internListCap = 0;
}

static void rehashInterned(void);

// The intern table does NOT keep every string alive.  It is a weak table: a
// string is reachable only from the values that hold it, and an entry whose
// string nothing reached is dropped before the sweep frees it.  Without this,
// every string ever created stays resident for the life of the process — the
// reason a string-churn workload used ~24x the memory of PUC Lua or LuaJIT,
// all of it dead.
//
// Until the sweep hook runs, the table still holds entries for dead strings.
// That is safe because marking has already finished, and because a *new*
// string's lookup can only match a live entry: dead ones are removed before
// any allocation can happen again (the sweep hook runs inside the collection).
static void sweepInterned(void) {
    if (internCap == 0) return;
    rehashInterned();
}

// Rebuilds the table from its live entries (those marking reached), which drops
// the dead ones and every tombstone's probe-chain damage at once.  Growing is
// decided by the live count, so a workload that churns through many distinct
// strings no longer ratchets the table up to the high-water mark.
static void rehashInterned(void) {
    uint32_t live = 0;
    for (uint32_t k = 0; k < internListLen; k++)
        if (internList[k] && internList[k]->gcMark) live++;

    // The mark bit is cleared by the sweep that follows, so read it here and
    // nowhere else.  gcMarkObj sets it for anything marking reached.
    if (live * 2 >= internCap) {
        // Keep the capacity, just clear the garbage.
        uint32_t w = 0;
        for (uint32_t k = 0; k < internListLen; k++) {
            Str *e = internList[k];
            if (e && !e->gcMark) {
                uint32_t j = e->hash & (internCap - 1);
                while (interned[j] != e) j = (j + 1) & (internCap - 1);
                interned[j] = NULL;
                internCount--;
                continue;            // drop it from the list
            }
            internList[w++] = e;     // keep, compacting away the holes
        }
        internListLen = w;
        return;
    }

    uint32_t cap = 256;
    while (cap < live * 4 && cap < internCap) cap *= 2;
    if (cap > internCap) cap = internCap;
    if (cap < 256) cap = 256;

    Str **tbl = calloc(cap, sizeof(Str *));
    if (!tbl) {
        // Out of memory during a collection.  The dead entries must still go,
        // or the next allocation would hand out a pointer into a string the
        // sweep is about to free: clear them in place and accept the tombstones.
        uint32_t w = 0;
        for (uint32_t k = 0; k < internListLen; k++) {
            Str *e = internList[k];
            if (e && !e->gcMark) {
                uint32_t j = e->hash & (internCap - 1);
                while (interned[j] != e) j = (j + 1) & (internCap - 1);
                interned[j] = NULL;
                internCount--;
                continue;
            }
            internList[w++] = e;
        }
        internListLen = w;
        return;
    }
    uint32_t n = 0, w = 0;
    for (uint32_t k = 0; k < internListLen; k++) {
        Str *e = internList[k];
        if (!e) continue;
        if (!e->gcMark) { internCount--; continue; }
        uint32_t j = e->hash & (cap - 1);
        while (tbl[j]) j = (j + 1) & (cap - 1);
        tbl[j] = e;
        internList[w++] = e;
        n++;
    }
    internListLen = w;
    free(interned);
    interned = tbl;
    internCap = cap;
    internCount = n;
}

Value newStr(const char *s, uint32_t len) {
    if (!internCap && !interned) {
        gcAtShutdown(freeInternTable);
        gcAtSweep(sweepInterned);
    }
    uint32_t h = 2166136261u;
    for (uint32_t i = 0; i < len; i++) h = (h ^ (uint8_t)s[i]) * 16777619u;

    if (internCount * 2 >= internCap) {
        uint32_t cap = internCap ? internCap * 2 : 256;
        Str **tbl = calloc(cap, sizeof(Str *));
        if (!tbl) fail("out of memory");
        for (uint32_t i = 0; i < internCap; i++) {
            if (!interned[i]) continue;
            uint32_t j = interned[i]->hash & (cap - 1);
            while (tbl[j]) j = (j + 1) & (cap - 1);
            tbl[j] = interned[i];
        }
        free(interned);
        interned = tbl;
        internCap = cap;
    }

    uint32_t i = h & (internCap - 1);
    while (interned[i]) {
        Str *e = interned[i];
        if (e->hash == h && e->len == len && !memcmp(e->data, s, len)) return obj(e);
        i = (i + 1) & (internCap - 1);
    }

    // gcAlloc, not gcAllocZeroed: every field below is written before the next
    // allocation can collect, and the only field the collector follows is
    // `data` — which points into `small` or at a buffer malloc'd below, never
    // at a stale object.  Clearing the whole Str was a measurable memset on a
    // string-heavy loop.
    Str *s2 = gcAlloc(sizeof(Str) + (len < sizeof(s2->small) ? len + 1 : 0), O_STR);
    s2->data = s2->small;   // valid for the collector before anything else runs
    // Re-derive the probe slot: the allocation above can collect, and the
    // sweep hook rebuilds the table when it does, so `i` from the search above
    // may no longer be an empty slot (or may be past a table that shrank).
    i = h & (internCap - 1);
    while (interned[i]) i = (i + 1) & (internCap - 1);

    s2->len = len;
    s2->hash = h;
    if (len < sizeof(s2->small)) {
        // Short strings keep their bytes in the object; long strings malloc.
        s2->data = s2->small;
    } else {
        s2->data = malloc(len + 1);
        if (!s2->data) fail("out of memory");
        gcSideAlloc(len + 1);
    }
    memcpy(s2->data, s, len);
    s2->data[len] = 0;
    interned[i] = s2;
    internCount++;
    internListAdd(s2);
    return obj(s2);
}

Value str(const char *s) { return newStr(s, (uint32_t)strlen(s)); }
