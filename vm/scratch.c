// lj — the interpreter-only build's marshalling pool.
//
// The implementation is the shared fragment in scratch_impl.h; the JIT build
// gets the same definitions inside jitcall.c so jitRtCall and the pool stay in
// one translation unit.

#include <stdlib.h>

#include "error.h"
#include "scratch.h"
#include "scratch_impl.h"
