/*
 * Layout oracle for the FFI parser/registry tests.
 *
 * Prints the host compiler's sizeof, _Alignof and offsetof for a declaration
 * matrix: scalar types, pointers, arrays, a union and nested structs.  The
 * output is line-oriented so a test can diff it against the layouts produced
 * by lj's own type parser:
 *
 *   type <name> size=<n> align=<n>
 *   offset <struct>.<field> <n>
 *
 * Bitfields, packed/aligned attributes and vectors are intentionally absent:
 * their layouts are target- and compiler-dependent, and the matrix grows only
 * when the corresponding parser tests do.
 *
 * Build: cc -O2 -std=c11 -o tests/ffi/native/layout tests/ffi/native/layout.c
 */

#include <stddef.h>
#include <stdint.h>
#include <stdio.h>

typedef struct {
    char c;
    int32_t i;
    double d;
} fx_inner;

typedef union {
    char c;
    int64_t i;
    double d;
} fx_union;

typedef struct {
    char tag;
    fx_inner inner;
    int32_t arr[3];
    void *ptr;
    fx_union u;
} fx_outer;

typedef uint64_t (*fx_binop_u64)(uint64_t, uint64_t);

static void type_line(const char *name, size_t size, size_t align) {
    printf("type %-24s size=%zu align=%zu\n", name, size, align);
}

#define TYPE_LINE(type) type_line(#type, sizeof(type), _Alignof(type))

#define OFFSET_LINE(struct_name, field) \
    printf("offset %s.%s %zu\n", #struct_name, #field, \
           offsetof(struct_name, field))

int main(void) {
    /* Scalars.  Sizes are the C ABI's, not a guess from the parser. */
    TYPE_LINE(char);
    TYPE_LINE(signed char);
    TYPE_LINE(unsigned char);
    TYPE_LINE(short);
    TYPE_LINE(unsigned short);
    TYPE_LINE(int);
    TYPE_LINE(unsigned int);
    TYPE_LINE(long);
    TYPE_LINE(unsigned long);
    TYPE_LINE(long long);
    TYPE_LINE(unsigned long long);
    TYPE_LINE(float);
    TYPE_LINE(double);
    TYPE_LINE(long double);
    TYPE_LINE(_Bool);

    /* Pointers, including a function pointer. */
    TYPE_LINE(void *);
    TYPE_LINE(char *);
    TYPE_LINE(int32_t *);
    TYPE_LINE(fx_binop_u64);

    /* Arrays. */
    TYPE_LINE(int32_t[3]);
    TYPE_LINE(char[7]);
    TYPE_LINE(double[2]);
    TYPE_LINE(fx_inner[2]);

    /* Aggregates. */
    TYPE_LINE(fx_inner);
    TYPE_LINE(fx_union);
    TYPE_LINE(fx_outer);

    OFFSET_LINE(fx_inner, c);
    OFFSET_LINE(fx_inner, i);
    OFFSET_LINE(fx_inner, d);

    OFFSET_LINE(fx_union, c);
    OFFSET_LINE(fx_union, i);
    OFFSET_LINE(fx_union, d);

    OFFSET_LINE(fx_outer, tag);
    OFFSET_LINE(fx_outer, inner);
    OFFSET_LINE(fx_outer, arr);
    OFFSET_LINE(fx_outer, ptr);
    OFFSET_LINE(fx_outer, u);

    return 0;
}
