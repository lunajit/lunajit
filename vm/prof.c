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

// A count with the index of what produced it, for the ranked reports.  One
// descending-by-count comparator serves both the op totals and the hot pcs;
// ties are unspecified.
typedef struct { uint64_t n; size_t key; } Ranked;

static int cmpRanked(const void *pa, const void *pb) {
    const Ranked *a = pa, *b = pb;
    return a->n < b->n ? 1 : a->n > b->n ? -1 : 0;
}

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
    "tabSet (hash write / growth / delete)", "tableIndex (metamethod / non-table)",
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

// Each entry is designated by its opcode constant, not by position, so the
// string table cannot silently shift if bytecode.h is renumbered.  The tally
// makes a missing entry a compile error.  tests/opcode_numbers.test.lua checks
// this list and both Lua opcode tables against the enum in bytecode.h.
#define OP_NAME_LIST(X) \
    X(MOVE) X(LOADK) X(GETTAB) X(SETTAB) X(GETFIELD) X(SETFIELD) \
    X(NEWTAB) X(LEN) X(NOT) X(UNM) X(BNOT) \
    X(ADD) X(SUB) X(MUL) X(DIV) X(IDIV) X(MOD) X(POW) \
    X(BAND) X(BOR) X(BXOR) X(SHL) X(SHR) X(SAR) \
    X(CONCAT) X(EQ) X(LT) X(LE) X(JMP) X(JF) X(CALL) X(RET) \
    X(CLOSURE) X(GETUPV) X(SETUPV) X(CLOSE) X(VARARG) X(SETLIST) \
    X(FPREP) X(FLOOP) \
    X(ADDK) X(SUBK) X(MULK) X(FFLOOP) X(MODK) X(SELF) X(SETLISTK) X(NEWREC) \
    X(EQK) X(LTK) X(LEK) X(TFORCALL) X(JNIL) \
    X(GETUPVSELF) X(GETUPV2) X(JT) X(MOVE2) \
    X(CALLG) X(CALL1) X(GETUPVFIELD) \
    X(CALLG1) X(CALLU) X(CALLU1SUB) X(SELFCALL1) \
    X(MODKADDK) X(MULKMODK) X(EQKJF) X(ADDLOOP) X(TYPEEQ) X(TABADD) X(LTKJF) X(LEKJF) \
    X(MULSETTAB) X(GETFIELD2) X(MULSETTABLOOP) X(TABADDLOOP) X(MULKMODADDLOOP) X(UPVADD) X(FIELDADD) X(FIELDMUL) X(NEWTAB2) X(CALL0)

enum {
    OP_NAME_COUNT = 0
#define OP_NAME_TALLY(name) + 1
        OP_NAME_LIST(OP_NAME_TALLY)
#undef OP_NAME_TALLY
};

static const char *OP_NAMES[OP_COUNT] = {
#define OP_NAME_ENTRY(name) [name] = #name,
    OP_NAME_LIST(OP_NAME_ENTRY)
#undef OP_NAME_ENTRY
};

_Static_assert((int)OP_NAME_COUNT == OP_COUNT,
               "OP_NAMES lacks an entry for an opcode in bytecode.h");

static void printHotPaths(void) {
    size_t count = 0;
    for (size_t i = 0; i < hotCap; i++) if (hot[i].n) count++;
    if (!count) return;
    Ranked *ranked = malloc(count * sizeof *ranked);
    size_t at = 0;
    for (size_t i = 0; i < hotCap; i++)
        if (hot[i].n) {
            ranked[at].n = hot[i].n;
            ranked[at].key = i;
            at++;
        }
    qsort(ranked, count, sizeof *ranked, cmpRanked);
    fputs("  hot paths\n", stderr);
    size_t show = count < 15 ? count : 15;
    for (size_t i = 0; i < show; i++) {
        Hot *entry = &hot[ranked[i].key];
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
    free(ranked);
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
    Ranked ops[OP_COUNT];
    size_t opCount = 0;
    for (int i = 0; i < OP_COUNT; i++)
        if (profOps[i]) { ops[opCount].n = profOps[i]; ops[opCount].key = (size_t)i; opCount++; }
    qsort(ops, opCount, sizeof *ops, cmpRanked);
    if (opCount) {
        fputs("  ops\n", stderr);
        for (size_t i = 0; i < opCount; i++)
            fprintf(stderr, "    %-8s %llu\n", OP_NAMES[ops[i].key],
                    (unsigned long long)ops[i].n);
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
