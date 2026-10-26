/* bench_ffi.c -- the shared native fixture for the FFI benchmark cases.
 *
 * Both lj and LuaJIT load this exact shared object, so a timing difference in a
 * case is the language/FFI implementation, never a different C body.  Keep
 * every function small and free of allocation: the benchmark measures the
 * Lua-side call path, not libc.
 *
 * Build:
 *   cc -O2 -fPIC -shared -o benchmarks/target/bench_ffi.so benchmarks/native/bench_ffi.c
 */

#include <stddef.h>
#include <stdint.h>
#include <string.h>

struct bf_pair {
    double x;
    double y;
};

void bf_noop(void) {
}

int32_t bf_add_i32(int32_t a, int32_t b) {
    return (int32_t)((uint32_t)a + (uint32_t)b);
}

uint64_t bf_add_u64(uint64_t a, uint64_t b) {
    return a + b;
}

double bf_add_f64(double a, double b) {
    return a + b;
}

int32_t bf_sum_i32(const int32_t *p, size_t n) {
    uint32_t sum = 0;
    for (size_t i = 0; i < n; i++)
        sum += (uint32_t)p[i];
    return (int32_t)sum;
}

double bf_dot_f64(const double *a, const double *b, size_t n) {
    double sum = 0;
    for (size_t i = 0; i < n; i++)
        sum += a[i] * b[i];
    return sum;
}

size_t bf_strlen(const char *s) {
    return strlen(s);
}

void *bf_memcpy(void *dst, const void *src, size_t n) {
    return memcpy(dst, src, n);
}

int32_t bf_pair_sum_ptr(const struct bf_pair *p) {
    return (int32_t)(p->x + p->y);
}

double bf_pair_dot_ptr(const struct bf_pair *a, const struct bf_pair *b) {
    return a->x * b->x + a->y * b->y;
}

/* LuaJIT-only: lj's FFI has no aggregate-by-value ABI and marks this
 * unsupported rather than silently passing the address. */
int32_t bf_pair_sum_val(struct bf_pair p) {
    return (int32_t)(p.x + p.y);
}

/* LuaJIT-only: needs a C->Lua callback. */
int32_t bf_apply(int32_t (*fn)(int32_t), int32_t x) {
    return fn(x);
}
