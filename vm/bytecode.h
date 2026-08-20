// lj — bytecode image reader.

#pragma once

#include <stdint.h>

#include "value.h"

// Must stay in the same order as Op in src/compiler/opcode.lua.
enum {
    MOVE, LOADK, GETTAB, SETTAB, GETFIELD, SETFIELD,
    NEWTAB, LEN, NOT, UNM, BNOT,
    ADD, SUB, MUL, DIV, IDIV, MOD, POW,
    BAND, BOR, BXOR, SHL, SHR, SAR,
    CONCAT, EQ, LT, LE, JMP, JF, CALL, RET,
    CLOSURE, GETUPV, SETUPV, CLOSE, VARARG, SETLIST,
    FPREP, FLOOP,
    // Constant-operand arithmetic: R[a] = R[b] <op> K[c].  The compiler
    // emits these instead of LOADK + <op> when the constant index fits the
    // byte field, so hot loops skip the per-iteration constant load.  K[0]
    // is nil, like LOADK; the handler falls back to the coerce/metamethod
    // path for non-number constants.
    ADDK, SUBK, MULK,
    // Numeric-safe loop back-edge: like FLOOP, but the compiler proved the
    // body never writes the loop state (R[a..a+2]), so the FPREP's coerced
    // numbers survive — the handler skips FLOOP's per-iteration type checks.
    FFLOOP,
    MODK
};

typedef struct { const uint8_t *p, *end; } Reader;

// Reads one proto (and its nested protos) from the stream.
Proto *readProto(Reader *r);

// Sets the chunk name (tracebacks) on a proto and every nested proto.
void tagProto(Proto *p, const char *name);
