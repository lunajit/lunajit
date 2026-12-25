// Target selection and build configuration.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "lua.h"

// -- Target -------------------------------------------------------------------

// The Makefile gives LUAJIT_TARGET and LUAJIT_OS to the build tools, which run
// on the host. Otherwise they are detected.
#define LUAJIT_ARCH_x64    1
#define LUAJIT_ARCH_arm64  2
#define LUAJIT_ARCH_wasm32 3

#define LUAJIT_OS_OTHER   0
#define LUAJIT_OS_WINDOWS 1
#define LUAJIT_OS_LINUX   2
#define LUAJIT_OS_OSX     3
#define LUAJIT_OS_BSD     4
#define LUAJIT_OS_POSIX   5

#ifndef LUAJIT_TARGET
#if defined(__x86_64__) || defined(_M_X64)
#define LUAJIT_TARGET LUAJIT_ARCH_x64
#elif defined(__aarch64__) || defined(_M_ARM64)
#define LUAJIT_TARGET LUAJIT_ARCH_arm64
#elif defined(__wasm32__)
#define LUAJIT_TARGET LUAJIT_ARCH_wasm32
#else
#error "Architecture not supported"
#endif
#endif

#ifndef LUAJIT_OS
#if defined(_WIN32)
#define LUAJIT_OS LUAJIT_OS_WINDOWS
#elif defined(__linux__)
#define LUAJIT_OS LUAJIT_OS_LINUX
#elif defined(__MACH__) && defined(__APPLE__)
#include "TargetConditionals.h"
#define LUAJIT_OS LUAJIT_OS_OSX
#elif defined(__FreeBSD__) || defined(__FreeBSD_kernel__)
#define LUAJIT_OS LUAJIT_OS_BSD
#else
#define LUAJIT_OS LUAJIT_OS_OTHER
#endif
#endif

#if LUAJIT_OS == LUAJIT_OS_WINDOWS
#define LJ_OS_NAME "Windows"
#elif LUAJIT_OS == LUAJIT_OS_LINUX
#define LJ_OS_NAME "Linux"
#elif LUAJIT_OS == LUAJIT_OS_OSX
#define LJ_OS_NAME "OSX"
#elif LUAJIT_OS == LUAJIT_OS_BSD
#define LJ_OS_NAME "BSD"
#elif LUAJIT_OS == LUAJIT_OS_POSIX
#define LJ_OS_NAME "POSIX"
#else
#define LJ_OS_NAME "Other"
#endif

#define LJ_TARGET_WINDOWS (LUAJIT_OS == LUAJIT_OS_WINDOWS)
#define LJ_TARGET_LINUX   (LUAJIT_OS == LUAJIT_OS_LINUX)
#define LJ_TARGET_OSX     (LUAJIT_OS == LUAJIT_OS_OSX)
#define LJ_TARGET_BSD     (LUAJIT_OS == LUAJIT_OS_BSD)
#define LJ_TARGET_POSIX   (LUAJIT_OS > LUAJIT_OS_WINDOWS)

#if (defined(TARGET_OS_IPHONE) && TARGET_OS_IPHONE) || LUAJIT_TARGET_IPHONE
#define LJ_TARGET_IOS 1
#else
#define LJ_TARGET_IOS 0
#endif

// The Makefile looks for these names in the output of the preprocessor.
#if LUAJIT_TARGET == LUAJIT_ARCH_x64
#define LJ_ARCH_NAME  "x64"
#define LJ_TARGET_X64 1
#define LJ_PAGESIZE   4096
#elif LUAJIT_TARGET == LUAJIT_ARCH_arm64
#define LJ_ARCH_NAME    "arm64"
#define LJ_TARGET_ARM64 1
#define LJ_PAGESIZE     16384
#elif LUAJIT_TARGET == LUAJIT_ARCH_wasm32
#define LJ_ARCH_NAME   "wasm32"
#define LJ_TARGET_WASM 1
#define LJ_PAGESIZE    4096
#define LJ_NO_UNWIND   1
// Tail calls are much slower than one big switch.
#undef LJ_VM_TAIL
#define LJ_VM_TAIL 0
// The C library needs an allocator, anyway. And there's no real mmap().
#undef LUAJIT_USE_SYSMALLOC
#define LUAJIT_USE_SYSMALLOC 1
#else
#error "No target architecture defined"
#endif

#ifndef LJ_TARGET_X64
#define LJ_TARGET_X64 0
#endif
#ifndef LJ_TARGET_ARM64
#define LJ_TARGET_ARM64 0
#endif
#ifndef LJ_TARGET_WASM
#define LJ_TARGET_WASM 0
#endif

// Size of pointers. A TValue always has 64 bits and pointers with 47 bits.
#define LJ_64 (!LJ_TARGET_WASM)

#define LJ_ABI_WIN LJ_TARGET_WINDOWS

// The build tools include this file, too, but they run on the host.
#ifndef LJ_BUILDVM
#if LJ_TARGET_X64 && __USING_SJLJ_EXCEPTIONS__
#error "Need a C compiler with native exception handling on x64"
#endif
#if LJ_TARGET_WINDOWS && !defined(__clang__)
#error "Need Clang on Windows (__try and __vectorcall)"
#endif
#if LJ_TARGET_ARM64 && defined(_ILP32)
#error "No support for ILP32 model on ARM64"
#endif
#endif

// -- System libraries ---------------------------------------------------------

#if defined(__ANDROID__) || LJ_TARGET_WINDOWS
#define LUAJIT_NO_LOG2
#endif

// No system().
#if defined(__wasi__) || (LJ_TARGET_IOS && __IPHONE_OS_VERSION_MIN_REQUIRED >= __IPHONE_8_0)
#define LJ_NO_SYSTEM 1
#else
#define LJ_NO_SYSTEM 0
#endif

#if LJ_TARGET_WINDOWS
#define LJ_WIN_LOADLIBA(path) LoadLibraryExA((path), NULL, 0)
#endif

// -- Features -----------------------------------------------------------------

#ifdef LUAJIT_DISABLE_FFI
#define LJ_HASFFI 0
#else
#define LJ_HASFFI 1
#endif

#ifdef LUAJIT_DISABLE_BUFFER
#define LJ_HASBUFFER 0
#else
#define LJ_HASBUFFER 1
#endif

// The switch shape of the interpreter needs a second copy of all bytecode
// handlers for debug hooks.
#ifdef LUAJIT_DISABLE_HOOKS
#define LJ_HASHOOK 0
#else
#define LJ_HASHOOK 1
#endif

#if defined(LUAJIT_DISABLE_PROFILE) || !LJ_HASHOOK
#define LJ_HASPROFILE 0
#elif LJ_TARGET_POSIX
#define LJ_HASPROFILE      1
#define LJ_PROFILE_SIGPROF 1
#elif LJ_TARGET_WINDOWS
#define LJ_HASPROFILE      1
#define LJ_PROFILE_WTHREAD 1
#else
#define LJ_HASPROFILE 0
#endif

#ifdef LUAJIT_ENABLE_LUA52COMPAT
#define LJ_52 1
#else
#define LJ_52 0
#endif

#if defined(LUAJIT_NO_UNWIND) || __GNU_COMPACT_EH__ || LJ_TARGET_IOS
#define LJ_NO_UNWIND 1
#endif

// Errors use the unwinder of the system.
#if !LJ_NO_UNWIND && !defined(LUAJIT_UNWIND_INTERNAL) && \
	(LJ_ABI_WIN || defined(LUAJIT_UNWIND_EXTERNAL))
#define LJ_UNWIND_EXT 1
#else
#define LJ_UNWIND_EXT 0
#endif

// Shape of the interpreter: tail calls or one big switch. See vm/interp.c.
// Clang of Xcode before 26.1 has both attributes, but fails to compile their
// combination: "failed to perform tail call elimination".
#ifndef LJ_VM_TAIL
#if __has_attribute(musttail) && __has_attribute(preserve_none) && \
	!(defined(__apple_build_version__) && __apple_build_version__ < 17000404)
#define LJ_VM_TAIL 1
#else
#define LJ_VM_TAIL 0
#endif
#endif

// WebAssembly engines start with slow code and replace it with fast code when
// a function is called again. So leave the interpreter after this number of
// loop iterations and Lua calls. 0 = never.
#ifndef LJ_VM_REENTER
#define LJ_VM_REENTER (LJ_TARGET_WASM ? 20000 : 0)
#endif

// -- Security -----------------------------------------------------------------

// Don't make any changes here. Instead build with:
//   make "XCFLAGS=-DLUAJIT_SECURITY_flag=value"
//
// Important note to distro maintainers: DO NOT change the defaults for a
// regular distro build -- neither upwards, nor downwards!
// These build-time configurable security flags are intended for embedders
// who may have specific needs wrt. security vs. performance.

// PRNG init: 0 = fixed/insecure, 1 = secure from OS.
#ifndef LUAJIT_SECURITY_PRNG
#define LUAJIT_SECURITY_PRNG 1
#endif

// String hash: 0 = sparse only, 1 = sparse + dense.
#ifndef LUAJIT_SECURITY_STRHASH
#define LUAJIT_SECURITY_STRHASH 1
#endif

// String IDs: 0 = linear, 1 = reseed < 255, 2 = reseed < 15, 3 = random.
#ifndef LUAJIT_SECURITY_STRID
#define LUAJIT_SECURITY_STRID 1
#endif

// For jit.security(). There is no machine code, so the mode for its pages is
// the default of LuaJIT.
#define LJ_SECURITY_MODE \
	((LUAJIT_SECURITY_PRNG & 3u) << 0 | (LUAJIT_SECURITY_STRHASH & 3u) << 2 | \
		(LUAJIT_SECURITY_STRID & 3u) << 4 | 1u << 6)
#define LJ_SECURITY_MODESTRING "\004prng\007strhash\005strid\005mcode"
