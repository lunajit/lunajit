// lj — the garbage collector.  Generational non-moving mark/sweep: 64 KiB
// pages, one size class each, plus an address-sorted large-object array.
// mark == gcEpoch is old/marked, 0 is young; a major flips 1<->2 and queues all
// pages, a minor marks roots plus the remembered set and queues young pages.
// Sweep is lazy per page.  The C stack is scanned conservatively (registers via
// setjmp); interpMarkRoots() supplies the interpreter's precise roots.
// The API in gc.h is stable for the phase 2/4 cutovers.
#include <setjmp.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>
#include "lj.h"

// The pooled scratch depth pcall/finalizer recovery checkpoints (vm/func.c).
size_t ljScratchDepth(void);
void ljScratchRestore(size_t depth);
#define NCLASS 12
#define PAGE_SHIFT 16
#define PAGE_BYTES ((size_t)1 << PAGE_SHIFT)
#define PAGE_BITS 512u
#define SLOT_OFF (((sizeof(Page) + PAGE_BITS + 15) & ~(size_t)15))
#define SLOT_BASE(p) ((uint8_t *)(p) + SLOT_OFF)
#define SLOT_BITS(p) ((uint64_t *)((uint8_t *)(p) + sizeof(Page)))
#define FOR_PAGES(p) for (size_t pi_ = 0; pageTab && pi_ <= pageMask; pi_++) \
                         if (((p) = pageTab[pi_]))
#define FOR_SLOTS(p, i, body) do { \
    uint64_t *bw_ = SLOT_BITS(p); \
    for (uint32_t w_ = 0; w_ < (uint32_t)(((p)->nslots + 63) >> 6); w_++) { \
        uint64_t m_ = bw_[w_]; \
        while (m_) { uint32_t bi_ = (uint32_t)__builtin_ctzll(m_); m_ &= m_ - 1; \
            uint32_t i = (w_ << 6) + bi_; \
            if (i >= (p)->nslots) break; \
            body \
        } \
    } \
} while (0)
static const uint16_t classSize[NCLASS] = { 16, 32, 48, 64, 80, 96, 112, 128, 160, 192, 224, 256 };
static const uint8_t classOf16[17] = { 0, 0, 1, 2, 3, 4, 5, 6, 7, 8, 8, 9, 9, 10, 10, 11, 11 };
typedef struct Page {
    uint8_t cls, young, queued, hasSide, majorSweep, pad2[3]; uint32_t nslots, nfree;
    uint16_t slot, freeIdx, nmarked;
    struct Page *nextSweep, *nextFree;
} Page;
typedef struct { GCHead *o; size_t size; } Large;
static Page **pageTab;
static size_t pageMask, pageCount;
static Page *sweepHead[NCLASS], *curPage[NCLASS], *freePages[NCLASS];
static Large *large;
static size_t largeCount, largeCap;
uint8_t gcEpoch = 1;
size_t gcDebt, gcSideBytes;
static size_t liveBytes, liveEstimate, liveAfterMajor;
static void *stackBottom;
static bool collecting;
#ifndef LJ_GC_STRESS
static size_t allocThreshold = (size_t)8 << 20;
#endif
static inline bool bitTest(Page *p, uint32_t i) { return (SLOT_BITS(p)[i >> 6] >> (i & 63)) & 1; }
static inline void bitSet(Page *p, uint32_t i) { SLOT_BITS(p)[i >> 6] |= (uint64_t)1 << (i & 63); }
static GCHead *largeFind(uintptr_t a, size_t *size) {
    size_t lo = 0, hi = largeCount;
    while (lo < hi) { size_t mid = (lo + hi) / 2;
        if ((uintptr_t)large[mid].o <= a) lo = mid + 1; else hi = mid; }
    if (!lo) return NULL;
    Large *l = &large[lo - 1];
    if (a - (uintptr_t)l->o >= l->size) return NULL;
    if (size) *size = l->size;
    return l->o;
}
static Page *pageFind(uintptr_t a) {
    if (!pageTab) return NULL;
    uintptr_t key = a >> PAGE_SHIFT;
    size_t i = (key * 2654435761u) & pageMask;
    while (pageTab[i] && ((uintptr_t)pageTab[i] >> PAGE_SHIFT) != key) i = (i + 1) & pageMask;
    return pageTab[i];
}
static GCHead *canonical(uintptr_t a, size_t *size) {
    Page *p = pageFind(a);
    if (p) {
        uint8_t *base = SLOT_BASE(p);
        if (a < (uintptr_t)base) return NULL;
        uint32_t i = (uint32_t)((a - (uintptr_t)base) / p->slot);
        if (i >= p->nslots || !bitTest(p, i)) return NULL;
        if (size) *size = p->slot;
        return (GCHead *)(base + (size_t)i * p->slot);
    }
    return largeFind(a, size);
}
static void pageTabGrow(void) {
    size_t cap = pageMask ? (pageMask + 1) * 2 : 256;
    Page **tab = calloc(cap, sizeof *tab);
    if (!tab) fail("out of memory");
    for (size_t i = 0; pageTab && i <= pageMask; i++) {
        Page *p = pageTab[i];
        if (!p) continue;
        size_t j = (((uintptr_t)p >> PAGE_SHIFT) * 2654435761u) & (cap - 1);
        while (tab[j]) j = (j + 1) & (cap - 1);
        tab[j] = p;
    }
    free(pageTab); pageTab = tab; pageMask = cap - 1;
}
static void pageRegister(Page *p) {
    if ((pageCount + 1) * 4 >= (pageMask + 1) * 3) pageTabGrow();
    size_t i = (((uintptr_t)p >> PAGE_SHIFT) * 2654435761u) & pageMask;
    while (pageTab[i]) i = (i + 1) & pageMask;
    pageTab[i] = p; pageCount++;
}
static Page *newPage(int cls) {
    Page *p = aligned_alloc(PAGE_BYTES, PAGE_BYTES);
    if (!p) fail("out of memory");
    memset(p, 0, sizeof *p);
    p->cls = (uint8_t)cls; p->slot = classSize[cls]; p->young = 1;
    p->nslots = (uint32_t)((PAGE_BYTES - SLOT_OFF) / p->slot);
    if (!p->nslots) fail("out of memory");
    memset(SLOT_BITS(p), 0, PAGE_BITS);
    uint8_t *base = SLOT_BASE(p);
    for (uint32_t i = p->nslots; i-- > 0;) {
        GCHead *o = (GCHead *)(base + (size_t)i * p->slot);
        o->kind = O_FREE; o->aux = i + 1 < p->nslots ? i + 2 : 0;
    }
    p->freeIdx = 0; p->nfree = p->nslots;
    pageRegister(p);
    return p;
}
static void largeInsert(GCHead *o, size_t size) {
    if (largeCount == largeCap) {
        size_t cap = largeCap ? largeCap * 2 : 32;
        Large *grown = realloc(large, cap * sizeof *grown);
        if (!grown) free(o), fail("out of memory");
        large = grown; largeCap = cap;
    }
    size_t lo = 0, hi = largeCount;
    while (lo < hi) {
        size_t mid = (lo + hi) / 2;
        if ((uintptr_t)large[mid].o < (uintptr_t)o) lo = mid + 1; else hi = mid;
    }
    memmove(&large[lo + 1], &large[lo], (largeCount - lo) * sizeof *large);
    large[lo] = (Large){ o, size };
    largeCount++;
}
void gcSideOwnerAdd(void *obj) {
    Page *p = pageFind((uintptr_t)obj);
    if (p) p->hasSide = 1;
}
static void releaseFields(GCHead *o) {
    switch (o->kind) {
    case O_TAB: {
        Table *t = (Table *)o;
        if (t->arr) { gcSideFree((size_t)t->acap * sizeof(Value)); free(t->arr); }
        if (t->node) { gcSideFree((size_t)(t->hmask + 1) * sizeof(Node)); free(t->node); }
        break;
    }
    case O_STR: break;   // inline bytes are part of the slot
    case O_PRO: {
        Proto *p = (Proto *)o;
        free(p->uvdesc); free(p->k); free(p->code); free(p->hint);
        free(p->lines); free(p->cols); free(p->cfb);
        break;
    }
    case O_CT: free(((CType *)o)->fields); free(((CType *)o)->sig); break;
    default: break;   // inline payloads: O_CLO, O_NAT, O_UPV, O_FFN, O_CD, O_CDV
    }
}
static void pageSweep(Page *p) {
    uint8_t *base = SLOT_BASE(p);
    uint64_t *bits = SLOT_BITS(p);
    if (p->majorSweep && !p->nmarked && !p->hasSide) {
        // A major queue member with no live object and no side buffer.
        liveBytes -= (size_t)(p->nslots - p->nfree) * p->slot;
        for (uint32_t i = p->nslots; i-- > 0;) {
            GCHead *o = (GCHead *)(base + (size_t)i * p->slot);
            o->kind = O_FREE; o->aux = i + 1 < p->nslots ? i + 2 : 0;
        }
        memset(bits, 0, PAGE_BITS);
        p->freeIdx = 0; p->nfree = p->nslots;
        p->young = p->queued = p->majorSweep = 0;
        p->nextFree = freePages[p->cls]; freePages[p->cls] = p;
        return;
    }
    for (uint32_t w = 0; w < (uint32_t)((p->nslots + 63) >> 6); w++) {
        uint64_t live = 0, m = bits[w];
        if (!m) continue;
        uint32_t first = w << 6;
        do {
            uint32_t b = (uint32_t)__builtin_ctzll(m);
            m &= m - 1;
            uint32_t i = first + b;
            if (i >= p->nslots) break;
            GCHead *o = (GCHead *)(base + (size_t)i * p->slot);
            if (o->mark == gcEpoch) { live |= (uint64_t)1 << b; continue; }
            uint8_t k = o->kind;
            if (k == O_PRO || k == O_CT ||
                (k == O_TAB && (((Table *)o)->arr || ((Table *)o)->node)))
                releaseFields(o);
            liveBytes -= p->slot;
            o->kind = O_FREE; o->mark = o->flags = 0;
            o->aux = p->freeIdx == 0xFFFF ? 0 : p->freeIdx + 1;
            p->freeIdx = (uint16_t)i; p->nfree++;
        } while (m);
        bits[w] = live;
    }
    p->young = 0; p->queued = 0; p->majorSweep = 0;
    if (p->nfree == p->nslots) p->hasSide = 0;
    if (p->nfree) { p->nextFree = freePages[p->cls]; freePages[p->cls] = p; }
}
static void sweepAll(void) {
    for (int c = 0; c < NCLASS; c++) {
        Page *p = sweepHead[c]; sweepHead[c] = NULL;
        while (p) {
            Page *next = p->nextSweep;
            p->nextSweep = NULL;
            pageSweep(p); p = next;
        }
    }
}
static Page *pageFreeFor(int cls) {
    for (;;) {
        Page *p = curPage[cls];
        if (p && p->nfree) return p;
        while ((p = freePages[cls]) != NULL) {
            freePages[cls] = p->nextFree; p->nextFree = NULL;
            if (!p->queued && p->nfree) { curPage[cls] = p; p->young = 1; return p; }
        }
        p = sweepHead[cls];
        if (p) { sweepHead[cls] = p->nextSweep; p->nextSweep = NULL; pageSweep(p); continue; }
        p = newPage(cls); curPage[cls] = p; return p;
    }
}
static inline GCHead *slotAlloc(int cls) {
    Page *p = curPage[cls];
    if (!p || !p->nfree) p = pageFreeFor(cls);
    uint32_t i = p->freeIdx;
    GCHead *o = (GCHead *)(SLOT_BASE(p) + (size_t)i * p->slot);
    p->freeIdx = o->aux ? (uint16_t)(o->aux - 1) : 0xFFFF;
    p->nfree--; bitSet(p, i);
    return o;
}
static GCHead **remembered; static size_t rememberCount, rememberCap; static bool rememberOverflow; static GCHead **finList; static size_t finCount, finCap;
void gcBarrier(GCHead *parent, Value child) {
    if (!parent || parent->mark != gcEpoch || !isObj(child)) return;
    GCHead *o = asObj(child);
    if ((o->flags & GCF_STATIC) || o->mark == gcEpoch || (parent->flags & GCF_REMEMBERED)) return;
    parent->flags |= GCF_REMEMBERED;
    if (rememberCount == rememberCap) {
        size_t cap = rememberCap ? rememberCap * 2 : 64;
        GCHead **grown = realloc(remembered, cap * sizeof *grown);
        if (!grown) { rememberOverflow = true; return; }
        remembered = grown; rememberCap = cap;
    }
    remembered[rememberCount++] = parent;
}
void gcFinalizerArm(CData *c, bool armed) {
    GCHead *o = &c->gc;
    if (armed) {
        if (o->flags & GCF_FINLIST) return;
        if (finCount == finCap) {
            size_t cap = finCap ? finCap * 2 : 16;
            GCHead **grown = realloc(finList, cap * sizeof *grown);
            if (!grown) fail("out of memory");
            finList = grown; finCap = cap;
        }
        o->flags |= GCF_FINLIST; finList[finCount++] = o;
    } else if (o->flags & GCF_FINLIST) {
        for (size_t i = 0; i < finCount; i++) if (finList[i] == o) { finList[i] = finList[--finCount]; break; }
        o->flags &= ~GCF_FINLIST;
    }
}
#define GRAY_INLINE 1024
static GCHead *grayInline[GRAY_INLINE];
static GCHead **gray = grayInline;
static size_t grayLen, grayCap = GRAY_INLINE;
static bool grayOverflow;
static size_t markCount, markedBytes;
static bool grayPush(GCHead *o) {
    if (grayLen < grayCap) { gray[grayLen++] = o; return true; }
    size_t cap = grayCap * 2;
    GCHead **grown = realloc(gray == grayInline ? NULL : gray, cap * sizeof *grown);
    if (!grown) return false;
    if (gray == grayInline) memcpy(grown, grayInline, grayLen * sizeof *grown);
    gray = grown; grayCap = cap; gray[grayLen++] = o;
    return true;
}
void gcMarkObj(void *p) {
    if (!p) return;
    GCHead *o = p;
    if ((o->flags & GCF_STATIC) || o->kind == O_FREE || o->mark == gcEpoch) return;
    size_t size;
    if (o->flags & GCF_LARGE) size = o->aux;
    else {
        Page *pg = (Page *)((uintptr_t)o & ~(PAGE_BYTES - 1));
        size = pg->slot; pg->nmarked++;
    }
    o->mark = gcEpoch; o->flags &= ~GCF_REMEMBERED;
    markCount++; markedBytes += size;
    if (!grayPush(o)) grayOverflow = true;
}
void gcMarkValue(Value v) { if (isObj(v)) gcMarkObj(asObj(v)); }
static void markChildren(GCHead *o) {
    switch (o->kind) {
    case O_STR: case O_NAT: case O_FFN: break;
    case O_TAB: {
        Table *t = (Table *)o;
        if (t->meta) gcMarkObj(t->meta);
        for (uint32_t i = 0; i < t->asize; i++) gcMarkValue(t->arr[i]);
        for (uint32_t i = 0; t->node && i <= t->hmask; i++) {
            gcMarkValue(t->node[i].key); gcMarkValue(t->node[i].val);
        }
        break;
    }
    case O_CLO: {
        Closure *cl = (Closure *)o;
        if (!cl->p) break;
        gcMarkObj(cl->p);
        for (uint32_t i = 0; i < cl->p->nupvals; i++) gcMarkObj(cl->uv[i]);
        break;
    }
    case O_PRO: {
        Proto *p = (Proto *)o;
        if (p->name) gcMarkObj(p->name);
        for (uint32_t i = 0; i <= p->nk; i++) gcMarkValue(p->k[i]);
        if (p->cfb) for (uint32_t i = 0; i < p->ncallsites; i++) gcMarkValue(p->cfb[i]);
        break;
    }
    case O_UPV: {
        Upval *u = (Upval *)o;
        if (u->v == &u->closed) gcMarkValue(u->closed);
        if (u->next) gcMarkObj(u->next);
        break;
    }
    case O_CT: {
        CType *ct = (CType *)o;
        if (ct->base) gcMarkObj((void *)ct->base);
        for (int i = 0; ct->fields && i < ct->nfields; i++) {
            gcMarkObj(ct->fields[i].name); gcMarkObj((void *)ct->fields[i].type);
        }
        break;
    }
    case O_CD: gcMarkObj((void *)((CData *)o)->ct); gcMarkValue(((CData *)o)->fin); break;
    case O_CDV: gcMarkObj((void *)((CDataRef *)o)->ct); gcMarkValue(((CDataRef *)o)->owner); break;
    default: break;
    }
}
static void markFallback(void) {
    for (;;) {
        size_t before = markCount;
        Page *p;
        FOR_PAGES(p) {
            uint8_t *base = SLOT_BASE(p);
            FOR_SLOTS(p, i, {
                GCHead *o = (GCHead *)(base + (size_t)i * p->slot);
                if (o->mark == gcEpoch) {
                    markChildren(o);
                    while (grayLen) markChildren(gray[--grayLen]);
                }
            });
        }
        for (size_t i = 0; i < largeCount; i++) {
            if (large[i].o->mark != gcEpoch) continue;
            markChildren(large[i].o);
            while (grayLen) markChildren(gray[--grayLen]);
        }
        if (markCount == before) { grayOverflow = false; return; }
    }
}
#if defined(__clang__) || defined(__GNUC__)
__attribute__((no_sanitize("address")))
#endif
static void markCStack(void) {
    jmp_buf jb; memset(&jb, 0, sizeof jb); setjmp(jb);
    uintptr_t top = (uintptr_t)&jb & ~(sizeof(void *) - 1);
    for (uintptr_t p = top; p < (uintptr_t)stackBottom; p += sizeof(void *)) {
        uintptr_t w = *(uintptr_t *)p;
        if (isObj((Value)w)) w = (uintptr_t)asObj((Value)w);
        size_t size = 0; GCHead *o = canonical(w, &size);
        if (o && o->kind != O_FREE && o->mark != gcEpoch) {
            o->mark = gcEpoch; o->flags &= ~GCF_REMEMBERED;
            if (!(o->flags & GCF_LARGE)) ((Page *)((uintptr_t)o & ~(PAGE_BYTES - 1)))->nmarked++;
            markCount++; markedBytes += size;
            if (!grayPush(o)) grayOverflow = true;
        }
    }
}
#define MAX_ROOTS 64
static Value *roots[MAX_ROOTS];
static int rootCount;
void gcRoot(Value *slot) {
    if (rootCount == MAX_ROOTS) fail("gc: too many roots");
    roots[rootCount++] = slot;
}
static void (*markHooks[16])(void); static int markHookCount;
static void (*sweepHooks[8])(void); static int sweepHookCount;
static void (*shutdownFns[16])(void); static int shutdownFnCount;
void gcAtMark(void (*fn)(void)) { if (markHookCount == 16) fail("gc: too many mark hooks"); markHooks[markHookCount++] = fn; }
void gcAtSweep(void (*fn)(void)) { if (sweepHookCount == 8) fail("gc: too many sweep hooks"); sweepHooks[sweepHookCount++] = fn; }
void gcAtShutdown(void (*fn)(void)) { if (shutdownFnCount == 16) fail("gc: too many shutdown hooks"); shutdownFns[shutdownFnCount++] = fn; }

// Loader/boot temporary roots: objects under construction that a precise root
// slot does not name yet.  The conservative stack scan cannot see a value that
// lives only in a malloc'd parse tree, so the loader brackets those phases.
static GCHead **tempRoots; static size_t tempCount, tempCap;
void gcPushRoot(void *obj) {
    if (tempCount == tempCap) {
        size_t cap = tempCap ? tempCap * 2 : 64;
        GCHead **grown = realloc(tempRoots, cap * sizeof *grown);
        if (!grown) fail("out of memory");
        tempRoots = grown; tempCap = cap;
    }
    tempRoots[tempCount++] = obj;
}
void gcPopRoot(void) { if (tempCount) tempCount--; }
size_t gcRootDepth(void) { return tempCount; }
void gcRootSetDepth(size_t depth) { if (depth < tempCount) tempCount = depth; }
typedef struct FinNode { Value fin, target; struct FinNode *next; } FinNode;
static FinNode *finQueue;
static bool queueFinalizer(GCHead *o) {
    FinNode *node = malloc(sizeof *node);
    if (!node) return false;
    node->fin = ((CData *)o)->fin;
    ((CData *)o)->fin = NIL;
    node->target = obj(o); node->next = finQueue; finQueue = node;
    return true;
}
static bool finalizerVisit(GCHead *o) {
    if (o->kind != O_CD || isNil(((CData *)o)->fin)) return false;
    if (o->mark == gcEpoch) return true;
    Value fin = ((CData *)o)->fin;
    gcMarkObj(o);
    if (queueFinalizer(o)) { gcMarkValue(fin); return false; }
    return true;
}
static void resurrectFinalizers(void) {
    size_t w = 0;
    for (size_t i = 0; i < finCount; i++) {
        GCHead *o = finList[i];
        if (finalizerVisit(o)) finList[w++] = o;
        else o->flags &= ~GCF_FINLIST;
    }
    finCount = w;
    while (grayLen) markChildren(gray[--grayLen]);
}
void gcDrainFinalizers(void) {
    static bool draining;
    if (draining) return;
    draining = true;
    while (finQueue) {
        FinNode *node = finQueue;
        Value arg = node->target, r = NIL;
        jmp_buf jb, *prev = G.errJmp;
        Value *savedTop = G.top;
        int savedFrames = G.nframes;
        int savedDepth = G.callDepth;
        size_t savedScratch = ljScratchDepth();
        G.errJmp = &jb;
        if (!setjmp(jb)) call(node->fin, &arg, 1, &r, 0);
        else {
            G.errJmp = prev;
            closeUpvals(savedTop);
            G.top = savedTop;
            G.nframes = savedFrames;
            G.frame = savedFrames ? &G.frames[savedFrames - 1] : NULL;
            G.callDepth = savedDepth;
            ljScratchRestore(savedScratch);
            G.errValue = NIL;
        }
        G.errJmp = prev;
        FinNode **link = &finQueue;
        while (*link != node) link = &(*link)->next;
        *link = node->next; free(node);
    }
    draining = false;
}
#ifndef LJ_GC_STRESS
static size_t minorLimit(void) {
    size_t limit = liveEstimate / 4;
    return limit < ((size_t)8 << 20) ? ((size_t)8 << 20) : limit;
}
#endif
static void collect(bool forceMajor) {
    if (!stackBottom || collecting) return;
    collecting = true;
    sweepAll();   // pending pages belong to the previous epoch
    { Page *p; FOR_PAGES(p) p->nmarked = 0; }
    bool major = forceMajor || rememberOverflow ||
                 liveEstimate + gcSideBytes > 2 * liveAfterMajor;
    if (major) gcEpoch ^= 3;
    grayLen = 0; grayOverflow = false; markCount = markedBytes = 0;
    for (int i = 0; i < rootCount; i++) gcMarkValue(*roots[i]);
    for (size_t i = 0; i < tempCount; i++) gcMarkObj(tempRoots[i]);
    for (FinNode *node = finQueue; node; node = node->next)
        gcMarkValue(node->fin), gcMarkValue(node->target);
    for (int i = 0; i < markHookCount; i++) markHooks[i]();
    interpMarkRoots();
    markCStack();
    if (!major) for (size_t i = 0; i < rememberCount; i++) markChildren(remembered[i]);
    while (grayLen) markChildren(gray[--grayLen]);
    if (grayOverflow) markFallback();
    if (finCount) resurrectFinalizers();
    for (int i = 0; i < sweepHookCount; i++) sweepHooks[i]();
    size_t keep = 0;
    for (size_t i = 0; i < largeCount; i++) {
        Large *l = &large[i];
        if (l->o->mark == gcEpoch) { large[keep++] = *l; continue; }
        liveBytes -= l->size; releaseFields(l->o); free(l->o);
    }
    largeCount = keep;
    if (major) {
        liveAfterMajor = liveEstimate = markedBytes + gcSideBytes;
        rememberOverflow = false;
    } else {
        liveEstimate += markedBytes;   // old objects are not swept by a minor
        for (size_t i = 0; i < rememberCount; i++) remembered[i]->flags &= ~GCF_REMEMBERED;
    }
    rememberCount = 0;
    Page *p;
    FOR_PAGES(p) {
        if (!major && !p->young) continue;
        p->queued = 1; p->majorSweep = major;
        p->nextSweep = sweepHead[p->cls]; sweepHead[p->cls] = p;
        if (curPage[p->cls] == p) curPage[p->cls] = NULL;
    }
    gcDebt = 0;
#ifndef LJ_GC_STRESS
    allocThreshold = minorLimit();
#endif
    collecting = false;
}
void gcCollect(void) { collect(true); }
size_t gcTotalBytes(void) { if (!collecting) sweepAll(); return liveBytes + gcSideBytes; }
void gcInit(void *bottom) { stackBottom = bottom; gcEpoch = 1; }
void *gcAlloc(size_t size, uint8_t kind) {
#ifdef LJ_GC_STRESS
    collect(true);   // one full collection before every allocation
#else
    if (!collecting && gcDebt > allocThreshold) collect(false);
#endif
    GCHead *o;
    int cls = size > 256 ? -1 : classOf16[(size + 15) >> 4];
    if (cls < 0) {
        o = malloc(size);
        if (!o) fail("out of memory");
        largeInsert(o, size); liveBytes += size; gcDebt += size;
        o->kind = kind; o->mark = 0; o->flags = GCF_LARGE; o->extra = 0;
        o->aux = size > UINT32_MAX ? UINT32_MAX : (uint32_t)size;
    } else {
        o = slotAlloc(cls); liveBytes += classSize[cls]; gcDebt += classSize[cls];
        *(uint64_t *)o = kind;
        if (kind == O_PRO || kind == O_CT)
            ((Page *)((uintptr_t)o & ~(PAGE_BYTES - 1)))->hasSide = 1;
    }
    return o;
}
void *gcAllocZeroed(size_t size, uint8_t kind) {
    void *p = gcAlloc(size, kind);   // gcAlloc is the single collection point
    memset((uint8_t *)p + sizeof(GCHead), 0, size - sizeof(GCHead));
    return p;
}
void gcShutdown(void) {
    for (size_t i = 0; i < finCount; i++) queueFinalizer(finList[i]);
    gcDrainFinalizers();
    for (int i = 0; i < shutdownFnCount; i++) shutdownFns[i]();
    Page *p;
    FOR_PAGES(p) {
        uint8_t *base = SLOT_BASE(p);
        FOR_SLOTS(p, i, { releaseFields((GCHead *)(base + (size_t)i * p->slot)); });
        free(p);
    }
    for (size_t i = 0; i < largeCount; i++) {
        releaseFields(large[i].o); free(large[i].o);
    }
    free(large); free(remembered); free(pageTab); free(finList); free(tempRoots);
    if (gray != grayInline) free(gray);
    for (int c = 0; c < NCLASS; c++) sweepHead[c] = curPage[c] = freePages[c] = NULL;
    large = NULL; largeCount = largeCap = 0;
    remembered = NULL; rememberCount = rememberCap = 0; finList = NULL; finCount = finCap = 0; pageTab = NULL; pageMask = pageCount = 0;
    gray = grayInline; grayLen = 0; grayCap = GRAY_INLINE;
    liveBytes = liveEstimate = liveAfterMajor = 0; gcDebt = gcSideBytes = 0;
    rootCount = shutdownFnCount = 0;
}
