// lj — target capability macros; generic VM code never tests compiler
// built-ins directly.  Unsupported architecture/OS pairs are compile errors.

#pragma once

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

#define LJ_ABI_SYSV64        0
#define LJ_ABI_WIN64         0
#define LJ_ABI_AAPCS64       0
#define LJ_ABI_WINARM64      0
#define LJ_ABI_RISCV64_LP64D 0
#define LJ_ABI_WASM32        0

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

// The consolidated FFI (vm/ffi.c) supports the independent register-file ABIs;
// a target without a portable call path has no FFI rather than a wrong one.
#if LJ_ABI_SYSV64 || LJ_ABI_AAPCS64 || LJ_ABI_RISCV64_LP64D || \
    LJ_ABI_WIN64 || LJ_ABI_WASM32
#define LJ_HAS_FFI 1
#else
#define LJ_HAS_FFI 0
#endif

#define LJ_HAS_DLOPEN      0
#define LJ_HAS_LOADLIBRARY 0
#if LJ_OS_LINUX || LJ_OS_MACOS || LJ_OS_ANDROID
#undef LJ_HAS_DLOPEN
#define LJ_HAS_DLOPEN 1
#elif LJ_OS_WINDOWS
#undef LJ_HAS_LOADLIBRARY
#define LJ_HAS_LOADLIBRARY 1
#endif

#define LJ_FFI_STATIC_REGISTRY (!LJ_HAS_DLOPEN && !LJ_HAS_LOADLIBRARY && LJ_HAS_FFI)

#if LJ_ABI_WINARM64
#error "lj: Windows ARM64 requires the AArch64 backend and WinARM64 FFI; not implemented"
#endif

#if LJ_HAS_FFI && !(LJ_HAS_DLOPEN || LJ_HAS_LOADLIBRARY || LJ_FFI_STATIC_REGISTRY)
#error "lj: LJ_HAS_FFI requires a dynamic loader or the static wasm registry"
#endif
