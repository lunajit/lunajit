/* mcrun: a tiny driver for machine code emitted by src/trace/asm.lua.
 *
 *   mcrun --layout              print a Lua table literal with the Value/object
 *                               offsets, the exit-state/exit-handler addresses,
 *                               helper addresses and the fake objects below
 *   mcrun <codefile> <inputfile>
 *
 * The code file is raw x86-64 bytes; <inputfile> holds one NaN-boxed Value per
 * line as 0x hex.  Sidecar files next to the code file carry the snapshot blob
 * (`<codefile>.snap`, little-endian uint32 words) and the trace constants
 * (`<codefile>.con`, one 64-bit Value per line, used by CONST snapshot entries).
 *
 * The trace is entered as uint32_t (*)(Value *base) with base = &stack[0].
 * ExitState and the exit handler live in this translation unit, so --layout
 * prints their absolute addresses.  Compile with -no-pie (the test does) so
 * those addresses are stable across the --layout run and the execution run.
 *
 * Fake scene (all deterministic, so the Lua test can hardcode the values):
 *   fakeArr[0..7]  = 10.0, 20.0, 30.0, 40.0, 50.0, 60.0, 70.0, 80.0
 *   fakeNode[2]    = key 77.0, val 7.5
 *   fakeNode[3]    = key 88.0, val 9.5
 *   fakeNode[4]    = key  0.0, val 4.5
 *   fakeUpval      = closed value 42.5, v = &closed
 *   fakeTab        = kind O_TAB, arr = fakeArr, asize = 8, node = fakeNode,
 *                    hmask = 15, meta = NULL
 */
#include <math.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/mman.h>

#include "../../vm/lj.h"

typedef struct ExitState {
    uint64_t gpr[16];
    uint64_t xmm[16];
    uint64_t spill;
    uint32_t exitno;
} ExitState;

_Static_assert(offsetof(ExitState, xmm) == 128, "ExitState.xmm offset");
_Static_assert(offsetof(ExitState, spill) == 256, "ExitState.spill offset");
_Static_assert(offsetof(ExitState, exitno) == 264, "ExitState.exitno offset");

#define MAXSTACK 256

static ExitState exitState;
static Value stack[MAXSTACK];
static size_t nstack;
static uint32_t *snapWords;
static size_t snapLen;
static uint64_t consts[4096];
static size_t nconsts;

/* The fake objects the memory-operation tests use. */
static Table fakeTab;
static Value fakeArr[8];
static Node fakeNode[16];
static Upval fakeUpval;

static double mcr_pow(double x, double y) { return pow(x, y); }

static void initScene(void) {
    for (int i = 0; i < 8; i++) fakeArr[i] = num(10.0 * (i + 1));
    for (int i = 0; i < 16; i++) fakeNode[i].key = fakeNode[i].val = NIL;
    fakeNode[2].key = num(77.0); fakeNode[2].val = num(7.5);
    fakeNode[3].key = num(88.0); fakeNode[3].val = num(9.5);
    fakeNode[4].key = num(0.0);  fakeNode[4].val = num(4.5);
    memset(&fakeTab, 0, sizeof(fakeTab));
    fakeTab.kind = O_TAB;
    fakeTab.asize = 8;
    fakeTab.acap = 8;
    fakeTab.hmask = 15;
    fakeTab.hcount = 3;
    fakeTab.arr = fakeArr;
    fakeTab.node = fakeNode;
    fakeTab.meta = NULL;
    fakeTab.mmindex = NIL;
    memset(&fakeUpval, 0, sizeof(fakeUpval));
    fakeUpval.kind = O_UPV;
    fakeUpval.v = &fakeUpval.closed;
    fakeUpval.closed = num(42.5);
    fakeUpval.next = NULL;
}

/* ------------------------------------------------------------- file input */

static uint8_t *readFile(const char *path, size_t *size) {
    FILE *f = fopen(path, "rb");
    if (!f) { perror(path); exit(2); }
    if (fseek(f, 0, SEEK_END) != 0) { perror(path); exit(2); }
    long n = ftell(f);
    if (n < 0) { perror(path); exit(2); }
    rewind(f);
    uint8_t *data = (uint8_t *)malloc((size_t)n ? (size_t)n : 1);
    if (!data) { perror("malloc"); exit(2); }
    if (n && fread(data, 1, (size_t)n, f) != (size_t)n) { perror(path); exit(2); }
    fclose(f);
    *size = (size_t)n;
    return data;
}

/* `<codefile>` + `suffix` into a static buffer. */
static const char *sidecar(const char *base, const char *suffix) {
    static char paths[4][4096];
    static int which;
    char *p = paths[which++ & 3];
    snprintf(p, sizeof(paths[0]), "%s%s", base, suffix);
    return p;
}

static void loadSnap(const char *base) {
    size_t bytes;
    uint8_t *data = readFile(sidecar(base, ".snap"), &bytes);
    snapLen = bytes / 4;
    snapWords = (uint32_t *)malloc(bytes ? bytes : 4);
    if (!snapWords) { perror("malloc"); exit(2); }
    for (size_t i = 0; i < snapLen; i++)
        snapWords[i] = (uint32_t)data[4 * i] | (uint32_t)data[4 * i + 1] << 8
            | (uint32_t)data[4 * i + 2] << 16 | (uint32_t)data[4 * i + 3] << 24;
    free(data);
}

static void loadConsts(const char *base) {
    FILE *f = fopen(sidecar(base, ".con"), "r");
    if (!f) { perror("consts"); exit(2); }
    char line[128];
    nconsts = 0;
    while (fgets(line, sizeof(line), f)) {
        char *end;
        if (line[0] == '\n' || line[0] == 0 || line[0] == '#') continue;
        unsigned long long v = strtoull(line, &end, 16);
        if (end == line) continue;
        if (nconsts == sizeof(consts) / sizeof(consts[0])) {
            fprintf(stderr, "mcrun: too many consts\n");
            exit(2);
        }
        consts[nconsts++] = (uint64_t)v;
    }
    fclose(f);
}

static void loadInput(const char *path) {
    FILE *f = fopen(path, "r");
    if (!f) { perror(path); exit(2); }
    char line[128];
    nstack = 0;
    while (fgets(line, sizeof(line), f)) {
        char *end;
        if (line[0] == '\n' || line[0] == 0 || line[0] == '#') continue;
        unsigned long long v = strtoull(line, &end, 16);
        if (end == line) continue;
        if (nstack == MAXSTACK) { fprintf(stderr, "mcrun: stack overflow\n"); exit(2); }
        stack[nstack++] = (Value)v;
    }
    fclose(f);
}

/* --------------------------------------------------------- snapshot decode */

/* Walk the blob to snapshot n; returns the entry word index and count. */
static size_t findSnapshot(uint32_t n, uint32_t *nentries) {
    size_t w = 0;
    for (uint32_t k = 0;; k++) {
        if (w + 3 > snapLen) break;
        uint32_t nf = snapWords[w + 1];
        uint32_t ne = snapWords[w + 2];
        w += 3;
        if (k == n) { *nentries = ne; return w + 3 * nf; }
        w += 3 * nf;
        w += ne;
    }
    *nentries = 0;
    return snapLen;
}

static Value decodeEntry(uint32_t word, const ExitState *st) {
    uint32_t slot = word >> 16, kind = (word >> 12) & 15, loc = word & 4095;
    (void)slot;
    switch (kind) {
    case 0: return loc < nconsts ? (Value)consts[loc] : NIL;
    case 1: return loc == 0 ? NIL : loc == 1 ? FALSE : TRUE;
    case 2: return obj((void *)(uintptr_t)st->gpr[loc]);
    case 3: return num((double)(int32_t)(uint32_t)st->gpr[loc]);
    case 4: return (Value)st->xmm[loc];
    case 5: return obj(*(void **)(uintptr_t)(st->spill + 8 * loc));
    case 6: return num((double)*(int32_t *)(uintptr_t)(st->spill + 8 * loc));
    case 7: return *(Value *)(uintptr_t)(st->spill + 8 * loc);
    default: return NIL;
    }
}

static uint32_t exitHandler(ExitState *st) {
    uint32_t n = st->exitno;
    uint32_t ne;
    size_t at = findSnapshot(n, &ne);
    printf("exit %u\n", n);
    for (uint32_t i = 0; i < ne; i++) {
        if (at + i >= snapLen) break;
        uint32_t word = snapWords[at + i];
        uint32_t slot = word >> 16;
        Value v = decodeEntry(word, st);
        printf("snap %u 0x%016llx\n", slot, (unsigned long long)v);
        if (slot < MAXSTACK) stack[slot] = v;
    }
    fflush(stdout);
    return n;
}

/* ------------------------------------------------------------------ main */

static void printLayout(void) {
    printf("return { tab_arr=%zu, tab_asize=%zu, tab_node=%zu, tab_hmask=%zu,"
           " tab_meta=%zu, node_size=%zu, node_key=%zu, node_val=%zu,"
           " kind_TAB=%d, kind_STR=%d, kind_CLO=%d,"
           " up_v=%zu, up_val=%zu, clo_uv=%zu, str_len=%zu, str_hash=%zu,"
           " exitState=%llu, exitHandler=%llu, helpers={pow=%llu},"
           " fake_arr=%llu, fake_tab=%llu, fake_node=%llu, fake_upval=%llu }\n",
           offsetof(Table, arr), offsetof(Table, asize), offsetof(Table, node),
           offsetof(Table, hmask), offsetof(Table, meta),
           sizeof(Node), offsetof(Node, key), offsetof(Node, val),
           (int)O_TAB, (int)O_STR, (int)O_CLO,
           offsetof(Upval, v), offsetof(Upval, closed),
           offsetof(Closure, uv), offsetof(Str, len), offsetof(Str, hash),
           (unsigned long long)(uintptr_t)&exitState,
           (unsigned long long)(uintptr_t)&exitHandler,
           (unsigned long long)(uintptr_t)&mcr_pow,
           (unsigned long long)(uintptr_t)fakeArr,
           (unsigned long long)(uintptr_t)&fakeTab,
           (unsigned long long)(uintptr_t)fakeNode,
           (unsigned long long)(uintptr_t)&fakeUpval);
}

int main(int argc, char **argv) {
    initScene();
    if (argc == 2 && strcmp(argv[1], "--layout") == 0) {
        printLayout();
        return 0;
    }
    if (argc != 3) {
        fprintf(stderr, "usage: %s --layout | <codefile> <inputfile>\n", argv[0]);
        return 2;
    }
    size_t size;
    uint8_t *code = readFile(argv[1], &size);
    if (size == 0) { fprintf(stderr, "mcrun: empty code\n"); return 2; }
    loadSnap(argv[1]);
    loadConsts(argv[1]);
    loadInput(argv[2]);

    size_t page = 4096;
    size_t mapSize = (size + page - 1) & ~(page - 1);
    void *mem = mmap(NULL, mapSize, PROT_READ | PROT_WRITE,
                     MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (mem == MAP_FAILED) { perror("mmap"); return 2; }
    memcpy(mem, code, size);
    free(code);
    if (mprotect(mem, mapSize, PROT_READ | PROT_EXEC) != 0) {
        perror("mprotect");
        return 2;
    }
    __builtin___clear_cache((char *)mem, (char *)mem + size);

    uint32_t (*fn)(Value *) = (uint32_t (*)(Value *))mem;
    uint32_t ret = fn(stack);
    printf("ret %u\n", ret);
    for (size_t i = 0; i < nstack; i++)
        printf("stack %zu 0x%016llx\n", i, (unsigned long long)stack[i]);
    for (int i = 0; i < 8; i++)
        printf("arr %d 0x%016llx\n", i, (unsigned long long)fakeArr[i]);
    printf("upval 0x%016llx\n", (unsigned long long)fakeUpval.closed);
    return 0;
}
