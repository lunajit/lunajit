// lj — the SysV AMD64 foreign-call trampoline and POSIX loader.
//
// The call stub is the tree's original one, unchanged: six integer registers
// loaded from iargs[0..5], eight vector registers from dargs[0..7], and al =
// nd for variadic callees.  ffiCallSysV64 adapts the shared positional
// CallArgs to that layout; only the placement is ABI-specific (PLAN.md §15.1).

#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#include "error.h"
#include "ffi.h"
#include "platform.h"

#if !LJ_HAS_FFI
#error "vm/ffi_sysv64.c is not part of a build without FFI (LJ_HAS_FFI=0)"
#endif
#if !LJ_ABI_SYSV64
#error "vm/ffi_sysv64.c is only for the SysV AMD64 ABI"
#endif
#if !LJ_HAS_DLOPEN
#error "vm/ffi_sysv64.c needs LJ_HAS_DLOPEN"
#endif

extern void ffiCall(void *fn, const uint64_t *iargs, const double *dargs,
                    uint64_t *out, long nd);

#if LJ_OS_MACOS
#define FFICALL_SYM "_ffiCall"
#else
#define FFICALL_SYM "ffiCall"
#endif

__asm__(
    ".text\n"
    ".globl " FFICALL_SYM "\n"
    FFICALL_SYM ":\n"
    "movq %rdi, %r10\n"        // fn
    "movq %r8, %rax\n"         // al = number of vector registers used
    "movq %rcx, %r11\n"        // out (kept on the stack across the call)
    // movq, not movsd: f32 arguments arrive as raw bits in the low 32.
    "movq 0(%rdx), %xmm0\n"
    "movq 8(%rdx), %xmm1\n"
    "movq 16(%rdx), %xmm2\n"
    "movq 24(%rdx), %xmm3\n"
    "movq 32(%rdx), %xmm4\n"
    "movq 40(%rdx), %xmm5\n"
    "movq 48(%rdx), %xmm6\n"
    "movq 56(%rdx), %xmm7\n"
    "movq 0(%rsi), %rdi\n"
    "movq 16(%rsi), %rdx\n"
    "movq 32(%rsi), %r8\n"
    "movq 40(%rsi), %r9\n"
    "movq 24(%rsi), %rcx\n"
    "movq 8(%rsi), %rsi\n"
    "pushq %r11\n"              // also aligns rsp to 16 for the call
    "call *%r10\n"
    "popq %r11\n"
    "movq %rax, 0(%r11)\n"
    "movsd %xmm0, 8(%r11)\n"
    "ret\n"
#if LJ_OS_LINUX || LJ_OS_ANDROID
    ".section .note.GNU-stack,\"\",@progbits\n"
    ".previous\n"   // back to .text: leaving the assembler in the note
                    // section corrupts everything compiled after this block
#endif
);

void ffiCallSysV64(void *fn, CallArgs *a) {
    uint64_t iargs[6] = { 0 };
    uint64_t dargs[8] = { 0 };
    long nd;
    ffiSplitArgs(a, 6, 8, iargs, dargs, &nd);
    ffiCall(fn, iargs, (const double *)dargs, a->out, nd);
}

// --- the POSIX loader -------------------------------------------------------

int ffiPlatformOpen(const char *name, void **handle) {
    void *h = NULL;
    if (!name || !strcmp(name, "c")) h = dlopen(NULL, RTLD_LAZY | RTLD_GLOBAL);
    if (!h && name) {
        h = dlopen(name, RTLD_LAZY | RTLD_GLOBAL);
        // A bare name like "m" is expanded to libm.so / libm.dylib; anything
        // with a path or an extension ("libm.so.6", "./x.dll") is used as-is.
        if (!h && !strchr(name, '/') && !strchr(name, '.')) {
            static const char *FORMS[] = { "lib%s.so", "lib%s.dylib", "%s.dll" };
            char buf[256];
            for (int i = 0; i < 3 && !h; i++) {
                snprintf(buf, sizeof buf, FORMS[i], name);
                h = dlopen(buf, RTLD_LAZY | RTLD_GLOBAL);
            }
        }
    }
    if (!h) return -1;
    *handle = h;
    return 0;
}

void *ffiPlatformSym(void *handle, const char *name,
                     const uint8_t *sig, int nargs) {
    (void)sig;
    (void)nargs;
    return dlsym(handle, name);
}
