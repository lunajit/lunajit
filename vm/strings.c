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
// ones cost more than everything else the pass did.  Dead entries leave NULL
// holes here and are compacted away by the next drop or rehash.
static Str **internList;
static uint32_t internListLen, internListCap;

static bool internListReserve(void) {
    if (internListLen < internListCap) return true;
    uint32_t cap = internListCap ? internListCap * 2 : 1024;
    Str **nl = realloc(internList, cap * sizeof(Str *));
    if (!nl) return false;
    internList = nl;
    internListCap = cap;
    return true;
}

// Appends an entry whose slot internListReserve already made room for.
static void internListAdd(Str *e) { internList[internListLen++] = e; }

static void freeInternTable(void) {
    free(interned); interned = NULL; internCap = internCount = 0;
    free(internList); internList = NULL; internListLen = internListCap = 0;
}

static void rehashInterned(void);

// The slot an entry with this hash occupies or would occupy.
static inline uint32_t probeEmpty(Str **tbl, uint32_t cap, uint32_t h) {
    uint32_t mask = cap - 1;
    uint32_t j = h & mask;
    while (tbl[j]) j = (j + 1) & mask;
    return j;
}

// Byte equality for the lengths the intern table mostly sees, without the
// memcmp call.  Every concat, every gmatch token, and every field name that is
// re-interned goes through this, and the call into glibc's AVX2 memcmp entry
// (setup plus the PLT jump) cost more than the comparison itself for the 2-16
// byte strings that dominate: `strings` spent 5% of its time in that entry
// point.  Loads are sized to what fits, so no read crosses either buffer's end.
static inline bool bytesEq(const char *a, const char *b, uint32_t len) {
    if (len > 16) return memcmp(a, b, len) == 0;
    uint32_t i = 0;
    if (len >= 8) {
        uint64_t x, y;
        memcpy(&x, a, 8);
        memcpy(&y, b, 8);
        if (x != y) return false;
        i = 8;
    }
    if (len - i >= 4) {
        uint32_t x, y;
        memcpy(&x, a + i, 4);
        memcpy(&y, b + i, 4);
        if (x != y) return false;
        i += 4;
    }
    for (; i < len; i++)
        if (a[i] != b[i]) return false;
    return true;
}

// The interned string equal to s[0..len), or NULL.
static Str *findInterned(Str **tbl, uint32_t cap, uint32_t h, const char *s, uint32_t len) {
    uint32_t mask = cap - 1;
    uint32_t i = h & mask;
    while (tbl[i]) {
        Str *e = tbl[i];
        if (e->hash == h && e->len == len && bytesEq(e->data, s, len)) return e;
        i = (i + 1) & mask;
    }
    return NULL;
}

// Clears the entries of dead strings, compacting the dense list, without
// allocating.  Used when the table keeps its capacity, and when a rebuild
// allocation fails during a collection.
//
// The survivors are re-inserted into a cleared table rather than the dead slots
// merely being set to NULL: findInterned stops at the first NULL, so an entry
// behind a hole would be invisible, newStr would intern a second copy of it and
// equal strings would compare unequal.  Clearing first also drops every hole an
// earlier failed rebuild left behind.
static void dropDeadInPlace(void) {
    if (!internCap) return;
    memset(interned, 0, (size_t)internCap * sizeof *interned);
    uint32_t w = 0;
    for (uint32_t k = 0; k < internListLen; k++) {
        Str *e = internList[k];
        if (!e) continue;
        if (!gcMarked(&e->gc)) {
            internCount--;
            continue;            // drop it from the list
        }
        internList[w++] = e;     // keep, compacting away the holes
    }
    internListLen = w;
    for (uint32_t k = 0; k < w; k++)
        interned[probeEmpty(interned, internCap, internList[k]->hash)] = internList[k];
}

// The intern table does NOT keep every string alive.  It is a weak table: a
// string is reachable only from the values that hold it, and an entry whose
// string nothing reached is dropped before the sweep frees it.  Without this,
// every string ever created stays resident for the life of the process — the
// reason a string-churn workload used ~24x the memory of PUC Lua or the
// reference implementation, all of it dead.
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
        if (internList[k] && gcMarked(&internList[k]->gc)) live++;

    // The mark bit is cleared by the sweep that follows, so read it here and
    // nowhere else.  gcMarkObj sets it for anything marking reached.
    if (live * 2 >= internCap) {
        // Keep the capacity, just clear the garbage.  A table whose entries are
        // all live (the usual case when the collection only just marked a
        // fully-live heap) needs no rewrite at all; dropDeadInPlace has to
        // clear the whole table, which is not something to do per collection.
        if (live != internListLen) dropDeadInPlace();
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
        // sweep is about to free: drop them without allocating.
        if (live != internListLen) dropDeadInPlace();
        return;
    }
    uint32_t n = 0, w = 0;
    for (uint32_t k = 0; k < internListLen; k++) {
        Str *e = internList[k];
        if (!e) continue;
        if (!gcMarked(&e->gc)) { internCount--; continue; }
        tbl[probeEmpty(tbl, cap, e->hash)] = e;
        internList[w++] = e;
        n++;
    }
    internListLen = w;
    free(interned);
    interned = tbl;
    internCap = cap;
    internCount = n;
}

// The intern table's hash.  Only ever compared against itself inside this file
// and against the cached Str.hash from vm/tables.h's key hash, so the algorithm
// is free to change with the process.
//
// It used to be byte-at-a-time FNV-1a, which is ~42 us for a 44 KB string: on
// `table.concat` of 5000 pieces that is 65% of everything `newStr` does, and
// `newStr` was 20% of the phase.  Reading eight bytes per round takes the same
// 44 KB to ~5 us -- an 8x difference measured standalone, and the whole reason
// `strings`' concat phase has a hashing cost worth attacking at all.
//
// The multiply/xorshift rounds are the standard 64-bit mixers (MurmurHash3's
// finalizer for the tail, xxHash's prime for the body), and the length is folded
// in only through the loop structure -- collisions are handled by the memcmp in
// newStr, so this is a distribution concern, not a correctness one.
static uint32_t hashStr(const char *s, uint32_t len) {
    uint32_t h = 2166136261u;
    // Short strings -- every identifier, keyword and field name in a program --
    // keep the byte loop exactly as it was.  It is not the slow part (3.5 ns
    // measured for a five-byte string, against ~44 ns of real work in newStr),
    // and switching them to a block mixer measurably *hurt*: `strings`' build
    // phase went from 220 to 265 us/rep even though the block version executes
    // 2.7% fewer instructions in total.  The counters say why -- branch misses
    // 3.90M -> 6.89M, L1 misses +13% -- so the cost was the intern table's
    // bucket distribution, not the hash's throughput.  A block mixer's low bits
    // are only as good as its finalizer, and FNV's byte-at-a-time diffusion is
    // what the table has always been tuned against.
    if (len < 32) {
        for (uint32_t i = 0; i < len; i++) h = (h ^ (uint8_t)s[i]) * 16777619u;
        return h;
    }
    // Long strings are where hashing cost real time: a 44 KB `table.concat`
    // result took 42 us to FNV byte by byte, which was 65% of everything newStr
    // did for that call.  Eight bytes a round and a 64-bit body takes it to
    // ~5 us.
    uint64_t g = 1469598103934665603ull;
    uint32_t i = 0;
    while (i + 8 <= len) {
        uint64_t k;
        memcpy(&k, s + i, 8);
        k *= 0x9E3779B97F4A7C15ull;
        k ^= k >> 29;
        g ^= k;
        g *= 0xff51afd7ed558ccdull;
        i += 8;
    }
    while (i < len) {
        g ^= (uint8_t)s[i];
        g *= 0x100000001b3ull;
        i++;
    }
    g ^= g >> 33;
    g *= 0xff51afd7ed558ccdull;
    g ^= g >> 29;
    // The low bits of the block hash are what the table indexes with, and they
    // must not correlate with FNV's for the strings that mix lengths.  Fold the
    // two halves together and re-mix so the result is a function of the whole
    // 64-bit state.
    h = (uint32_t)(g ^ (g >> 32));
    h = (h ^ (h >> 16)) * 0x85ebca6bu;
    h = (h ^ (h >> 13)) * 0xc2b2ae35u;
    return (h ^ (h >> 16)) | 1u;
}

// An out-of-memory error that allocates nothing.  newStr is the last place that
// can fail while an error is being raised, so its own allocation failures must
// not go through fail(): fail() interns the message with newStr, and with the
// heap exhausted that recurses through newStr -> fail -> newStr until the C
// stack dies, instead of raising a Lua error.
//
// The message is a Str in static storage.  It lies outside the collector's
// blocks and oversized set, so marking it is rejected without a dereference and
// no sweep ever frees it; Lua sees an ordinary string value (uninterned, so
// equal-content strings do not share it -- acceptable when the heap is gone).
static char oomText[] = "out of memory";
__attribute__((aligned(16)))
static Str oomString = {
    .gc = { .kind = O_STR, .flags = GCF_STATIC },
    .len = sizeof(oomText) - 1,
    .data = oomText,
};

__attribute__((noreturn)) static void strOOM(void) {
    throwValue(obj(&oomString));
}

Value newStr(const char *s, uint32_t len) {
    if (!internCap && !interned) {
        gcAtShutdown(freeInternTable);
        gcAtSweep(sweepInterned);
    }
    uint32_t h = hashStr(s, len);

    if (internCount * 2 >= internCap) {
        uint32_t cap = internCap ? internCap * 2 : 256;
        Str **tbl = calloc(cap, sizeof(Str *));
        if (!tbl) strOOM();
        for (uint32_t i = 0; i < internCap; i++) {
            if (!interned[i]) continue;
            tbl[probeEmpty(tbl, cap, interned[i]->hash)] = interned[i];
        }
        free(interned);
        interned = tbl;
        internCap = cap;
    }

    Str *found = findInterned(interned, internCap, h, s, len);
    if (found) return obj(found);

    // Room for the dense entry before anything is inserted: a failure after the
    // table update would leave a live string out of internList, and a later
    // rehash would drop it from the table without freeing it, so a second copy
    // could be interned.
    if (!internListReserve()) strOOM();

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
    uint32_t i = probeEmpty(interned, internCap, h);

    s2->len = len;
    s2->hash = h;
    if (len >= sizeof(s2->small)) {
        // Long strings malloc; short ones already point at `small`.
        s2->data = malloc(len + 1);
        if (!s2->data) strOOM();
        gcSideAlloc(len + 1);
        gcSideOwnerAdd(s2);
    }
    memcpy(s2->data, s, len);
    s2->data[len] = 0;
    interned[i] = s2;
    internCount++;
    internListAdd(s2);
    return obj(s2);
}

Value str(const char *s) { return newStr(s, (uint32_t)strlen(s)); }

// Interns the message fail() raises when the heap is exhausted, while memory is
// still plentiful, and roots it.  From then on fail("out of memory") finds the
// entry without allocating, which is the only way it can raise a Lua error
// instead of recursing through newStr until the C stack dies.  Called once from
// openLibs; before that (or if this cannot run), newStr's own failures throw
// oomString directly.
static Value oomMessage = NIL;

void strInternOOM(void) {
    if (!isNil(oomMessage)) return;
    oomMessage = newStr(oomText, sizeof(oomText) - 1);
    gcRoot(&oomMessage);
}
