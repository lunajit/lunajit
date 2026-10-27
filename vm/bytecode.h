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
    // Interpreter superinstructions (INTERP_PERF.md §B):
    //   CALLG a,k,shape: R[a] = _G[K[k]]; then CALL R[a],shape.
    //     shape = (nargs+1) | ((nres+1) << 4), both nibbles non-zero.
    //   CALL1 a,s,c: R[a+1] = R[s]; then CALL R[a],2,c.
    //   GETUPVFIELD a,up,k: R[a] = upvalue[up][K[k]].
    CALLG, CALL1, GETUPVFIELD,
    // Second wave:
    //   CALLG1 a,k,s: R[a] = _G[K[k]]; R[a+1] = R[s]; CALL a,2,2.
    //   CALLU a,up,shape: R[a] = upvalue[up]; CALL a,shape.
    //   CALLU1SUB a,up,c: c=(source | const<<4); R[a]=upvalue[up](R[source]-K[const]); 1/1.
    //   SELFCALL1 a,b,c: c=(method | arg<<4); SELF R[a],R[b],K[method]; R[a+2]=R[arg]; CALL 1/1.
    CALLG1, CALLU, CALLU1SUB, SELFCALL1,
    // Arithmetic/branch fusions (constant indexes packed in one byte):
    //   MODKADDK a,b,c: R[a] = R[b] % K[c&15] + K[c>>4]
    //   MULKMODK a,b,c: R[a] = (R[b] * K[c&15]) % K[c>>4]
    //   EQKJF a,b,off: R[a] = R[a] == K[b]; if false pc += off (signed 8)
    MODKADDK, MULKMODK, EQKJF,
    // ADDLOOP a,b,off: R[a] += R[b], then the numeric-for control at
    // R[a+1] (counter), R[a+2] (limit), R[a+3] (step); branch off if it loops.
    ADDLOOP,
    // TYPEEQ a,b,c: type(R[b]) == K[c&15] then branch c>>4 (forward, 1..15).
    // The global `type` is honored by the handler; the native case is inlined.
    TYPEEQ,
    // TABADD a,b,c: R[a] = R[a] + R[b][R[c]], with GETTAB then ADD semantics.
    TABADD,
    // CMPKJF for the lax branch shape when the comparison result is dead:
    //   LTK a,dst,k; JF a,off  -> LTKJF lhs,k,off
    //   LEK ...                -> LEKJF ...
    LTKJF, LEKJF,
    // MULSETTAB a,b,c: R[a][R[b]] = R[b] * K[c], with MUL then SETTAB semantics.
    MULSETTAB,
    // GETFIELD2 a,b,c: R[a] = R[b][K[c>>4]]; R[a+1] = R[c&15][K[c>>4]].
    GETFIELD2,
    // Loop-body fusions; packed fields require registers/consts <=15:
    //   MULSETTABLOOP a,b,c: R[a][R[b]]=R[b]*K[c&15]; FFLOOP base b, offset c>>4-8
    //   TABADDLOOP a,b,c: R[a]+=R[b][R[c&15]]; FFLOOP base a+1, offset c>>4-8
    //   MULKMODADDLOOP a,b,c: R[a]+=mod(R[b]*K[b>>4], K[c&15]); loop base a+1,
    //     offset (a>>4)-8; a low nibble is the sum register.
    MULSETTABLOOP, TABADDLOOP, MULKMODADDLOOP,
    // UPVADD a,up,k: R[a] = upvalue[up] + K[k]; upvalue[up] = R[a].
    // FIELDADD/FIELDMUL a,b,c: R[a] = two tables' K[c>>4] fields added/multiplied;
    // table2 is c&15.
    UPVADD, FIELDADD, FIELDMUL,
    // NEWTAB2 a,b,c: R[a] = { K[b>>4]=R[b&15], K[c>>4]=R[c&15] }.
    NEWTAB2,
    // CALL0 a,b,c: R[a] = R[b]; CALL a,1,c (zero arguments, c results+1).
    CALL0,
    // Not an opcode: the number of them.  Size every per-opcode array by this,
    // never by the last member's name.
    OP_COUNT
};

// The numbering is mirrored by hand in src/compiler/opcodes.lua,
// src/jit/opcode.lua and vm/prof.c's OP_NAMES.  Pin the values those copies
// assume so a renumbering fails the build instead of silently changing the
// bytecode format.  tests/opcode_numbers.test.lua checks the Lua copies and
// the profiler names against this enum.
_Static_assert(OP_COUNT == 82,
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
_Static_assert(CALLG == 57 && CALL1 == 58 && GETUPVFIELD == 59,
               "superinstruction numbering changed");
_Static_assert(CALLG1 == 60 && CALLU == 61 && CALLU1SUB == 62 && SELFCALL1 == 63,
               "second-wave superinstruction numbering changed");
_Static_assert(MODKADDK == 64 && MULKMODK == 65 && EQKJF == 66,
               "third-wave superinstruction numbering changed");
_Static_assert(ADDLOOP == 67, "ADDLOOP numbering changed");
_Static_assert(TYPEEQ == 68, "TYPEEQ numbering changed");
_Static_assert(TABADD == 69, "TABADD numbering changed");
_Static_assert(LTKJF == 70 && LEKJF == 71, "branch fusion numbering changed");
_Static_assert(MULSETTAB == 72, "MULSETTAB numbering changed");
_Static_assert(GETFIELD2 == 73, "GETFIELD2 numbering changed");
_Static_assert(MULSETTABLOOP == 74 && TABADDLOOP == 75 && MULKMODADDLOOP == 76,
               "loop fusion numbering changed");
_Static_assert(UPVADD == 77 && FIELDADD == 78 && FIELDMUL == 79,
               "value fusion numbering changed");
_Static_assert(NEWTAB2 == 80, "NEWTAB2 numbering changed");
_Static_assert(CALL0 == 81, "CALL0 numbering changed");
_Static_assert(OP_COUNT == CALL0 + 1, "OP_COUNT must follow CALL0");

typedef struct {
    const uint8_t *p, *end;
    // ljb3 shared string table: `pool` points at the first u16 length and
    // `poolEnd` just past the last string.  NULL for legacy ljb2 images.
    const uint8_t *pool, *poolEnd;
    uint16_t poolCount;
    int hasDebug;
    // Current proto nesting depth.  readProto recurses per nested proto, and an
    // image controls that count, so the reader caps it instead of letting a
    // 65k-deep constant tree exhaust the C stack.
    uint32_t depth;
} Reader;

// Reads a complete image: parses the ljb2/ljb3 header and string table, then
// reads the root proto and all of its nested protos.
Proto *readImage(const uint8_t *data, size_t size);

// Reads one proto (and its nested protos) from the stream.  Used by readImage;
// kept public for the existing image readers.
Proto *readProto(Reader *r);

// Sets the chunk name (tracebacks) on a proto and every nested proto.
void tagProto(Proto *p, const char *name);
