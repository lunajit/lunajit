// lj — the shared marshalling pool (see scratchEnter in jitruntime.c).

#pragma once

#include "value.h"

typedef struct Scratch { Value args[REGS], out[REGS]; } Scratch;

// A slab for the current nesting depth, released by scratchLeave with the slab
// scratchEnter returned.
Scratch *scratchEnter(void);
void scratchLeave(Scratch *scratch);
