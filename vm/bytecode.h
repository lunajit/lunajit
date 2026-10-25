// lj — bytecode image reader and opcode numbering.

#pragma once

#include <stddef.h>
#include <stdint.h>

#include "value.h"

// Must stay in the same order as Op in src/compiler/opcodes.lua.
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
    // R[a] = R[b] <cmp> K[c]: the comparison forms with the right operand in
    // the constant pool, so `x == nil` or `i < 100` needs no LOADK.  Index 0
    // is nil, like LOADK.
    EQK, LTK, LEK,
    // Generic-for fusion (B3).  TFORCALL collapses `MOVE;MOVE;MOVE;CALL;
    // MOVE;MOVE(;...)` into one op: R[a+2] = R[b] (the control value is the
    // previous call's first result, seeded with a MOVE before the loop), then
    // R[b..b+c-1] = R[a](R[a+1], R[a+2]).  JNIL ends the loop when that first
    // result is nil: pc += b (WIDE, signed).  Together they replace the
    // ten-op generic-for iteration, preserving call/closure/native/__call
    // semantics because TFORCALL runs the same call paths CALL does.
    TFORCALL, JNIL,
    // Fusion opcodes emitted by optimize.lua for the embedded bundles.
    GETUPVSELF, GETUPV2, JT, MOVE2,
    // Not an opcode: the number of them.  Size every per-opcode array by this,
    // never by the last member's name.
    OP_COUNT
};

// The numbering is mirrored by hand in src/compiler/opcodes.lua,
// src/jit/opcode.lua and vm/prof.c's OP_NAMES.  Pin the values those copies
// assume so a renumbering fails the build instead of silently changing the
// bytecode format.  tests/opcode_numbers.test.lua checks the Lua copies and
// the profiler names against this enum.
_Static_assert(OP_COUNT == 57,
               "opcode count changed: update src/compiler/opcodes.lua, "
               "src/jit/opcode.lua and vm/prof.c");
_Static_assert(MOVE == 0, "MOVE must stay opcode 0");
_Static_assert(RET == 31, "RET must stay opcode 31");
_Static_assert(FPREP == 38 && FLOOP == 39, "FPREP/FLOOP must stay opcodes 38/39");
_Static_assert(FFLOOP == 43, "FFLOOP must stay opcode 43");
_Static_assert(SELF == 45 && SETLISTK == 46 && NEWREC == 47,
               "SELF/SETLISTK/NEWREC must stay opcodes 45/46/47");
_Static_assert(EQK == 48 && LTK == 49 && LEK == 50,
               "EQK/LTK/LEK must stay opcodes 48/49/50");
_Static_assert(TFORCALL == 51 && JNIL == 52,
               "TFORCALL/JNIL must stay opcodes 51/52");
_Static_assert(GETUPVSELF == 53 && GETUPV2 == 54 && JT == 55 && MOVE2 == 56,
               "fusion opcode numbering changed");
_Static_assert(OP_COUNT == MOVE2 + 1, "OP_COUNT must directly follow MOVE2");

typedef struct {
    const uint8_t *p, *end;
    // ljb3 shared string table: `pool` points at the first u16 length and
    // `poolEnd` just past the last string.  NULL for legacy ljb2 images.
    const uint8_t *pool, *poolEnd;
    uint16_t poolCount;
    int hasDebug;
} Reader;

// Reads a complete image: parses the ljb2/ljb3 header and string table, then
// reads the root proto and all of its nested protos.
Proto *readImage(const uint8_t *data, size_t size);

// Reads one proto (and its nested protos) from the stream.  Used by readImage;
// kept public for the existing image readers.
Proto *readProto(Reader *r);

// Sets the chunk name (tracebacks) on a proto and every nested proto.
void tagProto(Proto *p, const char *name);
