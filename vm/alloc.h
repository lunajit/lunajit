/*
 * alloc.h — Bump allocator for the bootstrap VM.
 *
 * All allocations are permanent (never freed). The OS reclaims everything
 * on process exit. This is intentional: the GC will eventually be written
 * in Lua and AOT-compiled, replacing this entire file.
 */
#ifndef LJ_ALLOC_H
#define LJ_ALLOC_H

#include <stddef.h>

/* Initialize the allocator. Call once at startup. */
void lj_alloc_init(void);

/* Allocate `size` bytes, 8-byte aligned. Never returns NULL (aborts on OOM). */
void *lj_alloc(size_t size);

/* Return total bytes allocated (for diagnostics). */
size_t lj_alloc_used(void);

#endif /* LJ_ALLOC_H */
