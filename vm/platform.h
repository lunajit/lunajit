// lj — the one place that turns compiler/target facts into capability macros.
//
// Generic VM code asks this header "which ABI do foreign calls use?" or "does
// this build have a JIT?", never "is __aarch64__ defined?".  Architecture and
// OS differences belong in a backend, ABI, or platform unit; the interpreter,
// compiler, and GC stay shared (PLAN.md §2, §5.2).
//
// The descriptor is detected from the compiler's predefined macros so the host
// build keeps its current meaning.  A cross build will override the detection
// (LJ_TARGET_* in PLAN.md §5.1) by defining the same macros in its target
// header; until that lane lands, an unsupported architecture/OS/ABI pair is a
// compile error rather than a silently wrong build.
//
// Build knobs:
//   LJ_NOJIT=1   interpreter-only build: no JIT sources are linked and
//                vm/jit_stub.c supplies the facade (see the Justfile).
//
// Capability macros are always defined to 0 or 1, so `#if LJ_HAS_JIT` is safe
// even when a future header stops defining one.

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

// The JIT's machine-code entry points and executable-memory path are
// implemented for x86-64 SysV only.  LJ_NOJIT=1 selects the interpreter-only
// build on a platform that does have a JIT; elsewhere the JIT is absent until
// that platform lane lands, even if a JIT-capable ABI is detected.
#ifndef LJ_NOJIT
#define LJ_NOJIT 0
#endif

#if LJ_NOJIT
#define LJ_HAS_JIT 0
#elif LJ_ARCH_X86_64 && (LJ_OS_LINUX || LJ_OS_MACOS)
#define LJ_HAS_JIT 1
#else
#define LJ_HAS_JIT 0
#endif

// vm/ffi.c is a SysV AMD64 trampoline, so foreign calls exist exactly on the
// SysV targets.  A non-SysV target gets no ffi unit until its ABI lane lands.
#if LJ_ABI_SYSV64
#define LJ_HAS_FFI 1
#else
#define LJ_HAS_FFI 0
#endif

// dlopen/mmap as the C build uses them: POSIX targets today.  Windows will use
// LoadLibrary/VirtualAlloc and wasm has neither; those lanes set these to 0
// until their platform unit exists.
#if LJ_OS_LINUX || LJ_OS_MACOS || LJ_OS_ANDROID
#define LJ_HAS_DLOPEN 1
#define LJ_HAS_EXEC_MEM 1
#else
#define LJ_HAS_DLOPEN 0
#define LJ_HAS_EXEC_MEM 0
#endif

// Capability combinations the code depends on.  A JIT without executable
// memory, or an FFI without a dynamic loader, would fail later in a much less
// obvious place, so reject them at build time.
#if LJ_HAS_JIT && !LJ_HAS_EXEC_MEM
#error "lj: LJ_HAS_JIT requires LJ_HAS_EXEC_MEM"
#endif

#if LJ_HAS_FFI && !LJ_HAS_DLOPEN
#error "lj: LJ_HAS_FFI requires LJ_HAS_DLOPEN"
#endif
