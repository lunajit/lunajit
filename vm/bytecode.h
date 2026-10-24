// lj — bytecode image reader and opcode numbering.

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
    // R[a] = R[b] <op> K[c].  K[0] is nil, like LOADK.
    ADDK, SUBK, MULK,
    // Like FLOOP, but the compiler proved the body never writes the loop state
    // R[a..a+2], so the handler skips FLOOP's per-iteration type checks.
    FFLOOP,
    MODK,
    // R[a] = R[b][K[c]] and R[a+1] = R[b]: a method call's two halves.
    SELF,
    // R[a][1..c] = R[b..b+c-1]: a table literal's positional prefix, with a
    // compile-time count.
    SETLISTK,
    // `R[a] { name = v, ... }`: R[a+1] = record(R[a], R[a+2..a+1+b], K[c]), with
    // the b field names NUL-separated in K[c].
    NEWREC,
    // Not an opcode: the number of them.  Size every per-opcode array by this,
    // never by the last member's name.
    OP_COUNT
};

typedef struct { const uint8_t *p, *end; } Reader;

// Reads one proto (and its nested protos) from the stream.
Proto *readProto(Reader *r);

// Sets the chunk name (tracebacks) on a proto and every nested proto.
void tagProto(Proto *p, const char *name);
