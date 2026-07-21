/*
 * require.h — Module system for lj VM.
 *
 * Modules are pre-compiled bytecode embedded at build time.
 * require() looks up a module name in the embedded table, loads it,
 * executes it once, and caches the result.
 */
#ifndef LJ_REQUIRE_H
#define LJ_REQUIRE_H

#include "vm.h"
#include <stddef.h>
#include <stdint.h>

/* A registered module (bytecode embedded at build time) */
typedef struct {
    const char    *name;
    const uint8_t *bytecode;
    size_t         bytecode_len;
} LjModule;

/* Initialize the require system with the module table. */
void lj_require_init(LjVM *vm, const LjModule *modules, int num_modules);

/* The require() C function implementation (callable from Lua). */
LjValue lj_require_fn(int nargs, LjValue *args);

#endif /* LJ_REQUIRE_H */
