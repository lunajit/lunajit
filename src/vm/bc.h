// Bytecode instruction format.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "core/obj.h"

// Bytecode instruction format, 32 bit wide, fields of 8 or 16 bit:
//
// +----+----+----+----+
// | B  | C  | A  | OP | Format ABC
// +----+----+----+----+
// |    D    | A  | OP | Format AD
// +--------------------
// MSB               LSB
//
// In-memory instructions are always stored in host byte order.

// Bias of jump targets.
#define BCBIAS_J 0x8000

// -- Instruction fields -------------------------------------------------------

static LJ_AINLINE BCReg bc_a(BCIns i) { return (i >> 8) & 0xff; }

static LJ_AINLINE BCReg bc_b(BCIns i) { return i >> 24; }

static LJ_AINLINE BCReg bc_c(BCIns i) { return (i >> 16) & 0xff; }

static LJ_AINLINE BCReg bc_d(BCIns i) { return i >> 16; }

static LJ_AINLINE ptrdiff_t bc_j(BCIns i) { return (ptrdiff_t)bc_d(i) - BCBIAS_J; }

static LJ_AINLINE void setbc_op(BCIns *p, uint32_t op) { ((uint8_t *)p)[0] = (uint8_t)op; }

static LJ_AINLINE void setbc_a(BCIns *p, BCReg a) { ((uint8_t *)p)[1] = (uint8_t)a; }

static LJ_AINLINE void setbc_b(BCIns *p, BCReg b) { ((uint8_t *)p)[3] = (uint8_t)b; }

static LJ_AINLINE void setbc_d(BCIns *p, BCReg d) { ((uint16_t *)p)[1] = (uint16_t)d; }

static LJ_AINLINE BCIns bcins_ad(uint32_t op, BCReg a, BCReg d) {
	return op | (a << 8) | (d << 16);
}

// Bytecode instruction definition. Order matters, see below.
//
// (name, filler, Amode, Bmode, Cmode or Dmode, metamethod)
//
// The opcode name suffixes specify the type for RB/RC or RD:
// V = variable slot
// S = string const
// N = number const
// P = primitive type (~itype)
// B = unsigned byte literal
// M = multiple args/results
// clang-format off
#define BCDEF(_) \
  /* Comparison ops. ORDER OPR. */ \
  _(ISLT,       var,    ___,    var,    lt) \
  _(ISGE,       var,    ___,    var,    lt) \
  _(ISLE,       var,    ___,    var,    le) \
  _(ISGT,       var,    ___,    var,    le) \
  \
  _(ISEQV,      var,    ___,    var,    eq) \
  _(ISNEV,      var,    ___,    var,    eq) \
  _(ISEQS,      var,    ___,    str,    eq) \
  _(ISNES,      var,    ___,    str,    eq) \
  _(ISEQN,      var,    ___,    num,    eq) \
  _(ISNEN,      var,    ___,    num,    eq) \
  _(ISEQP,      var,    ___,    pri,    eq) \
  _(ISNEP,      var,    ___,    pri,    eq) \
  \
  /* Unary test and copy ops. */ \
  _(ISTC,       dst,    ___,    var,    ___) \
  _(ISFC,       dst,    ___,    var,    ___) \
  _(IST,        ___,    ___,    var,    ___) \
  _(ISF,        ___,    ___,    var,    ___) \
  _(ISTYPE,     var,    ___,    lit,    idiv) \
  _(ISNUM,      var,    ___,    lit,    ___) \
  \
  /* Unary ops. */ \
  _(MOV,        dst,    ___,    var,    ___) \
  _(NOT,        dst,    ___,    var,    ___) \
  _(UNM,        dst,    ___,    var,    unm) \
  _(LEN,        dst,    ___,    var,    len) \
  \
  /* Binary ops. ORDER OPR. ORDER ARITH. VV last, POW must be next. */ \
  _(ADDVN,      dst,    var,    num,    add) \
  _(SUBVN,      dst,    var,    num,    sub) \
  _(MULVN,      dst,    var,    num,    mul) \
  _(DIVVN,      dst,    var,    num,    div) \
  _(MODVN,      dst,    var,    num,    mod) \
  \
  _(ADDNV,      dst,    var,    num,    add) \
  _(SUBNV,      dst,    var,    num,    sub) \
  _(MULNV,      dst,    var,    num,    mul) \
  _(DIVNV,      dst,    var,    num,    div) \
  _(MODNV,      dst,    var,    num,    mod) \
  \
  _(ADDVV,      dst,    var,    var,    add) \
  _(SUBVV,      dst,    var,    var,    sub) \
  _(MULVV,      dst,    var,    var,    mul) \
  _(DIVVV,      dst,    var,    var,    div) \
  _(MODVV,      dst,    var,    var,    mod) \
  \
  _(POW,        dst,    var,    var,    pow) \
  _(CAT,        dst,    rbase,  rbase,  concat) \
  \
  /* Constant ops. */ \
  _(KSTR,       dst,    ___,    str,    ___) \
  _(KCDATA,     dst,    ___,    cdata,  ___) \
  _(KSHORT,     dst,    ___,    lits,   ___) \
  _(KNUM,       dst,    ___,    num,    ___) \
  _(KPRI,       dst,    ___,    pri,    ___) \
  _(KNIL,       base,   ___,    base,   ___) \
  \
  /* Upvalue and function ops. */ \
  _(UGET,       dst,    ___,    uv,     ___) \
  _(USETV,      uv,     ___,    var,    ___) \
  _(USETS,      uv,     ___,    str,    ___) \
  _(USETN,      uv,     ___,    num,    ___) \
  _(USETP,      uv,     ___,    pri,    ___) \
  _(UCLO,       rbase,  ___,    jump,   ___) \
  _(FNEW,       dst,    ___,    func,   gc) \
  \
  /* Table ops. */ \
  _(TNEW,       dst,    ___,    lit,    gc) \
  _(TDUP,       dst,    ___,    tab,    gc) \
  _(GGET,       dst,    ___,    str,    index) \
  _(GSET,       var,    ___,    str,    newindex) \
  _(TGETV,      dst,    var,    var,    index) \
  _(TGETS,      dst,    var,    str,    index) \
  _(TGETB,      dst,    var,    lit,    index) \
  _(TGETR,      dst,    var,    var,    index) \
  _(TSETV,      var,    var,    var,    newindex) \
  _(TSETS,      var,    var,    str,    newindex) \
  _(TSETB,      var,    var,    lit,    newindex) \
  _(TSETM,      base,   ___,    num,    newindex) \
  _(TSETR,      var,    var,    var,    newindex) \
  \
  /* Calls and vararg handling. T = tail call. */ \
  _(CALLM,      base,   lit,    lit,    call) \
  _(CALL,       base,   lit,    lit,    call) \
  _(CALLMT,     base,   ___,    lit,    call) \
  _(CALLT,      base,   ___,    lit,    call) \
  _(ITERC,      base,   lit,    lit,    call) \
  _(ITERN,      base,   lit,    lit,    call) \
  _(VARG,       base,   lit,    lit,    ___) \
  _(ISNEXT,     base,   ___,    jump,   ___) \
  \
  /* Returns. */ \
  _(RETM,       base,   ___,    lit,    ___) \
  _(RET,        rbase,  ___,    lit,    ___) \
  _(RET0,       rbase,  ___,    lit,    ___) \
  _(RET1,       rbase,  ___,    lit,    ___) \
  \
  /* Loops and branches. I/J = interp/JIT, I/C/L = init/call/loop. */ \
  _(FORI,       base,   ___,    jump,   ___) \
  _(JFORI,      base,   ___,    jump,   ___) \
  \
  _(FORL,       base,   ___,    jump,   ___) \
  _(IFORL,      base,   ___,    jump,   ___) \
  _(JFORL,      base,   ___,    lit,    ___) \
  \
  _(ITERL,      base,   ___,    jump,   ___) \
  _(IITERL,     base,   ___,    jump,   ___) \
  _(JITERL,     base,   ___,    lit,    ___) \
  \
  _(LOOP,       rbase,  ___,    jump,   ___) \
  _(ILOOP,      rbase,  ___,    jump,   ___) \
  _(JLOOP,      rbase,  ___,    lit,    ___) \
  \
  _(JMP,        rbase,  ___,    jump,   ___) \
  \
  /* Bit operators. ORDER OPR. ORDER BIT. */ \
  _(BNOT,       dst,    ___,    var,    bnot) \
  _(BAND,       dst,    var,    var,    band) \
  _(BOR,        dst,    var,    var,    bor) \
  _(BXOR,       dst,    var,    var,    bxor) \
  _(BSHL,       dst,    var,    var,    shl) \
  _(BSHR,       dst,    var,    var,    shr) \
  _(BSAR,       dst,    var,    var,    sar) \
  \
  /* Function headers. I/J = interp/JIT, F/V/C = fixarg/vararg/C func. */ \
  _(FUNCF,      rbase,  ___,    ___,    ___) \
  _(IFUNCF,     rbase,  ___,    ___,    ___) \
  _(JFUNCF,     rbase,  ___,    lit,    ___) \
  _(FUNCV,      rbase,  ___,    ___,    ___) \
  _(IFUNCV,     rbase,  ___,    ___,    ___) \
  _(JFUNCV,     rbase,  ___,    lit,    ___) \
  _(FUNCC,      rbase,  ___,    ___,    ___) \
  _(FUNCCW,     rbase,  ___,    ___,    ___)
// clang-format on

// Bytecode opcode numbers.
typedef enum {
#define BCENUM(name, ma, mb, mc, mt) BC_##name,
	BCDEF(BCENUM)
#undef BCENUM
		BC__MAX
} BCOp;

static LJ_AINLINE BCOp bc_op(BCIns i) { return (BCOp)(i & 0xff); }

static_assert(BC_ISEQV + 1 == BC_ISNEV, "ORDER BC");
static_assert((BC_ISEQV ^ 1) == BC_ISNEV, "ORDER BC");
static_assert((BC_ISEQS ^ 1) == BC_ISNES, "ORDER BC");
static_assert((BC_ISEQN ^ 1) == BC_ISNEN, "ORDER BC");
static_assert((BC_ISEQP ^ 1) == BC_ISNEP, "ORDER BC");
static_assert((BC_ISLT ^ 1) == BC_ISGE, "ORDER BC");
static_assert((BC_ISLE ^ 1) == BC_ISGT, "ORDER BC");
static_assert((BC_ISLT ^ 3) == BC_ISGT, "ORDER BC");
static_assert(BC_IST - BC_ISTC == BC_ISF - BC_ISFC, "ORDER BC");
static_assert(BC_CALLT - BC_CALL == BC_CALLMT - BC_CALLM, "ORDER BC");
static_assert(BC_CALLMT + 1 == BC_CALLT, "ORDER BC");
static_assert(BC_RETM + 1 == BC_RET, "ORDER BC");
static_assert(BC_FORL + 1 == BC_IFORL, "ORDER BC");
static_assert(BC_FORL + 2 == BC_JFORL, "ORDER BC");
static_assert(BC_ITERL + 1 == BC_IITERL, "ORDER BC");
static_assert(BC_ITERL + 2 == BC_JITERL, "ORDER BC");
static_assert(BC_LOOP + 1 == BC_ILOOP, "ORDER BC");
static_assert(BC_LOOP + 2 == BC_JLOOP, "ORDER BC");
static_assert(BC_FUNCF + 1 == BC_IFUNCF, "ORDER BC");
static_assert(BC_FUNCF + 2 == BC_JFUNCF, "ORDER BC");
static_assert(BC_FUNCV + 1 == BC_IFUNCV, "ORDER BC");
static_assert(BC_FUNCV + 2 == BC_JFUNCV, "ORDER BC");

// An ISTYPE with one of these in the upper byte of D is no type check. Since
// other VMs don't know them, they change the version of a bytecode dump.
//
// Floor division is a DIV followed by an instruction which rounds down. The
// slow path of the DIV does both, so this one never sees anything else than a
// number and holds the destination of the metamethod.
enum {
	BCX_VARGT = 0xfe, // A = table of varargs. Low byte of D: numparams.
	BCX_IDIV = 0xff,  // A = floor(slot in the low byte of D).
	BCX__MIN = BCX_VARGT
};

static LJ_AINLINE bool bc_isx(BCIns i) { return bc_op(i) == BC_ISTYPE && bc_b(i) >= BCX__MIN; }

// Stack slots used by FORI/FORL, relative to operand A.
enum { FORL_IDX, FORL_STOP, FORL_STEP, FORL_EXT };

// Bytecode operand modes. ORDER BCMode
typedef enum {
	BCMnone,
	BCMdst,
	BCMbase,
	BCMvar,
	BCMrbase,
	BCMuv, // Mode A must be <= 7
	BCMlit,
	BCMlits,
	BCMpri,
	BCMnum,
	BCMstr,
	BCMtab,
	BCMfunc,
	BCMjump,
	BCMcdata,
	BCM_max
} BCMode;
#define BCM___ BCMnone

LJ_DATA const uint16_t lj_bc_mode[];

static LJ_AINLINE BCMode bcmode_a(BCOp op) { return (BCMode)(lj_bc_mode[op] & 7); }

static LJ_AINLINE BCMode bcmode_c(BCOp op) { return (BCMode)((lj_bc_mode[op] >> 7) & 15); }

// The metamethod of an instruction.
static LJ_AINLINE MMS bcmode_mm(BCOp op) { return (MMS)(lj_bc_mode[op] >> 11); }

#define BCMODE(name, ma, mb, mc, mm) (BCM##ma | (BCM##mb << 3) | (BCM##mc << 7) | (MM_##mm << 11)),
#define BCMODE_FF                    0

static LJ_AINLINE bool bc_isret(BCOp op) {
	return (op == BC_RETM || op == BC_RET || op == BC_RET0 || op == BC_RET1);
}
