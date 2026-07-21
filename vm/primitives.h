/*
 * primitives.h — Irreducible C primitives for lj VM.
 */
#ifndef LJ_PRIMITIVES_H
#define LJ_PRIMITIVES_H

#include "vm.h"

/* Register all __* primitives into vm->globals. */
void lj_primitives_init(LjVM *vm);

#endif /* LJ_PRIMITIVES_H */
