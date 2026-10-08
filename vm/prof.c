// lj — profiler mode (see prof.h).
//
// The report prints five sections to stderr:
//
//   ops          every op that executed, with its total count — exact for
//                interpreted code, and for JIT regions the body ops are
//                attributed per loop iteration (recovered from the loop
//                registers at region entry, so hot loops stay visible after
//                they compile).
//   hot paths    the most-executed pcs, with the chunk name and source line
//                (sampled every 64th op; region pcs are attributed exactly).
//   jit          region/whole-function compile and run totals, bails, and
//                per-helper runtime-call counts (the generated code's slow
//                path out of machine code).
//   slow paths   the interpreter's own fallbacks: full tabSet writes,
//                index()/newindex() (metamethod chains, non-tables), and
//                arithmetic metamethods.
//   nyi          compile failures recorded by the Lua-side jit bundle in
//                jit._failures — the ops the JIT could not compile (see
//                "jit: unsupported op ..." / "... inside a hot loop ...").

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "gc.h"
#include "interp.h"
#include "prof.h"
#include "strings.h"
#include "tables.h"

int profEnabled;

uint64_t profOps[OP_COUNT];
uint64_t profExecCount;

// ------------------------------------------------------------- hot-pc map

typedef struct { Proto *p; uint32_t pc; uint64_t n; } Hot;

static Hot *hot;
static size_t hotCap, hotLen;

static uint64_t hotHash(Proto *p, uint32_t pc) {
    uint64_t x = (uint64_t)(uintptr_t)p ^ (uint64_t)pc * 0x9E3779B97F4A7C15ULL;
    x ^= x >> 33; x *= 0xFF51AFD7ED558CCDULL; x ^= x >> 33;
    return x;
}

// Keeps every proto in the map alive until the report prints: the GC has no
// other way to see these raw pointers.
static void profMark(void) {
    for (size_t i = 0; i < hotCap; i++)
        if (hot[i].n) gcMarkObj(hot[i].p);
}

void profHotAdd(Proto *p, uint32_t pc, uint64_t n) {
    if (hotLen * 4 >= hotCap * 3) {
        size_t cap = hotCap ? hotCap * 2 : 1024;
        Hot *nw = calloc(cap, sizeof *nw);
        if (!nw) return;
        for (size_t i = 0; i < hotCap; i++) {
            Hot *h = &hot[i];
            if (!h->n) continue;
            size_t j = hotHash(h->p, h->pc) & (cap - 1);
            while (nw[j].n) j = (j + 1) & (cap - 1);
            nw[j] = *h;
        }
        free(hot);
        hot = nw;
        hotCap = cap;
    }
    size_t i = hotHash(p, pc) & (hotCap - 1);
    while (hot[i].n && (hot[i].p != p || hot[i].pc != pc)) i = (i + 1) & (hotCap - 1);
    if (hot[i].n) hot[i].n += n;
    else { hot[i].p = p; hot[i].pc = pc; hot[i].n = n; hotLen++; }
}

// ------------------------------------------------------- region attribution

// The jit totals live up here: profRegion below writes them.
static uint64_t regionRuns, regionIters;

void profRegion(Proto *p, int hiPc, uint64_t iters) {
    if (!iters) return;
    const uint8_t *f = p->code + (size_t)hiPc * 4;
    if (f[0] != FLOOP && f[0] != FFLOOP) return;
    uint16_t bc = (uint16_t)f[2] | ((uint16_t)f[3] << 8);   // the offset bytes
    int lo = hiPc + (int16_t)bc;   // the FLOOP's back-edge target
    if (lo < 0 || p->code[(size_t)lo * 4] != FPREP) return;
    regionRuns++;
    regionIters += iters;
    profOps[FPREP]++;
    profHotAdd(p, (uint32_t)lo, 1);
    for (int pc = lo + 1; pc <= hiPc; pc++) {
        uint8_t op = p->code[(size_t)pc * 4];
        profOps[op] += iters;
        profHotAdd(p, (uint32_t)pc, iters);
    }
}

// ------------------------------------------------------------ slow paths

static uint64_t slowCount[4];

void profSlow(int kind) { if (kind >= 0 && kind < 4) slowCount[kind]++; }

// The jitRt* helpers, in the order they are instrumented in interp.c (the
// enum itself is in prof.h).
static const char *RT_NAMES[RT_COUNT] = {
    "gettab", "settab", "newtab", "concat", "len", "pow", "globals",
    "str", "call", "vararg", "vpack", "setlist", "closure", "close",
    "ptrbox", "strbox", "newrec"
};
static uint64_t rtCount[RT_COUNT];

void profRt(int kind) { if (kind >= 0 && kind < RT_COUNT) rtCount[kind]++; }

// ---------------------------------------------------------- jit totals

static uint64_t jitCalls, regionCompiled, fnCompiled, bails;

void profJitCall(void) { jitCalls++; }
void profCompiledRegion(void) {
    regionCompiled++;
}
void profCompiledFn(void) { fnCompiled++; }
void profBail(void) { bails++; }

// -------------------------------------------------------------- report

static const char *OP_NAMES[OP_COUNT] = {
    "MOVE", "LOADK", "GETTAB", "SETTAB", "GETFIELD", "SETFIELD",
    "NEWTAB", "LEN", "NOT", "UNM", "BNOT",
    "ADD", "SUB", "MUL", "DIV", "IDIV", "MOD", "POW",
    "BAND", "BOR", "BXOR", "SHL", "SHR", "SAR",
    "CONCAT", "EQ", "LT", "LE", "JMP", "JF", "CALL", "RET",
    "CLOSURE", "GETUPV", "SETUPV", "CLOSE", "VARARG", "SETLIST",
    "FPREP", "FLOOP",
    "ADDK", "SUBK", "MULK", "FFLOOP", "MODK", "SELF", "SETLISTK", "NEWREC"
};

static const char *SLOW_NAMES[4] = {
    "tabSet (hash write / growth / delete)", "index (metamethod / non-table)",
    "newindex (metamethod / non-table)", "metaBin (arithmetic metamethod)"
};

// Simple insertion sort: the lists are short.
static void sortByCount(uint64_t *keys, uint64_t *vals, size_t n) {
    for (size_t i = 1; i < n; i++)
        for (size_t j = i; j > 0 && vals[j] > vals[j - 1]; j--) {
            uint64_t t = keys[j]; keys[j] = keys[j - 1]; keys[j - 1] = t;
            t = vals[j]; vals[j] = vals[j - 1]; vals[j - 1] = t;
        }
}

// The failures the Lua-side jit bundle recorded into jit._failures: a
// sequence of "chunk: reason" strings.
static void printFailures(void) {
    if (!isKind(globals, O_TAB)) return;
    Value m = tabGet(asObj(globals), str("jit"));
    if (!isKind(m, O_TAB)) return;
    Value f = tabGet(asObj(m), str("_failures"));
    if (!isKind(f, O_TAB)) return;
    Table *t = asObj(f);
    if (!t->alen) return;
    fputs("  nyi / compile failures\n", stderr);
    for (uint32_t i = 0; i < t->alen; i++) {
        Value v = t->arr[i];
        if (!isKind(v, O_STR)) continue;
        Str *s = asObj(v);
        fwrite(s->data, 1, s->len, stderr);
        fputc('\n', stderr);
    }
}

void profPrint(void) {
    if (!profEnabled) return;

    // Temporary debug: map the static layout to confirm the OOB writes.
    if (getenv("LJ_PROFLAYOUT")) {
        fprintf(stderr, "LAYOUT profOps=%p profExecCount=%p hot=%p hotCap=%p hotLen=%p\n",
                (void *)profOps, (void *)&profExecCount, (void *)&hot, (void *)&hotCap, (void *)&hotLen);
        fprintf(stderr, "LAYOUT regionRuns=%p regionIters=%p slowCount=%p rtCount=%p\n",
                (void *)&regionRuns, (void *)&regionIters, (void *)slowCount, (void *)rtCount);
        fprintf(stderr, "LAYOUT jitCalls=%p regionCompiled=%p fnCompiled=%p bails=%p\n",
                (void *)&jitCalls, (void *)&regionCompiled, (void *)&fnCompiled, (void *)&bails);
    }

    uint64_t total = 0;
    for (int i = 0; i < OP_COUNT; i++) total += profOps[i];
    fputs("=== lj profile ===\n", stderr);
    fprintf(stderr, "  ops executed: %llu (interpreted + jit-region attribution)\n",
            (unsigned long long)total);

    // The ops that ran, most-executed first.
    uint64_t ok[OP_COUNT], ov[OP_COUNT];
    size_t n = 0;
    for (int i = 0; i < OP_COUNT; i++)
        if (profOps[i]) { ok[n] = (uint64_t)i; ov[n] = profOps[i]; n++; }
    sortByCount(ok, ov, n);
    if (n) {
        fputs("  ops\n", stderr);
        for (size_t i = 0; i < n; i++)
            fprintf(stderr, "    %-8s %llu\n", OP_NAMES[ok[i]], (unsigned long long)ov[i]);
    }

    // The hot pcs (sampled), most-executed first.
    size_t nh = 0;
    for (size_t i = 0; i < hotCap; i++) if (hot[i].n) nh++;
    if (nh) {
        Hot *sorted = malloc(nh * sizeof *sorted);
        size_t s = 0;
        for (size_t i = 0; i < hotCap; i++)
            if (hot[i].n) sorted[s++] = hot[i];
        for (size_t i = 1; i < nh; i++)
            for (size_t j = i; j > 0 && sorted[j].n > sorted[j - 1].n; j--) {
                Hot t = sorted[j]; sorted[j] = sorted[j - 1]; sorted[j - 1] = t;
            }
        fputs("  hot paths\n", stderr);
        size_t show = nh < 15 ? nh : 15;
        for (size_t i = 0; i < show; i++) {
            Hot *h = &sorted[i];
            const char *name = h->p->srcName ? h->p->srcName : "?";
            uint8_t op = h->p->code[(size_t)h->pc * 4] < OP_COUNT
                             ? h->p->code[(size_t)h->pc * 4] : 0;
            uint32_t line = h->p->lines && h->pc < h->p->numOps ? h->p->lines[h->pc] : 0;
            if (line)
                fprintf(stderr, "    %s:%u %-8s %llu\n", name, line, OP_NAMES[op],
                        (unsigned long long)h->n);
            else
                fprintf(stderr, "    %s (pc %u) %-8s %llu\n", name, h->pc, OP_NAMES[op],
                        (unsigned long long)h->n);
        }
        free(sorted);
    }

    // JIT totals and runtime-helper slow paths.
    if (regionCompiled || fnCompiled || jitCalls || bails) {
        fputs("  jit\n", stderr);
        fprintf(stderr, "    regions compiled: %llu, runs: %llu, iterations attributed: %llu\n",
                (unsigned long long)regionCompiled, (unsigned long long)regionRuns,
                (unsigned long long)regionIters);
        fprintf(stderr, "    whole-function compiled: %llu, machine-code calls: %llu\n",
                (unsigned long long)fnCompiled, (unsigned long long)jitCalls);
        fprintf(stderr, "    bails: %llu\n", (unsigned long long)bails);
        int any = 0;
        for (int i = 0; i < RT_COUNT; i++)
            if (rtCount[i]) {
                if (!any) { fputs("    runtime helpers (jitRt*)\n", stderr); any = 1; }
                fprintf(stderr, "      %-8s %llu\n", RT_NAMES[i], (unsigned long long)rtCount[i]);
            }
    }

    // Interpreter slow paths.
    int any2 = 0;
    for (int i = 0; i < 4; i++)
        if (slowCount[i]) {
            if (!any2) { fputs("  slow paths\n", stderr); any2 = 1; }
            fprintf(stderr, "    %-40s %llu\n", SLOW_NAMES[i], (unsigned long long)slowCount[i]);
        }

    printFailures();
    fputs("=== end profile ===\n", stderr);
}

// ------------------------------------------------------------ init

void profInit(void) {
    if (!getenv("LJ_PROFILE")) return;
    profEnabled = 1;
    // The hot-pc map holds raw Proto pointers the GC cannot see.
    gcAtMark(profMark);
}
