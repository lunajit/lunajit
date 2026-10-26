// lj — the AAPCS64 foreign-call trampoline and POSIX loader.
//
// AAPCS64 passes the first eight integer-class arguments in x0..x7 and the
// first eight floating-point arguments in d0..d7; there is no `al` analogue
// for variadic callees.  Returns come back in x0 (integer/pointer) and d0
// (float/double); a 32-bit return only defines w0, and the core masks it.
//
// The frame is one 32-byte push: x29/x30 at [sp] and the saved x19 at
// [sp, #16], which keeps SP 16-byte aligned (AAPCS64 requires that at every
// call).  x19 holds the out pointer across `blr` because x9..x15 are
// caller-saved; x16/x17 are veneer scratch and x18 is platform-reserved, so
// neither is used.
//
// ffiCallAAPCS64 adapts the shared positional CallArgs into the two register
// files this ABI loads (PLAN.md §15.1); a platform.h ABI mismatch is a build
// error, so an x86 build never assembles this unit.

#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#include "error.h"
#include "ffi.h"
#include "platform.h"

#if !LJ_HAS_FFI
#error "vm/ffi_aapcs64.c is not part of a build without FFI (LJ_HAS_FFI=0)"
#endif
#if !LJ_ABI_AAPCS64
#error "vm/ffi_aapcs64.c is the AAPCS64 trampoline; select another ABI unit"
#endif
#if !LJ_HAS_DLOPEN
#error "vm/ffi_aapcs64.c needs LJ_HAS_DLOPEN"
#endif

extern void ffiCallAAPCS64Raw(void *fn, const uint64_t *iargs,
                              const double *dargs, uint64_t *out, long nd);

#if LJ_OS_MACOS
#define FFICALL_SYM "_ffiCallAAPCS64Raw"
#else
#define FFICALL_SYM "ffiCallAAPCS64Raw"
#endif

__asm__(
    ".text\n"
    ".globl " FFICALL_SYM "\n"
    FFICALL_SYM ":\n"
    "stp x29, x30, [sp, #-32]!\n"
    "mov x29, sp\n"
    "str x19, [sp, #16]\n"
    "mov x19, x3\n"            // out, callee-saved across the call
    "mov x9, x0\n"             // fn
    "mov x11, x1\n"            // iargs
    "mov x12, x2\n"            // dargs
    // ldp, not ldr d: f32 arguments arrive as raw bits in the low 32.
    "ldp d0, d1, [x12]\n"
    "ldp d2, d3, [x12, #16]\n"
    "ldp d4, d5, [x12, #32]\n"
    "ldp d6, d7, [x12, #48]\n"
    "ldp x0, x1, [x11]\n"
    "ldp x2, x3, [x11, #16]\n"
    "ldp x4, x5, [x11, #32]\n"
    "ldp x6, x7, [x11, #48]\n"
    "blr x9\n"
    "str x0, [x19]\n"
    "str d0, [x19, #8]\n"
    "ldr x19, [sp, #16]\n"
    "ldp x29, x30, [sp], #32\n"
    "ret\n"
#if LJ_OS_LINUX || LJ_OS_ANDROID
    ".section .note.GNU-stack,\"\",@progbits\n"
    ".previous\n"   // back to .text: leaving the assembler in the note
                    // section corrupts everything compiled after this block
#endif
);

void ffiCallAAPCS64(void *fn, CallArgs *a) {
    uint64_t iargs[8] = { 0 };
    uint64_t dargs[8] = { 0 };
    long nd;
    ffiSplitArgs(a, 8, 8, iargs, dargs, &nd);
    // nd is the SysV `al`; AAPCS64 has no equivalent, so the unit ignores it.
    ffiCallAAPCS64Raw(fn, iargs, (const double *)dargs, a->out, nd);
}

// --- the POSIX loader -------------------------------------------------------

int ffiPlatformOpen(const char *name, void **handle) {
    void *h = NULL;
    if (!name || !strcmp(name, "c")) h = dlopen(NULL, RTLD_LAZY | RTLD_GLOBAL);
    if (!h && name) {
        h = dlopen(name, RTLD_LAZY | RTLD_GLOBAL);
        // A bare name like "m" is expanded to libm.so / libm.dylib; anything
        // with a path or an extension is used as-is.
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
