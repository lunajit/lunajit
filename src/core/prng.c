// Pseudo-random number generation.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

// To get the syscall prototype.
#if defined(__linux__) && !defined(_GNU_SOURCE)
#define _GNU_SOURCE
#endif

#include "core/prng.h"
#include "core/arch.h"
#include "core/def.h"

// -- PRNG step function -------------------------------------------------------

// This implements a Tausworthe PRNG with period 2^223. Based on:
//   Tables of maximally-equidistributed combined LFSR generators,
//   Pierre L'Ecuyer, 1991, table 3, 1st entry.
// Full-period ME-CF generator with L=64, J=4, k=223, N1=49.
//
// Important note: This PRNG is NOT suitable for cryptographic use!
//
// But it works fine for math.random(), which has an API that's not
// suitable for cryptography, anyway.
//
// When used as a securely seeded global PRNG, it substantially raises
// the difficulty for various attacks on the VM.

// Update generator i. Returns its state.
static LJ_AINLINE uint64_t tw223_gen(PRNGState *rs, int i, int k, int q, int s) {
	uint64_t z = rs->u[i];
	z = (((z << q) ^ z) >> (k - s)) ^ ((z & (~(uint64_t)0 << (64 - k))) << s);
	rs->u[i] = z;
	return z;
}

// Update all generators. Returns the xor of all states.
static LJ_AINLINE uint64_t tw223_step(PRNGState *rs) {
	uint64_t r = tw223_gen(rs, 0, 63, 31, 18);
	r ^= tw223_gen(rs, 1, 58, 19, 28);
	r ^= tw223_gen(rs, 2, 55, 24, 7);
	return r ^ tw223_gen(rs, 3, 47, 21, 8);
}

// PRNG step function with uint64_t result.
LJ_NOINLINE uint64_t lj_prng_u64(PRNGState *rs) { return tw223_step(rs); }

// PRNG step function with double in uint64_t result.
LJ_NOINLINE uint64_t lj_prng_u64d(PRNGState *rs) {
	uint64_t r = tw223_step(rs);
	// Returns a double bit pattern in the range 1.0 <= d < 2.0.
	return (r & U64x(000fffff, ffffffff)) | U64x(3ff00000, 00000000);
}

// -- PRNG seeding from OS -----------------------------------------------------

#if LUAJIT_SECURITY_PRNG == 0

// If you really don't care about security, then define
// LUAJIT_SECURITY_PRNG=0. This yields a predictable seed
// and provides NO SECURITY against various attacks on the VM.
//
// BTW: This is NOT the way to get predictable table iteration,
// predictable trace generation, predictable bytecode generation, etc.
int lj_prng_seed_secure(PRNGState *rs) {
	lj_prng_seed_fixed(rs); // The fixed seed is already conditioned.
	return 1;
}

#else

#if LJ_TARGET_WINDOWS

#define WIN32_LEAN_AND_MEAN
#include <windows.h>

typedef BOOLEAN(WINAPI *PRGR)(void *buf, ULONG len);

// If you wonder about this mess, then search online for RtlGenRandom.
static bool os_entropy(void *buf, size_t len) {
	HMODULE lib = LJ_WIN_LOADLIBA("advapi32.dll");
	PRGR rgr = lib ? (PRGR)GetProcAddress(lib, "SystemFunction036") : NULL;
	return rgr && rgr(buf, (ULONG)len);
}

#elif LJ_TARGET_WASM

#include <unistd.h>

static bool os_entropy(void *buf, size_t len) { return getentropy(buf, len) == 0; }

#elif LJ_TARGET_POSIX

#include <fcntl.h>
#include <unistd.h>

#if LJ_TARGET_LINUX

// Avoid a dependency on glibc 2.25+ and use the getrandom syscall instead.
#include <sys/syscall.h>

static bool os_entropy_call(void *buf, size_t len) {
#ifdef SYS_getrandom
	return syscall(SYS_getrandom, buf, len, 0) == (long)len;
#else
	UNUSED(buf);
	UNUSED(len);
	return false;
#endif
}

#elif LJ_TARGET_BSD || (LJ_TARGET_OSX && !LJ_TARGET_IOS)

#ifdef __ELF__
extern int getentropy(void *buf, size_t len) __attribute__((weak));

static bool os_entropy_call(void *buf, size_t len) {
	return &getentropy && getentropy(buf, len) == 0;
}
#else
extern int getentropy(void *buf, size_t len);

static bool os_entropy_call(void *buf, size_t len) { return getentropy(buf, len) == 0; }
#endif

#else

// Apple disallows getentropy() in the iOS App Store.
static bool os_entropy_call(void *buf, size_t len) {
	UNUSED(buf);
	UNUSED(len);
	return false;
}

#endif

static bool os_entropy(void *buf, size_t len) {
	if (os_entropy_call(buf, len))
		return true;
	// Fallback to /dev/urandom. This may fail if the device is not
	// existent or accessible in a chroot or container, or if the process
	// or the OS ran out of file descriptors.
	int fd = open("/dev/urandom", O_RDONLY | O_CLOEXEC);
	if (fd == -1)
		return false;
	ssize_t n = read(fd, buf, len);
	(void)close(fd);
	return n == (ssize_t)len;
}

#else
// Add an elif above for your OS with a secure PRNG seed.
// Note that fiddling around with rand(), getpid(), time() or coercing
// ASLR to yield a few bits of randomness is not helpful.
// If you don't want any security, then don't pretend you have any
// and simply define LUAJIT_SECURITY_PRNG=0 for the build.
#error "Missing secure PRNG seed for this OS"
#endif

// Condition seed: ensure k[i] MSB of u[i] are non-zero.
static void lj_prng_condition(PRNGState *rs) {
	static const uint8_t bits[4] = {1, 6, 9, 17};
	for (int i = 0; i < 4; i++)
		if (rs->u[i] < (1u << bits[i]))
			rs->u[i] += 1u << bits[i];
}

// Securely seed PRNG from system entropy. Returns 0 on failure.
int lj_prng_seed_secure(PRNGState *rs) {
	if (!os_entropy(rs->u, sizeof(rs->u)))
		return 0;
	lj_prng_condition(rs);
	(void)lj_prng_u64(rs);
	return 1;
}

#endif
