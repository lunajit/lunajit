/*
 * alloc.c — Bump allocator implementation.
 *
 * Uses mmap on Linux/macOS for the heap region. Falls back to a static
 * array if mmap is unavailable. Never frees.
 */
#include "alloc.h"

#include <stdio.h>
#include <stdlib.h>
#include <stdint.h>

#ifdef _WIN32
#include <windows.h>
#else
#include <sys/mman.h>
#endif

#define HEAP_SIZE (256 * 1024 * 1024)  /* 256 MB — compiler interns many small strings */

static char *heap_base = NULL;
static size_t heap_used = 0;

void lj_alloc_init(void) {
#ifdef _WIN32
    heap_base = (char *)VirtualAlloc(NULL, HEAP_SIZE, MEM_COMMIT | MEM_RESERVE, PAGE_READWRITE);
#else
    heap_base = (char *)mmap(NULL, HEAP_SIZE, PROT_READ | PROT_WRITE,
                             MAP_PRIVATE | MAP_ANONYMOUS, -1, 0);
    if (heap_base == MAP_FAILED) heap_base = NULL;
#endif
    if (!heap_base) {
        fprintf(stderr, "lj: failed to allocate %d MB heap\n", HEAP_SIZE / (1024*1024));
        exit(1);
    }
    heap_used = 0;
}

void *lj_alloc(size_t size) {
    /* Align to 8 bytes */
    size = (size + 7) & ~(size_t)7;

    if (heap_used + size > HEAP_SIZE) {
        fprintf(stderr, "lj: out of memory (used %zu bytes, requested %zu)\n",
                heap_used, size);
        exit(1);
    }

    void *ptr = heap_base + heap_used;
    heap_used += size;
    return ptr;
}

size_t lj_alloc_used(void) {
    return heap_used;
}
