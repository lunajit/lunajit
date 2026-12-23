// Definitions used by all parts of the VM: limits, compiler support, assertions.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include <assert.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdlib.h>
#include <string.h>

#include "lua.h"

// -- Limits -------------------------------------------------------------------

#define LJ_MAX_MEM32 0x7fffff00          // Max. 32 bit memory allocation.
#define LJ_MAX_MEM   ((uint64_t)1 << 47) // Max. total memory allocation.
#define LJ_MAX_STR   LJ_MAX_MEM32        // Max. string length.
#define LJ_MAX_BUF   LJ_MAX_MEM32        // Max. buffer length.
#define LJ_MAX_UDATA LJ_MAX_MEM32        // Max. userdata length.

#define LJ_MAX_STRTAB   (1 << 26)                       // Max. string table size.
#define LJ_MAX_HBITS    26                              // Max. hash bits.
#define LJ_MAX_ABITS    28                              // Max. bits of array key.
#define LJ_MAX_ASIZE    ((1 << (LJ_MAX_ABITS - 1)) + 1) // Max. array part size.
#define LJ_MAX_COLOSIZE 16                              // Max. elems for colocated array.

#define LJ_MAX_XLEVEL   200 // Max. syntactic nesting level.
#define LJ_MAX_UPVAL    60  // Max. # of upvalues.
#define LJ_MAX_IDXCHAIN 100 // __index/__newindex chain limit.
#define LJ_STACK_EXTRA  8   // Extra stack space (metamethods).

// Max. nesting of calls from C.
#ifndef LJ_MAX_CCALLS
#ifdef __wasm__
// Fits the 1 MB which engines provide for their own stack. The stack in linear
// memory needs up to 2 KB for every level, so the limit leaves room for others.
// Its size is set by the Makefile. Otherwise assume the default of Emscripten.
#ifndef LUAJIT_WASM_STACK_SIZE
#define LUAJIT_WASM_STACK_SIZE 65536
#endif
#if LUAJIT_WASM_STACK_SIZE >= 200 * 4096
#define LJ_MAX_CCALLS 200
#else
#define LJ_MAX_CCALLS (LUAJIT_WASM_STACK_SIZE / 4096)
#endif
#elif defined(__aarch64__)
#define LJ_MAX_CCALLS 12000 // The C frame is bigger.
#else
#define LJ_MAX_CCALLS 18000
#endif
#endif

// Minimum table/buffer sizes.
#define LJ_MIN_GLOBAL   6   // Min. global table size (hbits).
#define LJ_MIN_REGISTRY 2   // Min. registry size (hbits).
#define LJ_MIN_STRTAB   256 // Min. string table size (pow2).
#define LJ_MIN_SBUF     32  // Min. string buffer length.
#define LJ_MIN_VECSZ    8   // Min. size for growable vectors.

// -- Compiler support ---------------------------------------------------------

#if !defined(__GNUC__) && !defined(__clang__)
#error "Need GCC or Clang"
#endif

#define LJ_NORET    __attribute__((noreturn))
#define LJ_ALIGN(n) __attribute__((aligned(n)))
#define LJ_AINLINE  inline __attribute__((always_inline))
#define LJ_NOINLINE __attribute__((noinline))
#define LJ_CONSTF   __attribute__((nothrow, const))

#define LJ_LIKELY(x)   __builtin_expect(!!(x), 1)
#define LJ_UNLIKELY(x) __builtin_expect(!!(x), 0)

#define LJ_PREFETCH(p) __builtin_prefetch((const void *)(p))

#define UNUSED(x) ((void)(x))

// Linkage of internal functions and data. LJ_FUNCA is for functions which are
// shared with the interpreter. It's not part of the amalgamation.
#if defined(__ELF__) || defined(__MACH__)
#define LJ_NOAPI extern __attribute__((visibility("hidden")))
#else
#define LJ_NOAPI extern
#endif
#define LJ_DATA  LJ_NOAPI
#define LJ_FUNCA LJ_NOAPI
#ifdef LJ_AMALG
#define LJ_FUNC static
#else
#define LJ_FUNC LJ_NOAPI
#endif
#define LJ_FUNC_NORET  LJ_FUNC LJ_NORET
#define LJ_FUNCA_NORET LJ_FUNCA LJ_NORET

// -- Integers and bits --------------------------------------------------------

#define U64x(hi, lo) (((uint64_t)0x##hi << 32) + (uint64_t)0x##lo)

static LJ_AINLINE uint64_t u64ptr(const void *p) { return (uint64_t)(uintptr_t)p; }

static LJ_AINLINE bool checku8(int32_t x) { return x == (uint8_t)x; }

static LJ_AINLINE bool checki32(int64_t x) { return x == (int32_t)x; }

static LJ_AINLINE bool checku32(uint64_t x) { return x == (uint32_t)x; }

static LJ_AINLINE bool checkptr47(const void *p) { return (u64ptr(p) >> 47) == 0; }

static LJ_AINLINE uint32_t lj_rol(uint32_t x, uint32_t n) {
	return (x << (n & 31)) | (x >> (-n & 31));
}

static LJ_AINLINE uint32_t lj_ror(uint32_t x, uint32_t n) {
	return (x << (-n & 31)) | (x >> (n & 31));
}

static LJ_AINLINE uint64_t lj_rol64(uint64_t x, uint32_t n) {
	return (x << (n & 63)) | (x >> (-n & 63));
}

static LJ_AINLINE uint64_t lj_ror64(uint64_t x, uint32_t n) {
	return (x << (-n & 63)) | (x >> (n & 63));
}

// Position of the lowest or highest bit which is set. X must not be 0.
static LJ_AINLINE uint32_t lj_ffs(uint32_t x) { return (uint32_t)__builtin_ctz(x); }

static LJ_AINLINE uint32_t lj_ffs64(uint64_t x) { return (uint32_t)__builtin_ctzll(x); }

static LJ_AINLINE uint32_t lj_fls(uint32_t x) { return (uint32_t)(__builtin_clz(x) ^ 31); }

static LJ_AINLINE uint32_t lj_bswap(uint32_t x) { return __builtin_bswap32(x); }

static LJ_AINLINE uint64_t lj_bswap64(uint64_t x) { return __builtin_bswap64(x); }

// Unaligned loads.
static LJ_AINLINE uint32_t lj_getu32(const void *p) {
	uint32_t x;
	memcpy(&x, p, sizeof(x));
	return x;
}

static LJ_AINLINE uint64_t lj_getu64(const void *p) {
	uint64_t x;
	memcpy(&x, p, sizeof(x));
	return x;
}

// -- Assertions ---------------------------------------------------------------

// Internal assertions. The variants say how to get at the global state: G is a
// variable g, L is a variable L, G_ is an argument, X has none.
#if defined(LUA_USE_ASSERT) || defined(LUA_USE_APICHECK)
#define lj_assert_check(g, c, ...) \
	((c) ? (void)0 : (lj_assert_fail((g), __FILE__, __LINE__, __func__, __VA_ARGS__), 0))
#define lj_checkapi(c, ...) lj_assert_check(G(L), (c), __VA_ARGS__)
#else
#define lj_checkapi(c, ...) ((void)L)
#endif

#ifdef LUA_USE_ASSERT
#define lj_assertG_(g, c, ...) lj_assert_check((g), (c), __VA_ARGS__)
#define lj_assertG(c, ...)     lj_assert_check(g, (c), __VA_ARGS__)
#define lj_assertL(c, ...)     lj_assert_check(G(L), (c), __VA_ARGS__)
#define lj_assertX(c, ...)     lj_assert_check(NULL, (c), __VA_ARGS__)
#else
#define lj_assertG_(g, c, ...) ((void)0)
#define lj_assertG(c, ...)     ((void)g)
#define lj_assertL(c, ...)     ((void)L)
#define lj_assertX(c, ...)     ((void)0)
#endif

typedef struct global_State global_State;

#if defined(LUA_USE_ASSERT) || defined(LUA_USE_APICHECK)
LJ_FUNC_NORET void lj_assert_fail(
	global_State *g, const char *file, int line, const char *func, const char *fmt, ...);
#endif

// State of the pseudo-random number generator. See core/prng.h.
typedef struct PRNGState {
	uint64_t u[4];
} PRNGState;
