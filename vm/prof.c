// lj — profiler mode (see prof.h).
//
// The report prints up to five sections to stderr: ops executed, the hottest
// pcs, the JIT's compile/run/bail totals with per-helper runtime-call counts,
// the interpreter's own slow paths, and the compile failures the Lua-side jit
// bundle recorded in jit._failures.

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

#ifdef LJ_PROFILE_BUILD
uint64_t profOps[OP_COUNT];
uint64_t profExecCount;
#define PROF_ADD(op, n) (profOps[(op)] += (n))
#else
#define PROF_ADD(op, n) ((void)0)
#endif

typedef struct { Proto *p; uint32_t pc; uint64_t n; } Hot;

static Hot *hot;
static size_t hotCap, hotLen;

static uint64_t hotHash(Proto *p, uint32_t pc) {
    uint64_t x = (uint64_t)(uintptr_t)p ^ (uint64_t)pc * 0x9E3779B97F4A7C15ULL;
    x ^= x >> 33; x *= 0xFF51AFD7ED558CCDULL; x ^= x >> 33;
    return x;
}

// Keeps every proto in the map alive until the report prints: these are raw
// pointers the collector cannot see.
static void profMark(void) {
    for (size_t i = 0; i < hotCap; i++)
        if (hot[i].n) gcMarkObj(hot[i].p);
}

void profHotAdd(Proto *p, uint32_t pc, uint64_t n) {
    if (hotLen * 4 >= hotCap * 3) {
        size_t cap = hotCap ? hotCap * 2 : 1024;
        Hot *grown = calloc(cap, sizeof *grown);
        if (!grown) return;
        for (size_t i = 0; i < hotCap; i++) {
            Hot *entry = &hot[i];
            if (!entry->n) continue;
            size_t j = hotHash(entry->p, entry->pc) & (cap - 1);
            while (grown[j].n) j = (j + 1) & (cap - 1);
            grown[j] = *entry;
        }
        free(hot);
        hot = grown;
        hotCap = cap;
    }
    size_t i = hotHash(p, pc) & (hotCap - 1);
    while (hot[i].n && (hot[i].p != p || hot[i].pc != pc)) i = (i + 1) & (hotCap - 1);
    if (hot[i].n) hot[i].n += n;
    else { hot[i].p = p; hot[i].pc = pc; hot[i].n = n; hotLen++; }
}

static uint64_t regionRuns, regionIters;

void profRegion(Proto *p, int hiPc, uint64_t iters) {
    if (!iters) return;
    const uint8_t *floop = p->code + (size_t)hiPc * 4;
    if (floop[0] != FLOOP && floop[0] != FFLOOP) return;
    // The FLOOP's own offset bytes give the back edge's target.
    uint16_t bc = (uint16_t)floop[2] | ((uint16_t)floop[3] << 8);
    int lo = hiPc + (int16_t)bc;
    if (lo < 0 || p->code[(size_t)lo * 4] != FPREP) return;
    regionRuns++;
    regionIters += iters;
    PROF_ADD(FPREP, 1);
    profHotAdd(p, (uint32_t)lo, 1);
    for (int pc = lo + 1; pc <= hiPc; pc++) {
        PROF_ADD(p->code[(size_t)pc * 4], iters);
        profHotAdd(p, (uint32_t)pc, iters);
    }
}

static const char *SLOW_NAMES[4] = {
    "tabSet (hash write / growth / delete)", "index (metamethod / non-table)",
    "newindex (metamethod / non-table)", "metaBin (arithmetic metamethod)"
};
static uint64_t slowCount[4];

void profSlow(int kind) { if (kind >= 0 && kind < 4) slowCount[kind]++; }

static const char *RT_NAMES[RT_COUNT] = {
    "gettab", "settab", "newtab", "concat", "len", "pow", "globals",
    "str", "call", "vararg", "vpack", "setlist", "closure", "close",
    "ptrbox", "strbox", "newrec"
};
static uint64_t rtCount[RT_COUNT];

void profRt(int kind) { if (kind >= 0 && kind < RT_COUNT) rtCount[kind]++; }

static uint64_t jitCalls, regionCompiled, fnCompiled, bails;

void profJitCall(void) { jitCalls++; }
void profCompiledRegion(void) { regionCompiled++; }
void profCompiledFn(void) { fnCompiled++; }
void profBail(void) { bails++; }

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

#ifdef LJ_PROFILE_BUILD
// Insertion sort: the lists are short.
static void sortCounted(uint64_t *keys, uint64_t *vals, size_t n) {
    for (size_t i = 1; i < n; i++)
        for (size_t j = i; j > 0 && vals[j] > vals[j - 1]; j--) {
            uint64_t swap = keys[j]; keys[j] = keys[j - 1]; keys[j - 1] = swap;
            swap = vals[j]; vals[j] = vals[j - 1]; vals[j - 1] = swap;
        }
}
#endif

static void printHotPaths(void) {
    size_t count = 0;
    for (size_t i = 0; i < hotCap; i++) if (hot[i].n) count++;
    if (!count) return;
    Hot *sorted = malloc(count * sizeof *sorted);
    size_t at = 0;
    for (size_t i = 0; i < hotCap; i++)
        if (hot[i].n) sorted[at++] = hot[i];
    for (size_t i = 1; i < count; i++)
        for (size_t j = i; j > 0 && sorted[j].n > sorted[j - 1].n; j--) {
            Hot swap = sorted[j]; sorted[j] = sorted[j - 1]; sorted[j - 1] = swap;
        }
    fputs("  hot paths\n", stderr);
    size_t show = count < 15 ? count : 15;
    for (size_t i = 0; i < show; i++) {
        Hot *entry = &sorted[i];
        const char *name = entry->p->srcName ? entry->p->srcName : "?";
        uint8_t op = entry->p->code[(size_t)entry->pc * 4] < OP_COUNT
                         ? entry->p->code[(size_t)entry->pc * 4] : 0;
        uint32_t line = entry->p->lines && entry->pc < entry->p->numOps
                            ? entry->p->lines[entry->pc] : 0;
        if (line)
            fprintf(stderr, "    %s:%u %-8s %llu\n", name, line, OP_NAMES[op],
                    (unsigned long long)entry->n);
        else
            fprintf(stderr, "    %s (pc %u) %-8s %llu\n", name, entry->pc, OP_NAMES[op],
                    (unsigned long long)entry->n);
    }
    free(sorted);
}

// The compile failures the Lua-side jit bundle recorded into jit._failures: a
// sequence of "chunk: reason" strings.
static void printFailures(void) {
    if (!isKind(globals, O_TAB)) return;
    Value jitLib = tabGet(asObj(globals), str("jit"));
    if (!isKind(jitLib, O_TAB)) return;
    Value failures = tabGet(asObj(jitLib), str("_failures"));
    if (!isKind(failures, O_TAB)) return;
    Table *table = asObj(failures);
    if (!table->alen) return;
    fputs("  nyi / compile failures\n", stderr);
    for (uint32_t i = 0; i < table->alen; i++) {
        Value v = table->arr[i];
        if (!isKind(v, O_STR)) continue;
        Str *s = asObj(v);
        fwrite(s->data, 1, s->len, stderr);
        fputc('\n', stderr);
    }
}

void profPrint(void) {
    if (!profEnabled) return;

    uint64_t total = 0;
#ifdef LJ_PROFILE_BUILD
    for (int i = 0; i < OP_COUNT; i++) total += profOps[i];
#endif
    fputs("=== lj profile ===\n", stderr);
    fprintf(stderr, "  ops executed: %llu (interpreted + jit-region attribution)\n",
            (unsigned long long)total);

#ifdef LJ_PROFILE_BUILD
    uint64_t opKeys[OP_COUNT], opCounts[OP_COUNT];
    size_t opCount = 0;
    for (int i = 0; i < OP_COUNT; i++)
        if (profOps[i]) { opKeys[opCount] = (uint64_t)i; opCounts[opCount] = profOps[i]; opCount++; }
    sortCounted(opKeys, opCounts, opCount);
    if (opCount) {
        fputs("  ops\n", stderr);
        for (size_t i = 0; i < opCount; i++)
            fprintf(stderr, "    %-8s %llu\n", OP_NAMES[opKeys[i]],
                    (unsigned long long)opCounts[i]);
    }
#endif

    printHotPaths();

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

    int anySlow = 0;
    for (int i = 0; i < 4; i++)
        if (slowCount[i]) {
            if (!anySlow) { fputs("  slow paths\n", stderr); anySlow = 1; }
            fprintf(stderr, "    %-40s %llu\n", SLOW_NAMES[i], (unsigned long long)slowCount[i]);
        }

    printFailures();
    fputs("=== end profile ===\n", stderr);
}

void profInit(void) {
    if (!getenv("LJ_PROFILE")) return;
    profEnabled = 1;
    gcAtMark(profMark);
}
