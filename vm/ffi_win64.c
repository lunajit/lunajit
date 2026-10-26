// lj — the Win64 foreign-call trampoline, the Windows loader, and the CRT
// symbol wrappers the eager standard library needs.
//
// Win64 differs from SysV in ways a mechanical register swap cannot express:
// the first four argument *positions* go to rcx/rdx/r8/r9 or xmm0-3, every call
// reserves 32 bytes of shadow space, and rbx/rbp/rdi/rsi/r12-r15 plus
// xmm6-xmm15 are callee-saved.  The trampoline below uses only volatile
// registers for argument passing and saves the two nonvolatile registers it
// needs.  It also assumes the stack is 16-byte aligned at the call, as the ABI
// requires.
//
// UCRT/msvcrt do not universally export fdopen, getline, memmem, isatty,
// _fseeki64/_ftelli64 under the names the standard library binds, so this unit
// registers wrappers ahead of the CRT modules (PLAN.md §13.1, §15.4).

#include <stdarg.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <io.h>

#define WIN32_LEAN_AND_MEAN
#include <windows.h>
// lj's value.h owns TRUE/FALSE (NaN-boxed booleans); windows.h's macro
// versions would rewrite them in every later header.
#undef TRUE
#undef FALSE

#include "error.h"
#include "ffi.h"
#include "platform.h"

#if !LJ_HAS_FFI
#error "vm/ffi_win64.c is not part of a build without FFI (LJ_HAS_FFI=0)"
#endif
#if !LJ_ABI_WIN64
#error "vm/ffi_win64.c is only for the Win64 x86-64 ABI"
#endif

#define LJ_STR2(x) #x
#define LJ_STR(x) LJ_STR2(x)
#define LJ_CLS_BASE LJ_STR(FFI_CLS_OFF)

// void ffiCallWin64(void *fn, CallArgs *a)
//
// rcx = fn, rdx = CallArgs*.  Layout constants come from ffi.h and are
// static-asserted in ffi_core.c.  The frame:
//   rbx    = CallArgs* (callee-saved, needed for the result store)
//   r12    = bytes allocated for shadow space + stack arguments
//   r10    = fn (volatile, live only up to the call)
//   r11d   = nargs (live only up to the call)
// Stack at the call: [rsp..rsp+31] shadow space, [rsp+32...] arguments 5..N.
__asm__(
    ".text\n"
    ".globl ffiCallWin64\n"
    "ffiCallWin64:\n"
    "pushq %rbx\n"
    "pushq %r12\n"
    "subq $8, %rsp\n"              // 16-byte aligned for the call
    "movq %rdx, %rbx\n"
    "movq %rcx, %r10\n"
    "movl " LJ_STR(FFI_NARGS_OFF) "(%rbx), %r11d\n"
    "xorl %r12d, %r12d\n"
    "movl %r11d, %eax\n"
    "subl $4, %eax\n"              // number of stack arguments
    "jle .Llj_only_shadow\n"
    "leal 32(,%rax,8), %ecx\n"     // shadow + stack, rounded to 16
    "addl $15, %ecx\n"
    "andl $-16, %ecx\n"
    "movq %rcx, %r12\n"
    "subq %r12, %rsp\n"
    "xorl %edx, %edx\n"
    ".Llj_stack_loop:\n"
    "leaq 4(%rdx), %rcx\n"
    "movq (%rbx,%rcx,8), %rcx\n"
    "movq %rcx, 32(%rsp,%rdx,8)\n"
    "incl %edx\n"
    "cmpl %eax, %edx\n"
    "jl .Llj_stack_loop\n"
    "jmp .Llj_args\n"
    ".Llj_only_shadow:\n"
    "movq $32, %r12\n"
    "subq $32, %rsp\n"
    ".Llj_args:\n"
    // Position 0 -> rcx / xmm0.
    "cmpl $0, %r11d\n"
    "jle .Llj_call\n"
    "cmpb $0, " LJ_CLS_BASE "(%rbx)\n"
    "jne .Llj_f0\n"
    "movq 0(%rbx), %rcx\n"
    "jmp .Llj_a1\n"
    ".Llj_f0:\n"
    "movq 0(%rbx), %xmm0\n"
    "movq 0(%rbx), %rcx\n"      // vararg duplication (MS x64 ABI)
    ".Llj_a1:\n"
    // Position 1 -> rdx / xmm1.
    "cmpl $1, %r11d\n"
    "jle .Llj_call\n"
    "cmpb $0, " LJ_CLS_BASE "+1(%rbx)\n"
    "jne .Llj_f1\n"
    "movq 8(%rbx), %rdx\n"
    "jmp .Llj_a2\n"
    ".Llj_f1:\n"
    "movq 8(%rbx), %xmm1\n"
    "movq 8(%rbx), %rdx\n"
    ".Llj_a2:\n"
    // Position 2 -> r8 / xmm2.
    "cmpl $2, %r11d\n"
    "jle .Llj_call\n"
    "cmpb $0, " LJ_CLS_BASE "+2(%rbx)\n"
    "jne .Llj_f2\n"
    "movq 16(%rbx), %r8\n"
    "jmp .Llj_a3\n"
    ".Llj_f2:\n"
    "movq 16(%rbx), %xmm2\n"
    "movq 16(%rbx), %r8\n"
    ".Llj_a3:\n"
    // Position 3 -> r9 / xmm3.
    "cmpl $3, %r11d\n"
    "jle .Llj_call\n"
    "cmpb $0, " LJ_CLS_BASE "+3(%rbx)\n"
    "jne .Llj_f3\n"
    "movq 24(%rbx), %r9\n"
    "jmp .Llj_call\n"
    ".Llj_f3:\n"
    "movq 24(%rbx), %xmm3\n"
    "movq 24(%rbx), %r9\n"
    ".Llj_call:\n"
    "call *%r10\n"
    "movq %rax, " LJ_STR(FFI_OUT_OFF) "(%rbx)\n"
    "movsd %xmm0, " LJ_STR(FFI_OUT_OFF) "+8(%rbx)\n"
    "addq %r12, %rsp\n"
    "addq $8, %rsp\n"
    "popq %r12\n"
    "popq %rbx\n"
    "ret\n"
);

// --- CRT wrappers -----------------------------------------------------------

static FILE *lj_fdopen(int fd, const char *mode) {
    return _fdopen(fd, mode);
}

static int64_t lj_getline(char **lineptr, size_t *n, FILE *stream) {
    if (!lineptr || !n || !stream) return -1;
    size_t cap = *n, len = 0;
    char *buf = *lineptr;
    if (!buf || cap == 0) {
        cap = 128;
        buf = malloc(cap);
        if (!buf) return -1;
        *lineptr = buf;
        *n = cap;
    }
    int c;
    while ((c = fgetc(stream)) != EOF) {
        if (len + 2 > cap) {
            size_t ncap = cap * 2;
            char *grown = realloc(buf, ncap);
            if (!grown) return -1;
            buf = grown;
            cap = ncap;
            *lineptr = buf;
            *n = cap;
        }
        buf[len++] = (char)c;
        if (c == '\n') break;
    }
    if (len == 0) return -1;
    buf[len] = '\0';
    return (int64_t)len;
}

static void *lj_memmem(const void *haystack, size_t hlen,
                       const void *needle, size_t nlen) {
    if (nlen == 0) return (void *)haystack;
    if (nlen > hlen) return NULL;
    const unsigned char *h = haystack, *n = needle;
    for (size_t i = 0; i <= hlen - nlen; i++)
        if (h[i] == n[0] && memcmp(h + i, n, nlen) == 0)
            return (void *)(h + i);
    return NULL;
}

static int lj_isatty(int fd) {
    return _isatty(fd);
}

// ftell/fseek take a 32-bit long on Windows.  The stdlib binds the 64-bit
// forms, so use UCRT's explicitly sized equivalents rather than letting a
// negative or large offset wrap through the 32-bit ABI.
static int64_t lj_ftell(FILE *stream) {
    return _ftelli64(stream);
}

static int lj_fseek(FILE *stream, int64_t offset, int whence) {
    return _fseeki64(stream, offset, whence);
}

static int64_t lj_llabs(int64_t value) {
    return value < 0 ? -value : value;
}

// mingw headers inline the C99 name onto __mingw_vsnprintf (or UCRT's own),
// so the wrapper does not depend on which DLL exports it.
static int lj_snprintf(char *buf, size_t size, const char *fmt, ...) {
    va_list ap;
    va_start(ap, fmt);
    int n = vsnprintf(buf, size, fmt, ap);
    va_end(ap);
    return n;
}

typedef struct {
    const char *name;
    void *addr;
} FfiCrtSym;

static const FfiCrtSym crtSyms[] = {
    { "fdopen", (void *)lj_fdopen },
    { "getline", (void *)lj_getline },
    { "memmem", (void *)lj_memmem },
    { "isatty", (void *)lj_isatty },
    { "ftell", (void *)lj_ftell },
    { "fseek", (void *)lj_fseek },
    { "llabs", (void *)lj_llabs },
    { "snprintf", (void *)lj_snprintf },
};

static void *crtLookup(const char *name) {
    for (size_t i = 0; i < sizeof crtSyms / sizeof crtSyms[0]; i++)
        if (!strcmp(crtSyms[i].name, name)) return crtSyms[i].addr;
    return NULL;
}

// The process namespace: the exe's own exports (none today), then the CRT and
// the process module.  LoadLibraryA is idempotent per DLL.
static void *processLookup(const char *name) {
    void *p = crtLookup(name);
    if (p) return p;
    static const char *MODULES[] = { "ucrtbase.dll", "msvcrt.dll", "kernel32.dll" };
    HMODULE exe = GetModuleHandleA(NULL);
    if (exe) {
        p = (void *)(uintptr_t)GetProcAddress(exe, name);
        if (p) return p;
    }
    for (size_t i = 0; i < sizeof MODULES / sizeof MODULES[0]; i++) {
        HMODULE m = GetModuleHandleA(MODULES[i]);
        if (!m) m = LoadLibraryA(MODULES[i]);
        if (!m) continue;
        p = (void *)(uintptr_t)GetProcAddress(m, name);
        if (p) return p;
    }
    return NULL;
}

// --- the Windows loader -----------------------------------------------------

int ffiPlatformOpen(const char *name, void **handle) {
    if (!name || !strcmp(name, "c")) {
        *handle = NULL;   // the process namespace, resolved by processLookup
        return 0;
    }
    HMODULE h = LoadLibraryA(name);
    if (!h && !strchr(name, '/') && !strchr(name, '\\') && !strchr(name, '.')) {
        char buf[256];
        snprintf(buf, sizeof buf, "%s.dll", name);
        h = LoadLibraryA(buf);
    }
    if (!h) return -1;
    *handle = (void *)h;
    return 0;
}

void *ffiPlatformSym(void *handle, const char *name,
                     const uint8_t *sig, int nargs) {
    (void)sig;   // the Win64 loader resolves names, it does not re-type them
    (void)nargs;
    if (!handle) return processLookup(name);
    return (void *)(uintptr_t)GetProcAddress((HMODULE)handle, name);
}
