// lj — the RISC-V64 LP64D foreign-call trampoline and POSIX loader (Linux).
//
// LP64D passes up to eight integer-class arguments in a0-a7 and eight
// floating-point arguments in fa0-fa7; returns are in a0 (integer-class) and
// fa0 (floating-point).  The arena layout below is fixed and part of this
// unit's contract: i[] at 0, d[] at 64, out[] at 128, nd at 144.
//
// ffiCallRiscV64 adapts the shared positional CallArgs into that arena
// (PLAN.md §15.1).  RISC-V has no condition flags and no vector-argument count
// register (there is no `al` equivalent), so the raw stub is a plain register
// file load.  Variadic calls are not expressible through the current ffi.fn
// signature; when they are added, floating-point varargs on LP64D go in
// integer registers, not fa0-fa7 (§15.3).
//
// ffiCallRiscV64Raw is a leaf that must keep the caller's ra: jalr overwrites
// it, so the function saves ra and the arena pointer (s1, callee-saved) in a
// 16-byte frame.  sp is 16-byte aligned at every call, so the frame stays
// aligned.

#include <dlfcn.h>
#include <stdio.h>
#include <string.h>

#include "error.h"
#include "ffi.h"
#include "platform.h"

#if !LJ_HAS_FFI
#error "vm/ffi_riscv64.c is not part of a build without FFI (LJ_HAS_FFI=0)"
#endif
#if !LJ_ABI_RISCV64_LP64D
#error "vm/ffi_riscv64.c is only for the RISC-V LP64D ABI"
#endif
#if !LJ_ARCH_RISCV64
#error "vm/ffi_riscv64.c is only for RISC-V builds"
#endif
#if !LJ_HAS_DLOPEN
#error "vm/ffi_riscv64.c needs LJ_HAS_DLOPEN"
#endif

// The raw stub's arena: the two register files, both result registers, and the
// staged FP count (unused on this ABI, but kept so the layout type-checks).
typedef struct {
    uint64_t i[8];      // 0
    uint64_t d[8];      // 64 (raw FP bits)
    uint64_t out[2];    // 128
    int64_t  nd;        // 144
} RiscvCallArena;

extern void ffiCallRiscV64Raw(void *fn, RiscvCallArena *arena);

__asm__(
    ".text\n"
    ".globl ffiCallRiscV64Raw\n"
    ".type ffiCallRiscV64Raw, @function\n"
    "ffiCallRiscV64Raw:\n"
    "addi sp, sp, -16\n"
    "sd ra, 0(sp)\n"
    "sd s1, 8(sp)\n"
    "mv s1, a1\n"              // arena, kept across the call
    "mv t0, a0\n"              // fn
    "ld a0, 0(s1)\n"
    "ld a1, 8(s1)\n"
    "ld a2, 16(s1)\n"
    "ld a3, 24(s1)\n"
    "ld a4, 32(s1)\n"
    "ld a5, 40(s1)\n"
    "ld a6, 48(s1)\n"
    "ld a7, 56(s1)\n"
    "fld fa0, 64(s1)\n"
    "fld fa1, 72(s1)\n"
    "fld fa2, 80(s1)\n"
    "fld fa3, 88(s1)\n"
    "fld fa4, 96(s1)\n"
    "fld fa5, 104(s1)\n"
    "fld fa6, 112(s1)\n"
    "fld fa7, 120(s1)\n"
    "jalr t0\n"
    "sd a0, 128(s1)\n"
    "fsd fa0, 136(s1)\n"
    "ld ra, 0(sp)\n"
    "ld s1, 8(sp)\n"
    "addi sp, sp, 16\n"
    "ret\n"
    ".size ffiCallRiscV64Raw, .-ffiCallRiscV64Raw\n"
    ".section .note.GNU-stack,\"\",@progbits\n"
    ".previous\n"
);

void ffiCallRiscV64(void *fn, CallArgs *a) {
    RiscvCallArena arena = { { 0 }, { 0 }, { 0, 0 }, 0 };
    int ni = 0, nf = 0;
    for (int k = 0; k < a->nargs; k++) {
        if (a->cls[k] == FFI_CLS_INT) {
            if (ni == 8) fail("ffi: too many integer-class arguments (max 8)");
            arena.i[ni++] = a->arg[k];
        } else {
            if (nf == 8) fail("ffi: too many floating-point arguments (max 8)");
            // LP64D passes a scalar float NaN-boxed in an FP register: the
            // upper 32 bits are ones, so a single-precision operation sees a
            // valid single rather than a canonical NaN.  Double arguments are
            // already full-width.
            uint64_t bits = a->arg[k];
            if (a->cls[k] == FFI_CLS_FP32) bits |= 0xFFFFFFFF00000000ULL;
            arena.d[nf++] = bits;
        }
    }
    arena.nd = nf;
    ffiCallRiscV64Raw(fn, &arena);
    a->out[0] = arena.out[0];
    a->out[1] = arena.out[1];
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
