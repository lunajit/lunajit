/*
 * Native ABI fixture for lj's FFI tests.
 *
 * Compile into a shared library (`just ffi-fixture`) and load it from a test
 * chunk with `ffi.lib(path, defs)`.  The bodies are deliberately trivial and
 * allocation-free: every case is about how an argument or result crosses the
 * ABI, not about the work the function does.
 *
 * The 7/10-argument and mixed-argument functions exist to force stack
 * arguments on SysV x86-64 (6 integer / 8 SSE registers) and, for the 10
 * integer case, on AArch64 (8 integer registers).  The struct functions take
 * pointers; by-value aggregate calls are exercised once the call-plan work
 * lands.
 */

#include <stddef.h>
#include <stdint.h>

/* ---------------------------------------------------------------- scalars */

int32_t fx_add_i32(int32_t a, int32_t b) {
    return (int32_t)((uint32_t)a + (uint32_t)b);
}

uint32_t fx_add_u32(uint32_t a, uint32_t b) {
    return a + b;
}

int64_t fx_add_i64(int64_t a, int64_t b) {
    return (int64_t)((uint64_t)a + (uint64_t)b);
}

uint64_t fx_add_u64(uint64_t a, uint64_t b) {
    return a + b;
}

double fx_add_f64(double a, double b) {
    return a + b;
}

float fx_add_f32(float a, float b) {
    return a + b;
}

int64_t fx_i64_echo(int64_t value) {
    return value;
}

uint64_t fx_u64_echo(uint64_t value) {
    return value;
}

/* ---------------------------------------------------------------- stack args */

/* Seven integers: two beyond SysV's six integer registers. */
long fx_sum7(long a, long b, long c, long d, long e, long f, long g) {
    unsigned long sum = (unsigned long)a + (unsigned long)b + (unsigned long)c
        + (unsigned long)d + (unsigned long)e + (unsigned long)f
        + (unsigned long)g;
    return (long)sum;
}

/* Ten integers: four beyond SysV's six, two beyond AArch64's eight. */
long fx_sum10(long a, long b, long c, long d, long e,
              long f, long g, long h, long i, long j) {
    unsigned long sum = (unsigned long)a + (unsigned long)b + (unsigned long)c
        + (unsigned long)d + (unsigned long)e + (unsigned long)f
        + (unsigned long)g + (unsigned long)h + (unsigned long)i
        + (unsigned long)j;
    return (long)sum;
}

/*
 * Nine int/FP pairs.  SysV puts ints 6..8 and the last double on the stack;
 * AArch64 puts the last pair on the stack.  Summing in source order keeps the
 * result deterministic for small integral values.
 */
double fx_mixed_stack(int32_t i0, double d0, int32_t i1, double d1,
                      int32_t i2, double d2, int32_t i3, double d3,
                      int32_t i4, double d4, int32_t i5, double d5,
                      int32_t i6, double d6, int32_t i7, double d7,
                      int32_t i8, double d8) {
    double sum = (double)i0 + d0;
    sum += (double)i1 + d1;
    sum += (double)i2 + d2;
    sum += (double)i3 + d3;
    sum += (double)i4 + d4;
    sum += (double)i5 + d5;
    sum += (double)i6 + d6;
    sum += (double)i7 + d7;
    sum += (double)i8 + d8;
    return sum;
}

/* ---------------------------------------------------------------- structs */

typedef struct {
    double x;
    double y;
    double z;
} fx_point;

typedef struct {
    double w;
    double h;
} fx_rect;

double fx_point_sum(const fx_point *p) {
    return p->x + p->y + p->z;
}

double fx_point_dot(const fx_point *a, const fx_point *b) {
    return a->x * b->x + a->y * b->y + a->z * b->z;
}

double fx_rect_area(const fx_rect *r) {
    return r->w * r->h;
}

/* ---------------------------------------------------------------- pointers */

void *fx_null_ptr(void) {
    return NULL;
}

/* A strtoull-shaped exact return: decimal digits, unsigned wrap, 0 on a
 * non-digit prefix.  No errno, no allocation. */
uint64_t fx_parse_u64(const char *s) {
    uint64_t value = 0;
    if (!s) return 0;
    while (*s >= '0' && *s <= '9') {
        value = value * 10u + (uint64_t)(*s - '0');
        s++;
    }
    return value;
}

/* ---------------------------------------------------------------- callbacks */

typedef uint64_t (*fx_binop_u64)(uint64_t, uint64_t);

/* Calls a caller-supplied function pointer.  Lua-side callbacks are a later
 * phase; the C side exists so the address path can be tested independently. */
uint64_t fx_apply_u64(fx_binop_u64 fn, uint64_t a, uint64_t b) {
    return fn ? fn(a, b) : 0;
}
