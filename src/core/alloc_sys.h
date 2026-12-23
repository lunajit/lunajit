// Blocks of memory from the operating system, for core/alloc.c.
//
// All functions keep errno or GetLastError(). A failed allocation gives NULL.

#pragma once

#include "core/arch.h"
#include "core/def.h"
#include "core/prng.h"

#if LJ_TARGET_WINDOWS

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

static void *sys_virtualalloc(size_t size, DWORD type) {
	DWORD olderr = GetLastError();
	void *p = VirtualAlloc(NULL, size, MEM_RESERVE | MEM_COMMIT | type, PAGE_READWRITE);
	SetLastError(olderr);
	return p;
}

static void *sys_alloc(uintptr_t *hint, PRNGState *rs, size_t size) {
	UNUSED(hint);
	UNUSED(rs);
	return sys_virtualalloc(size, 0);
}

// For a single large object. Keeps away from the other blocks.
static void *sys_alloc_direct(uintptr_t *hint, PRNGState *rs, size_t size) {
	UNUSED(hint);
	UNUSED(rs);
	return sys_virtualalloc(size, MEM_TOP_DOWN);
}

// The memory may have been allocated as several adjacent blocks.
static bool sys_free(void *ptr, size_t size) {
	DWORD olderr = GetLastError();
	MEMORY_BASIC_INFORMATION info;
	char *p = (char *)ptr;
	while (size) {
		if (VirtualQuery(p, &info, sizeof(info)) == 0)
			return false;
		if (info.BaseAddress != p || info.AllocationBase != p || info.State != MEM_COMMIT ||
			info.RegionSize > size)
			return false;
		if (VirtualFree(p, 0, MEM_RELEASE) == 0)
			return false;
		p += info.RegionSize;
		size -= info.RegionSize;
	}
	SetLastError(olderr);
	return true;
}

static void *sys_resize(void *ptr, size_t osize, size_t nsize, bool move) {
	UNUSED(ptr);
	UNUSED(osize);
	UNUSED(nsize);
	UNUSED(move);
	return NULL;
}

#else

#include <errno.h>
// If this include fails, then rebuild with: -DLUAJIT_USE_SYSMALLOC
#include <sys/mman.h>

#if !defined(MAP_ANONYMOUS) && defined(MAP_ANON)
#define MAP_ANONYMOUS MAP_ANON
#endif

#if defined(MAP_TRYFIXED)
#define SYS_MMAP_FLAGS (MAP_PRIVATE | MAP_ANONYMOUS | MAP_TRYFIXED)
#else
#define SYS_MMAP_FLAGS (MAP_PRIVATE | MAP_ANONYMOUS)
#endif

#define SYS_PROBE_MAX    30
#define SYS_PROBE_LINEAR 5

#define SYS_ADDR_MIN ((uintptr_t)0x4000)
#define SYS_ADDR_MAX ((uintptr_t)1 << 47) // Pointers must fit into a TValue.

// HINT is the address after the previous block. It only makes this faster.
static void *sys_alloc(uintptr_t *hint, PRNGState *rs, size_t size) {
	int olderr = errno;
	for (int retry = 0; retry < SYS_PROBE_MAX; retry++) {
		void *p = mmap((void *)*hint, size, PROT_READ | PROT_WRITE, SYS_MMAP_FLAGS, -1, 0);
		uintptr_t addr = (uintptr_t)p;
		if (addr >= SYS_ADDR_MIN && addr < SYS_ADDR_MAX && addr + size < SYS_ADDR_MAX) {
			*hint = addr + size;
			errno = olderr;
			return p;
		}
		if (p != MAP_FAILED)
			munmap(p, size);
		else if (errno == ENOMEM)
			return NULL;
		if (*hint && retry < SYS_PROBE_LINEAR) { // First, try linear probing.
			*hint += 0x1000000;
			if (*hint + size >= SYS_ADDR_MAX)
				*hint = 0;
		} else if (*hint && retry == SYS_PROBE_LINEAR) {
			*hint = 0; // Next, try a no-hint probe to get back an ASLR address.
		} else {       // Finally, try pseudo-random probing.
			do {
				*hint = lj_prng_u64(rs) & (SYS_ADDR_MAX - LJ_PAGESIZE);
			} while (*hint < SYS_ADDR_MIN);
		}
	}
	errno = olderr;
	return NULL;
}

#define sys_alloc_direct sys_alloc

static bool sys_free(void *ptr, size_t size) {
	int olderr = errno;
	bool ok = munmap(ptr, size) == 0;
	errno = olderr;
	return ok;
}

static void *sys_resize(void *ptr, size_t osize, size_t nsize, bool move) {
#if LJ_TARGET_LINUX
	int olderr = errno;
	// The new address might have more than 47 bits on ARM64.
	ptr = mremap(ptr, osize, nsize, move && !LJ_TARGET_ARM64 ? MREMAP_MAYMOVE : 0);
	errno = olderr;
	return ptr == MAP_FAILED ? NULL : ptr;
#else
	UNUSED(ptr);
	UNUSED(osize);
	UNUSED(nsize);
	UNUSED(move);
	return NULL;
#endif
}

#endif
