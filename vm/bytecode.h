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
    FPREP, FLOOP
};

typedef struct { const uint8_t *p, *end; } Reader;

// Reads one proto (and its nested protos) from the stream.
Proto *readProto(Reader *r);

// Sets the chunk name (tracebacks) on a proto and every nested proto.
void tagProto(Proto *p, const char *name);
