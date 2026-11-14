// lj — the one place that turns compiler/target facts into capability macros.
//
// Generic VM code asks this header "which ABI do foreign calls use?", never
// "is __aarch64__ defined?".  Architecture and OS differences belong in an
// ABI or platform unit; the interpreter, compiler, and GC stay shared
// (PLAN.md §2, §5.2).
//
// The descriptor is detected from the compiler's predefined macros so the host
// build keeps its current meaning.  A cross build overrides the detection
// (LJ_TARGET_* in PLAN.md §5.1) from its target header; an unsupported
// architecture/OS/ABI pair is a compile error rather than a silently wrong
// build.
//
// Capability macros are always defined to 0 or 1.

#pragma once

// --- architecture -----------------------------------------------------------

#define LJ_ARCH_X86_64  0
#define LJ_ARCH_AARCH64 0
#define LJ_ARCH_RISCV64 0
#define LJ_ARCH_WASM32  0

#if defined(__x86_64__) || defined(_M_X64)
#undef LJ_ARCH_X86_64
#define LJ_ARCH_X86_64 1
#elif defined(__aarch64__) || defined(_M_ARM64)
#undef LJ_ARCH_AARCH64
#define LJ_ARCH_AARCH64 1
#elif defined(__riscv) && defined(__riscv_xlen) && (__riscv_xlen == 64)
#undef LJ_ARCH_RISCV64
#define LJ_ARCH_RISCV64 1
#elif defined(__wasm32__)
#undef LJ_ARCH_WASM32
#define LJ_ARCH_WASM32 1
#endif

#if (LJ_ARCH_X86_64 + LJ_ARCH_AARCH64 + LJ_ARCH_RISCV64 + LJ_ARCH_WASM32) != 1
#error "lj: unsupported architecture (expected x86-64, AArch64, RISC-V64, or wasm32)"
#endif

// --- operating system -------------------------------------------------------

#define LJ_OS_LINUX   0
#define LJ_OS_MACOS   0
#define LJ_OS_WINDOWS 0
#define LJ_OS_ANDROID 0
#define LJ_OS_WASI    0

#if defined(__ANDROID__)
#undef LJ_OS_ANDROID
#define LJ_OS_ANDROID 1
#elif defined(__wasi__)
#undef LJ_OS_WASI
#define LJ_OS_WASI 1
#elif defined(_WIN32)
#undef LJ_OS_WINDOWS
#define LJ_OS_WINDOWS 1
#elif defined(__APPLE__)
#undef LJ_OS_MACOS
#define LJ_OS_MACOS 1
#elif defined(__linux__)
#undef LJ_OS_LINUX
#define LJ_OS_LINUX 1
#endif

#if (LJ_OS_LINUX + LJ_OS_MACOS + LJ_OS_WINDOWS + LJ_OS_ANDROID + LJ_OS_WASI) != 1
#error "lj: unsupported operating system (expected linux, macos, windows, android, or wasi)"
#endif

// --- ABI --------------------------------------------------------------------

#define LJ_ABI_SYSV64       0
#define LJ_ABI_WIN64        0
#define LJ_ABI_AAPCS64      0
#define LJ_ABI_WINARM64     0
#define LJ_ABI_RISCV64_LP64D 0
#define LJ_ABI_WASM32       0

#if LJ_ARCH_X86_64 && LJ_OS_WINDOWS
#undef LJ_ABI_WIN64
#define LJ_ABI_WIN64 1
#elif LJ_ARCH_AARCH64 && LJ_OS_WINDOWS
#undef LJ_ABI_WINARM64
#define LJ_ABI_WINARM64 1
#elif LJ_ARCH_X86_64 && (LJ_OS_LINUX || LJ_OS_MACOS || LJ_OS_ANDROID)
#undef LJ_ABI_SYSV64
#define LJ_ABI_SYSV64 1
#elif LJ_ARCH_AARCH64 && (LJ_OS_LINUX || LJ_OS_MACOS || LJ_OS_ANDROID)
#undef LJ_ABI_AAPCS64
#define LJ_ABI_AAPCS64 1
#elif LJ_ARCH_RISCV64 && LJ_OS_LINUX
#undef LJ_ABI_RISCV64_LP64D
#define LJ_ABI_RISCV64_LP64D 1
#elif LJ_ARCH_WASM32
#undef LJ_ABI_WASM32
#define LJ_ABI_WASM32 1
#else
#error "lj: no ABI for this architecture/OS pair"
#endif

// --- capabilities -----------------------------------------------------------

// Foreign calls are the ABI-neutral core (vm/ffi_core.c) plus exactly one
// trampoline/loader unit:
//
//   ffi_sysv64.c   SysV AMD64        dlopen
//   ffi_aapcs64.c  AAPCS64           dlopen
//   ffi_riscv64.c  RISC-V LP64D      dlopen
//   ffi_win64.c    Win64 x86-64      LoadLibraryA
//   ffi_wasm.c     wasm32            static import registry
//
// A target without one of those units has no FFI rather than a trampoline it
// cannot run.
#if LJ_ABI_SYSV64 || LJ_ABI_AAPCS64 || LJ_ABI_RISCV64_LP64D || \
    LJ_ABI_WIN64 || LJ_ABI_WASM32
#define LJ_HAS_FFI 1
#else
#define LJ_HAS_FFI 0
#endif

// The compatibility FFI front-end (`ffi.cdef`, `ffi.new`, `ffi.typeof`, ...)
// built in Lua over the same ctypes.  LJ_FFI_COMPAT=0 omits the compat-only
// introspection natives and tells the standard library to leave the
// `ffi_cdef`/`ffi_compat` modules out of its bundle; the low-level
// `ffi.lib` / `ffi.fn` / `ffi.struct` / `ffi.arraytype` API is always built,
// so a compat-free VM still reaches every C type and call primitive.
#ifndef LJ_FFI_COMPAT
#define LJ_FFI_COMPAT 1
#endif
#if !LJ_HAS_FFI
#undef LJ_FFI_COMPAT
#define LJ_FFI_COMPAT 0
#endif

// Dynamic loading: dlopen on POSIX, LoadLibraryA/GetProcAddress on Windows,
// neither on wasm (a curated static registry instead).
#define LJ_HAS_DLOPEN      0
#define LJ_HAS_LOADLIBRARY 0
#if LJ_OS_LINUX || LJ_OS_MACOS || LJ_OS_ANDROID
#undef LJ_HAS_DLOPEN
#define LJ_HAS_DLOPEN 1
#elif LJ_OS_WINDOWS
#undef LJ_HAS_LOADLIBRARY
#define LJ_HAS_LOADLIBRARY 1
#endif

// The FFI's symbol source when it is not a dynamic loader: wasm's curated
// registry.  The two never mix.
#define LJ_FFI_STATIC_REGISTRY (!LJ_HAS_DLOPEN && !LJ_HAS_LOADLIBRARY && LJ_HAS_FFI)

#if LJ_ABI_WINARM64
// Stage 0 build gate: Windows ARM64 needs the AArch64 code generator plus a
// WinARM64 FFI trampoline.  Neither exists yet, and silently producing an
// interpreter that cannot bind its eager libc (or emitting x86 code) is worse
// than a clear failure.  See PLAN.md §13.1 and §15.4.
#error "lj: Windows ARM64 requires the AArch64 backend and WinARM64 FFI; not implemented"
#endif

// An FFI without a loader would fail later in a much less obvious place, so
// reject it at build time.
#if LJ_HAS_FFI && !(LJ_HAS_DLOPEN || LJ_HAS_LOADLIBRARY || LJ_FFI_STATIC_REGISTRY)
#error "lj: LJ_HAS_FFI requires a dynamic loader or the static wasm registry"
#endif
