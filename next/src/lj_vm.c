/*
** Bytecode interpreter.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
**
** Every opcode has one body, which is compiled in one of two shapes:
**
** - Tail shape: every opcode is a function, which ends with a tail call to
**   the handler of the next instruction. The VM state lives in argument
**   registers. Needs a compiler with musttail and preserve_none.
**
** - Switch shape: every opcode is a case of one big switch. It is compiled
**   twice: the fast copy never looks at hooks and the hook copy checks for
**   them before every instruction. This file includes itself for the latter.
**   The fast copy leaves for the hook copy after calls, slow paths and in all
**   loops, if any hook has been set.
**
** Conventions for all handlers:
** - PC points after the current instruction, RD holds the D operand.
** - Function headers get BASE = new base and RD = nargs+1. The frame link
**   (PC of the caller or frame type and delta) is in BASE[-1].
** - Slow paths which may throw, collect garbage or run a hook must store
**   BASE to L->base and PC to the C frame. The Lua stack may be reallocated.
*/

#ifndef VM_HOOKCOPY

#define lj_vm_c
#define LUA_CORE

#include <math.h>

#include "lj_obj.h"
#include "lj_gc.h"
#include "lj_err.h"
#include "lj_buf.h"
#include "lj_str.h"
#include "lj_tab.h"
#include "lj_func.h"
#include "lj_meta.h"
#include "lj_state.h"
#include "lj_frame.h"
#include "lj_bc.h"
#include "lj_ff.h"
#include "lj_dispatch.h"
#if LJ_HASFFI
#include "lj_ctype.h"
#include "lj_cdata.h"
#include "lj_ccallback.h"
#endif
#include "lj_strfmt.h"
#include "lj_vm.h"

/* List of fast functions with a handler. */
#include "lj_bcdef.h"

#define VM_COLD		__attribute__((cold, noinline))

/* -- Operand and tag handling -------------------------------------------- */

typedef uintptr_t VMOpnd;

#define VMARGS \
  TValue *base, const BCIns *pc, const TValue *kbase, \
  const ASMFunction *disp, lua_State *L, VMOpnd ra, VMOpnd rd

#define VMSLOWARGS \
  lua_State *L, TValue *base, const BCIns *pc, const TValue *kbase, VMOpnd rd

#define TAGV(t)		((uint64_t)(int64_t)(int32_t)(t) << 47)
#define PTRV(v)		((uintptr_t)((v) & LJ_GCVMASK))
#define NILV		((uint64_t)(int64_t)-1)
#define PRIV(i)		(~((uint64_t)(i) << 47))

#define TABV(v)		(&((GCobj *)PTRV(v))->tab)
#define STRV(v)		(&((GCobj *)PTRV(v))->str)
#define FUNCV(v)	(&((GCobj *)PTRV(v))->fn)

#if LJ_TARGET_WASM

/*
** Only the upper 32 bits of a value hold the tag, since pointers have 32 bits.
** Constants with 32 bits are part of the machine code. But V8 keeps all other
** constants in registers and loads them again for every instruction. So these
** must be loaded from memory where they are used.
*/
#define TAGHI(t)	((uint32_t)(t) << 15)
#define VALHI(v)	((uint32_t)((v) >> 32))
#define TAGOF(v)	((uint32_t)((int32_t)VALHI(v) >> 15))
#define ISNUMV(v)	(VALHI(v) < TAGHI(LJ_TISNUM))
#define ISTRUTHY(v)	(VALHI(v) < TAGHI(LJ_TFALSE))

static const volatile uint64_t vm_tagv[] = {
  TAGV(~0u), TAGV(~1u), TAGV(~2u), TAGV(~3u), TAGV(~4u), TAGV(~5u), TAGV(~6u),
  TAGV(~7u), TAGV(~8u), TAGV(~9u), TAGV(~10u), TAGV(~11u), TAGV(~12u)
};
static const volatile double vm_tobitbias = 6755399441055744.0;
#define TOBITBIAS	vm_tobitbias
#define MKV(p, t)	((uint64_t)(uintptr_t)(p) | vm_tagv[~(t)])

/* V must be an lvalue. */
#define GETOBJ(type, var, v, t, fail) \
  const TValue *var##_ = (const TValue *)&(v); \
  if (LJ_UNLIKELY(var##_->u32.hi != TAGHI(t))) fail; \
  type *var = (type *)(uintptr_t)var##_->u32.lo

/* Compare key of node with string. K is unused. */
#define ISKEY(node, k, s) \
  (((node)->key.u64 ^ (uint64_t)(uintptr_t)(s)) == TAGV(LJ_TSTR))

#define NOTNUM1(a)	((a).u32.hi >= TAGHI(LJ_TISNUM))
#define NOTNUM2(a, b)	(NOTNUM1(a) || NOTNUM1(b))
#define NOTNUMK(a, k)	NOTNUM1(a)
#define NUMNE(a, b)	((a) != (b))
#define NUMLT(a, b)	((a) < (b))
#define NUMLE(a, b)	((a) <= (b))
#define NUMNEG(o)	(-(o).n)

/* Check tags in memory first, then load the numbers. */
#define LOADNUM2(x, y, xp, yp, fail) \
  const TValue *x##_ = (xp), *y##_ = (yp); \
  double x, y; \
  if (LJ_UNLIKELY(NOTNUM1(*x##_))) fail; \
  if (LJ_UNLIKELY(NOTNUM1(*y##_))) fail; \
  x = x##_->n; y = y##_->n

#else

#define TAGOF(v)	((uint32_t)((int64_t)(v) >> 47))
#define ISNUMV(v)	(TAGOF(v) < LJ_TISNUM)
#define ISTRUTHY(v)	(TAGOF(v) < LJ_TISTRUECOND)
#define TOBITBIAS	6755399441055744.0  /* 2^52 + 2^51 */
#define MKV(p, t)	((uint64_t)(uintptr_t)(p) | TAGV(t))

/* Pointer if the tag matches, otherwise some value with bits above 47 set. */
#define GETOBJ(type, var, v, t, fail) \
  uint64_t var##_ = (v) ^ TAGV(t); \
  if (LJ_UNLIKELY((var##_ >> 47) != 0)) fail; \
  type *var = (type *)(uintptr_t)var##_

/* Compare key of node with string. */
#define KEYDEF(k, s)	uint64_t k = MKV((s), LJ_TSTR)
#define ISKEY(node, k, s)	((node)->key.u64 == (k))

/* Every tagged value is a NaN. Slow paths have to look again for real NaNs. */
#define NOTNUM1(a)	__builtin_isnan((a).n)
#define NOTNUM2(a, b)	__builtin_isunordered((a).n, (b).n)
#define NOTNUMK(a, k)	__builtin_isunordered((a).n, k)

/* The operands are ordered. Phrased to reuse the flags of the check. */
#define NUMNE(a, b)	__builtin_islessgreater(a, b)
#define NUMLT(a, b)	(!((a) >= (b)))
#define NUMLE(a, b)	(!((a) > (b)))
#define NUMNEG(o)	(((TValue){ .u64 = (o).u64 ^ U64x(80000000,00000000) }).n)

#define LOADNUM2(x, y, xp, yp, fail) \
  double x = (xp)->n, y = (yp)->n; \
  if (LJ_UNLIKELY(__builtin_isunordered(x, y))) fail

#endif

#define GETTAB(var, v, fail)	GETOBJ(GCtab, var, v, LJ_TTAB, fail)
#define GETSTRG(var, v, fail)	GETOBJ(GCstr, var, v, LJ_TSTR, fail)
#define GETFUNC(var, v, fail)	GETOBJ(GCfunc, var, v, LJ_TFUNC, fail)

#define CURFUNC()	FUNCV(base[-2].u64)
#define FUNCPC(fn)	(mref((fn)->c.pc, const BCIns))
#define FRAMEPC(b)	((const BCIns *)(uintptr_t)(b)[-1].u64)
#define PC_OP(p)	(((const uint8_t *)(p))[-4])
#define PC_RA(p)	(((const uint8_t *)(p))[-3])
#define PC_RB(p)	(((const uint8_t *)(p))[-1])
#define PC_RC(p)	(((const uint8_t *)(p))[-2])
#define PC_RD(p)	(((const uint16_t *)(p))[-1])
#define JMP_RD(p)	(((const uint16_t *)(p))[1])

#define PROTOK(pt)	(mref((pt)->k, const TValue))
#define PCPROTO(pc)	((GCproto *)((char *)(uintptr_t)(pc) - sizeof(GCproto)))
#define FUNCK(fn)	PROTOK(PCPROTO(FUNCPC(fn)))
#define SETKBASE()	(kbase = FUNCK(CURFUNC()))

/* GC constants are below KBASE at index ~i. This way of writing it needs
** less code.
*/
static LJ_AINLINE void *vm_kgc(const TValue *kbase, VMOpnd i)
{
  return ((void *const *)kbase - 1)[-(intptr_t)i];
}

#define KSTR(i)		((GCstr *)vm_kgc(kbase, (i)))

/* Fast functions return without reloading KBASE. It must be set for the Lua
** function below, if the frame of the caller has been replaced or was lost.
*/
static LJ_AINLINE const TValue *vm_kbase_below(TValue *base,
					       const TValue *kbase)
{
  const BCIns *link = FRAMEPC(base);
  if (((uintptr_t)link & FRAME_TYPE) == FRAME_LUA)
    kbase = FUNCK(FUNCV(base[-(ptrdiff_t)PC_RA(link) - 4].u64));
  return kbase;
}

static LJ_AINLINE void vm_savepc(lua_State *L, const BCIns *pc)
{
  setcframe_pc(cframe_raw(L->cframe), pc);
}

static LJ_AINLINE int32_t vm_num2int(double n)
{
  return lj_vm_num2int(n);
}

/* Convert to integer. Any other result is fine if N is not an integer. */
static LJ_AINLINE int32_t vm_num2idx(double n)
{
#if LJ_TARGET_WASM
  return __builtin_wasm_trunc_saturate_s_i32_f64(n);
#else
  return lj_vm_num2int(n);
#endif
}

static LJ_AINLINE uint32_t vm_num2bit(double n)
{
  TValue tv;
  tv.n = n + TOBITBIAS;
  return tv.u32.lo;
}

#if LJ_TARGET_ARM64
#define vm_ldexp(x, y)	ldexp((x), vm_num2int((y)))
#else
/* Same as the x87 fscale instruction, which LuaJIT uses on x64. */
static LJ_NOINLINE double vm_ldexp(double x, double y)
{
  if (LJ_LIKELY(fabs(y) < 65536.0)) return ldexp(x, (int)y);
  if (y != y) return x + y;
  if (isinf(y)) return y > 0 ? x * y : x * 0.0;
  return ldexp(x, y > 0 ? 65536 : -65536);
}
#endif

static LJ_AINLINE double vm_modfloor(double a, double b)
{
  return a - lj_vm_floor(a/b)*b;
}

static LJ_AINLINE cTValue *vm_tab_getint(GCtab *t, int32_t i)
{
  return (uint32_t)i < t->asize ? arrayslot(t, i) :
				   t->hmask ? lj_tab_getinth(t, i) : NULL;
}

/* -- Slow paths ---------------------------------------------------------- */

/*
** Slow paths complete the current instruction. They return the PC of the
** next instruction with the current base in L->base. Or they return NULL,
** if a function needs to be called: then L->base is the new base, L->top the
** end of the arguments and the frame link has already been stored.
*/

/* Prepare a call to the function below NB. OBASE is the base of the caller. */
static const BCIns *vm_docall(lua_State *L, TValue *obase, TValue *nb,
			      MSize nargs, uint64_t link)
{
  if (LJ_UNLIKELY(!tvisfunc(nb-2))) {
    L->base = obase;
    vm_savepc(L, (const BCIns *)(uintptr_t)link);
    lj_meta_call(L, nb-2, nb+nargs);
    nargs++;
  }
  nb[-1].u64 = link;
  L->base = nb;
  L->top = nb + nargs;
  return NULL;
}

/* Call metamethod. The continuation has already been stored. */
static const BCIns *vm_callmeta(lua_State *L, const BCIns *pc, TValue *nb,
				MSize nargs)
{
  TValue *base = L->base;
  nb[-3].u64 = (uint64_t)(uintptr_t)pc;
  return vm_docall(L, base, nb, nargs,
		   (uint64_t)((char *)nb - (char *)base) + FRAME_CONT);
}

/* Resolve call again after a function wants to tail call BASE[-2]. */
static const BCIns *vm_calltail(lua_State *L, TValue *base, MSize nargs,
				uint64_t link)
{
  TValue *obase;
  if ((link & FRAME_TYPE) == FRAME_LUA)
    obase = base - (PC_RA((uintptr_t)link) + 2);
  else
    obase = (TValue *)((char *)base - (link & ~(uint64_t)FRAME_TYPEP));
  return vm_docall(L, obase, base, nargs, link);
}

static VM_COLD const BCIns *vm_tget(VMSLOWARGS)
{
  BCIns ins = pc[-1];
  cTValue *o, *k, *v;
  TValue tvk;
  UNUSED(rd);
  switch (bc_op(ins)) {
  case BC_GGET: {
    TValue *tvo = &G(L)->tmptv;
    settabV(L, tvo, tabref(CURFUNC()->l.env));
    o = tvo;
    setstrV(L, &tvk, KSTR(bc_d(ins)));
    k = &tvk;
    break;
    }
  case BC_TGETS:
    o = base + bc_b(ins);
    setstrV(L, &tvk, KSTR(bc_c(ins)));
    k = &tvk;
    break;
  case BC_TGETB:
    o = base + bc_b(ins);
    setnumV(&tvk, (lua_Number)bc_c(ins));
    k = &tvk;
    break;
  default:
    o = base + bc_b(ins);
    k = base + bc_c(ins);
    break;
  }
  L->base = base;
  vm_savepc(L, pc);
#if LJ_HASFFI
  if (tviscdata(o) || tvisudata(o)) {
    int res = lj_cdata_tget(L, base + bc_a(ins), o, k);
    if (res) {
      if (res > 1) lj_gc_check_fixtop(L);
      return pc;
    }
  }
#endif
  v = lj_meta_tget(L, o, k);
  if (v) {
    base = L->base;
    copyTV(L, base + bc_a(ins), v);
    return pc;
  }
  return vm_callmeta(L, pc, L->top, 2);
}

static VM_COLD const BCIns *vm_tset(VMSLOWARGS)
{
  BCIns ins = pc[-1];
  cTValue *o, *k;
  TValue *v;
  TValue tvk;
  UNUSED(rd);
  switch (bc_op(ins)) {
  case BC_GSET: {
    TValue *tvo = &G(L)->tmptv;
    settabV(L, tvo, tabref(CURFUNC()->l.env));
    o = tvo;
    setstrV(L, &tvk, KSTR(bc_d(ins)));
    k = &tvk;
    break;
    }
  case BC_TSETS:
    o = base + bc_b(ins);
    setstrV(L, &tvk, KSTR(bc_c(ins)));
    k = &tvk;
    break;
  case BC_TSETB:
    o = base + bc_b(ins);
    setnumV(&tvk, (lua_Number)bc_c(ins));
    k = &tvk;
    break;
  default:
    o = base + bc_b(ins);
    k = base + bc_c(ins);
    break;
  }
  L->base = base;
  vm_savepc(L, pc);
#if LJ_HASFFI
  if (tviscdata(o) && lj_cdata_tset(L, o, k, base + bc_a(ins)))
    return pc;
#endif
  if (tvisstr(k) && tvistab(o)) {
    GCtab *mt = tabref(tabV(o)->metatable);
    if (!mt || (mt->nomm & (1u<<MM_newindex))) {
      /* Without __newindex the fast path stores to all existing keys. */
      copyTV(L, lj_tab_newkey(L, tabV(o), k), base + bc_a(ins));
      return pc;
    }
  }
  v = lj_meta_tset(L, o, k);
  base = L->base;
  if (v) {
    /* NOBARRIER: lj_meta_tset ensures the table is not black. */
    copyTV(L, v, base + bc_a(ins));
    return pc;
  }
  copyTV(L, L->top+2, base + bc_a(ins));
  return vm_callmeta(L, pc, L->top, 3);
}

static VM_COLD const BCIns *vm_tgetr(VMSLOWARGS)
{
  BCIns ins = pc[-1];
  GCtab *t = tabV(base + bc_b(ins));
  cTValue *v = lj_tab_getinth(t, vm_num2int(numV(base + bc_c(ins))));
  UNUSED(kbase); UNUSED(rd);
  if (v)
    copyTV(L, base + bc_a(ins), v);
  else
    setnilV(base + bc_a(ins));
  L->base = base;
  return pc;
}

static VM_COLD const BCIns *vm_tsetr(VMSLOWARGS)
{
  BCIns ins = pc[-1];
  GCtab *t = tabV(base + bc_b(ins));
  int32_t k = vm_num2int(numV(base + bc_c(ins)));
  TValue *v;
  UNUSED(kbase); UNUSED(rd);
  L->base = base;
  vm_savepc(L, pc);
  lj_gc_anybarriert(L, t);
  v = (uint32_t)k < t->asize ? arrayslot(t, k) : lj_tab_setinth(L, t, k);
  copyTV(L, v, L->base + bc_a(ins));
  return pc;
}

static VM_COLD const BCIns *vm_tsetm(VMSLOWARGS)
{
  TValue *o = base + bc_a(pc[-1]);
  GCtab *t = tabV(o-1);
  uint32_t i = kbase[rd].u32.lo, n = L->multres-1;
  L->base = base;
  if (n) {
    TValue *d;
    if (i + n > t->asize) {
      vm_savepc(L, pc);
      lj_tab_reasize(L, t, i + n);
      o = L->base + bc_a(pc[-1]);
    }
    lj_gc_anybarriert(L, t);
    d = arrayslot(t, i);
    do { copyTV(L, d, o); d++; o++; } while (--n);
  }
  return pc;
}

/* Conditional branch for comparisons. PC points to the JMP. */
static LJ_AINLINE const BCIns *vm_condbranch(const BCIns *pc, int cond)
{
  return cond ? pc + 1 + bc_j(*pc) : pc + 1;
}

/* Finish comparison. The metamethod handler returned 0, 1 or a new base. */
static const BCIns *vm_condres(lua_State *L, const BCIns *pc, TValue *res)
{
  if ((uintptr_t)res > 1)
    return vm_callmeta(L, pc, res, 2);
  return vm_condbranch(pc, (int)(uintptr_t)res);
}

static VM_COLD const BCIns *vm_comp(VMSLOWARGS)
{
  BCIns ins = pc[-1];
  TValue *o1 = base + bc_a(ins), *o2 = base + bc_d(ins);
  UNUSED(kbase); UNUSED(rd);
  L->base = base;
  if (tvisnum(o1) && tvisnum(o2))  /* At least one of them is a NaN. */
    return vm_condbranch(pc, bc_op(ins) & 1);
  vm_savepc(L, pc);
  return vm_condres(L, pc, lj_meta_comp(L, o1, o2, bc_op(ins)));
}

static VM_COLD const BCIns *vm_equal(VMSLOWARGS)
{
  BCIns ins = pc[-1];
  TValue *o1 = base + bc_a(ins), *o2 = base + bc_d(ins);
  UNUSED(kbase); UNUSED(rd);
  L->base = base;
  vm_savepc(L, pc);
  return vm_condres(L, pc,
    lj_meta_equal(L, gcV(o1), gcV(o2), bc_op(ins) & 1));
}

static VM_COLD const BCIns *vm_equal_cd(VMSLOWARGS)
{
  UNUSED(kbase); UNUSED(rd);
  L->base = base;
#if LJ_HASFFI
  vm_savepc(L, pc);
  return vm_condres(L, pc, lj_meta_equal_cd(L, pc[-1]));
#else
  return vm_condbranch(pc, bc_op(pc[-1]) & 1);
#endif
}

static VM_COLD const BCIns *vm_istype(VMSLOWARGS)
{
  UNUSED(kbase);
  L->base = base;
  vm_savepc(L, pc);
  lj_meta_istype(L, bc_a(pc[-1]), (BCReg)rd);
  return pc;
}

static VM_COLD const BCIns *vm_arith(VMSLOWARGS)
{
  BCIns ins = pc[-1];
  BCOp op = bc_op(ins);
  MMS mm = bcmode_mm(op);
  cTValue *b, *c;
  TValue *res;
  UNUSED(rd);
  if (op == BC_UNM) {
    b = c = base + bc_d(ins);
  } else if (op >= BC_ADDVN && op <= BC_MODVN) {
    b = base + bc_b(ins); c = kbase + bc_c(ins);
  } else if (op >= BC_ADDNV && op <= BC_MODNV) {
    b = kbase + bc_c(ins); c = base + bc_b(ins);
  } else {
    b = base + bc_b(ins); c = base + bc_c(ins);
  }
  L->base = base;
  vm_savepc(L, pc);
  if (mm == MM_div && bc_isx(*pc)) {  /* Floor division is a pair. */
    mm = MM_idiv;
    ins = *pc++;
  }
  res = lj_meta_arith(L, base + bc_a(ins), b, c, mm);
  return res ? vm_callmeta(L, pc, res, 2) : pc;
}

static VM_COLD const BCIns *vm_bitop(VMSLOWARGS)
{
  BCIns ins = pc[-1];
  BCOp op = bc_op(ins);
  cTValue *b = base + (op == BC_BNOT ? bc_d(ins) : bc_b(ins));
  cTValue *c = base + (op == BC_BNOT ? bc_d(ins) : bc_c(ins));
  TValue *res;
  UNUSED(kbase); UNUSED(rd);
  L->base = base;
  vm_savepc(L, pc);
  res = lj_meta_bitop(L, base + bc_a(ins), b, c, op);
  return res ? vm_callmeta(L, pc, res, 2) : pc;
}

static VM_COLD const BCIns *vm_len(VMSLOWARGS)
{
  TValue *o = base + rd, *res;
  UNUSED(kbase);
  L->base = base;
  vm_savepc(L, pc);
  res = lj_meta_len(L, o);
  if (res)
    return vm_callmeta(L, pc, res, 2);
  /* Only for LJ_52: a table without __len. */
  setintV(L->base + bc_a(pc[-1]), (int32_t)lj_tab_len(tabV(L->base + rd)));
  return pc;
}

/* Concatenate (part of) the operands. Also used by the continuation. */
static const BCIns *vm_docat(lua_State *L, const BCIns *pc, TValue *top,
			     int left)
{
  TValue *res;
  vm_savepc(L, pc);
  res = lj_meta_cat(L, top, left);
  if (res)
    return vm_callmeta(L, pc, res, 2);
  copyTV(L, L->base + PC_RA(pc), L->base + PC_RB(pc));
  return pc;
}

static LJ_NOINLINE const BCIns *vm_cat(VMSLOWARGS)
{
  BCReg rb = (BCReg)(rd >> 8), rc = (BCReg)(rd & 0xff);
  UNUSED(kbase);
  L->base = base;
  return vm_docat(L, pc, base + rc, (int)(rc - rb));
}

static VM_COLD const BCIns *vm_barrieruv(VMSLOWARGS)
{
  GCupval *uv = &gcref(CURFUNC()->l.uvptr[bc_a(pc[-1])])->uv;
  UNUSED(kbase); UNUSED(rd);
  L->base = base;
  if (tviswhite(uvval(uv)))
    lj_gc_barrieruv(G(L), uvval(uv));
  return pc;
}

static VM_COLD const BCIns *vm_uclo(VMSLOWARGS)
{
  UNUSED(kbase);
  L->base = base;
  lj_func_closeuv(L, base + bc_a(pc[-1]));
  return pc + ((ptrdiff_t)rd - BCBIAS_J);
}

static LJ_NOINLINE const BCIns *vm_fnew(VMSLOWARGS)
{
  GCfunc *fn;
  L->base = base;
  vm_savepc(L, pc);
  fn = lj_func_newL_gc(L, (GCproto *)vm_kgc(kbase, rd), &CURFUNC()->l);
  setfuncV(L, L->base + bc_a(pc[-1]), fn);
  return pc;
}

static LJ_NOINLINE const BCIns *vm_tnew(VMSLOWARGS)
{
  uint32_t asize = (uint32_t)rd & 0x7ff;
  GCtab *t;
  UNUSED(kbase);
  L->base = base;
  vm_savepc(L, pc);
  lj_gc_check_fixtop(L);
  if (asize == 0x7ff) asize = 0x801;
  t = lj_tab_new(L, asize, (uint32_t)rd >> 11);
  settabV(L, L->base + bc_a(pc[-1]), t);
  return pc;
}

static LJ_NOINLINE const BCIns *vm_tdup(VMSLOWARGS)
{
  GCtab *t;
  L->base = base;
  vm_savepc(L, pc);
  lj_gc_check_fixtop(L);
  t = lj_tab_dup(L, (GCtab *)vm_kgc(kbase, rd));
  settabV(L, L->base + bc_a(pc[-1]), t);
  return pc;
}

/* Create the table for a named vararg parameter. */
static VM_COLD const BCIns *vm_vargt(VMSLOWARGS)
{
  TValue *v, *ve;
  ptrdiff_t i, n;
  GCtab *t;
  UNUSED(kbase);
  L->base = base;
  vm_savepc(L, pc);
  lj_gc_check_fixtop(L);
  base = L->base;
  /* May be above base-2, if there were less arguments than parameters. */
  v = (TValue *)((char *)base - (base[-1].u64 - FRAME_VARG)) + (rd & 0xff);
  ve = base - 2;
  n = v < ve ? ve - v : 0;
  t = lj_tab_new_ah(L, (uint32_t)n, 1);
  /* NOBARRIER: The table is new (marked white). */
  setintV(lj_tab_setstr(L, t, lj_str_newlit(L, "n")), (int32_t)n);
  for (i = 0; i < n; i++)
    copyTV(L, arrayslot(t, i+1), &v[i]);
  settabV(L, base + bc_a(pc[-1]), t);
  return pc;
}

static VM_COLD const BCIns *vm_for(VMSLOWARGS)
{
  TValue *o = base + bc_a(pc[-1]);
  lua_Number idx, stop;
  UNUSED(kbase);
  L->base = base;
  vm_savepc(L, pc);
  lj_meta_for(L, o);
  idx = numV(o); stop = numV(o+1);
  setnumV(o+3, idx);
  if (!(o[2].it64 >= 0 ? idx <= stop : stop <= idx))
    pc += (ptrdiff_t)rd - BCBIAS_J;
  return pc;
}

/* Grow stack to store all varargs. */
static VM_COLD const BCIns *vm_growvarg(VMSLOWARGS)
{
  BCReg ra = bc_a(pc[-1]);
  MSize i, n = L->multres-1;
  TValue *o, *v;
  UNUSED(kbase);
  L->base = base;
  L->top = base + ra;
  vm_savepc(L, pc);
  lj_state_growstack(L, n);
  base = L->base;
  o = base + ra;
  v = (TValue *)((char *)base - (base[-1].u64 - FRAME_VARG)) + (rd & 0xff);
  for (i = 0; i < n; i++)
    copyTV(L, &o[i], &v[i]);
  return pc;
}

/* Grow stack at a function header, then retry the call. */
static VM_COLD const BCIns *vm_growf(VMSLOWARGS)
{
  UNUSED(kbase);
  L->base = base;
  L->top = base + rd - 1;
  vm_savepc(L, pc+1);  /* Must point after first instruction. */
  lj_state_growstack(L, bc_a(pc[-1]));
  return NULL;
}

static VM_COLD const BCIns *vm_growc(VMSLOWARGS)
{
  UNUSED(pc); UNUSED(kbase);
  L->base = base;
  L->top = base + rd - 1;
  lj_state_growstack(L, LUA_MINSTACK);
  return NULL;
}

static VM_COLD const BCIns *vm_call(VMSLOWARGS)
{
  UNUSED(kbase);
  return vm_docall(L, base, base + bc_a(pc[-1]) + 2, (MSize)rd-1,
		   (uint64_t)(uintptr_t)pc);
}

static VM_COLD const BCIns *vm_callt(VMSLOWARGS)
{
  TValue *o = base + bc_a(pc[-1]);
  uint64_t link;
  MSize i, nargs = (MSize)rd;  /* Includes the called object. */
  UNUSED(kbase);
  L->base = base;
  vm_savepc(L, pc);
  lj_meta_call(L, o, o+2+rd-1);
  link = base[-1].u64;
  if ((link & FRAME_TYPEP) == FRAME_VARG)
    base = (TValue *)((char *)base - (link - FRAME_VARG));
  copyTV(L, base-2, o);
  for (i = 0; i < nargs; i++)
    copyTV(L, &base[i], &o[i+2]);
  L->base = base;
  L->top = base + nargs;
  return NULL;
}

/* Fast function wants a tail call. PC holds the frame link. */
static VM_COLD const BCIns *vm_fftailcall(VMSLOWARGS)
{
  UNUSED(kbase);
  return vm_calltail(L, base, (MSize)rd-1, (uint64_t)(uintptr_t)pc);
}

/* Fast function wants to call the function below L->top. The other values
** are: BASE = base of the fast function, PC = frame link.
*/
static VM_COLD const BCIns *vm_ffcall(VMSLOWARGS)
{
  UNUSED(kbase);
  return vm_docall(L, base, L->top, (MSize)rd-1, (uint64_t)(uintptr_t)pc);
}

/* Return from a metamethod through a continuation. BASE = meta base,
** PC = frame link, L->top = first result (must exist).
*/
static VM_COLD const BCIns *vm_cont(VMSLOWARGS)
{
  TValue *mbase = base, *o = L->top;
  uint64_t cont = mbase[-4].u64;
  const BCIns *cpc = (const BCIns *)(uintptr_t)mbase[-3].u64;
  UNUSED(kbase); UNUSED(rd);
  base = (TValue *)((char *)base - ((uintptr_t)pc & ~(uintptr_t)FRAME_TYPEP));
  L->base = base;
  switch (cont) {
  case LJ_CONT_TAILCALL:  /* Tail call from C function. */
    return vm_calltail(L, base, (MSize)(mbase - base) - 4,
		       (uint64_t)(uintptr_t)cpc);
  case LJ_CONT_CAT: {
    int left = (int)((mbase-4) - (base + PC_RB(cpc)));
    if (left) {
      copyTV(L, mbase-4, o);
      return vm_docat(L, cpc, mbase-4, left);
    }
    copyTV(L, base + PC_RA(cpc), o);
    return cpc;
    }
  case LJ_CONT_RA:
    copyTV(L, base + PC_RA(cpc), o);
    return cpc;
  case LJ_CONT_CONDT:
    return vm_condbranch(cpc, tvistruecond(o));
  case LJ_CONT_CONDF:
    return vm_condbranch(cpc, !tvistruecond(o));
  default:
    lj_assertL(cont == LJ_CONT_NOP, "bad continuation");
    return cpc;
  }
}

/* Return to C. O = first result, LINK = frame type and delta. */
static VM_COLD int vm_leave(lua_State *L, TValue *base, TValue *o,
			    MSize nres1, uint64_t link)
{
  CFrame *cf = (CFrame *)cframe_raw(L->cframe);
  TValue *d = base-2;
  MSize i, want = (MSize)cf->nres;
  setvmstate(G(L), C);
  L->base = (TValue *)((char *)base - (link & ~(uint64_t)FRAME_TYPEP));
  for (i = 1; i < nres1; i++) {
    copyTV(L, d, o); d++; o++;
  }
  if (nres1 > want) {
    if (want) d -= nres1 - want;  /* Unless LUA_MULTRET+1. */
  } else {
    for (; nres1 < want; nres1++) {
      /* Corner case: need to grow stack for filling up results.
      ** This can happen if:
      ** - A C function grows the stack (a lot).
      ** - The GC shrinks the stack in between.
      ** - A return back from a lua_call() with (high) nresults adjustment.
      */
      if (LJ_UNLIKELY(d+2 > tvref(L->maxstack))) {
	L->top = d+2;
	lj_state_growstack(L, want);
	d = L->top-2;
      }
      setnilV(d); d++;
    }
  }
  L->top = d;
  L->cframe = cf->prev;
  return LUA_OK;
}

#if LJ_HASFFI
/* Return from FFI callback. O = first result (must exist). */
static VM_COLD int vm_leave_callback(lua_State *L, TValue *base, TValue *o,
				     uint64_t link)
{
  CTState *cts = ctype_cts(L);
  setvmstate(G(L), C);
  cts->L = L;
  L->base = (TValue *)((char *)base - (link & ~(uint64_t)FRAME_TYPEP));
  L->top = base;
  lj_ccallback_leave(cts, o);
  return LUA_OK;
}
#endif

/* GC step for fast functions. Returns new base. */
static VM_COLD TValue *vm_ffgcstep(lua_State *L, TValue *base,
				    const BCIns *pc, VMOpnd rd)
{
  L->base = base;
  L->top = base + rd - 1;
  vm_savepc(L, pc);  /* Redundant (but a defined value). */
  lj_gc_step(L);
  return L->base;
}

/* Resume coroutine. Returns 0 for the fallback or nresults+1. */
static LJ_AINLINE VMOpnd vm_coresume(lua_State *L, lua_State *co,
				      TValue *base, VMOpnd rd, int wrap)
{
  global_State *g = G(L);
  TValue *o = co->top, *src;
  MSize i, n = (MSize)rd - (wrap ? 1 : 2);  /* Number of arguments. */
  int status;
  vm_savepc(L, FRAMEPC(base));
  if (co->cframe != NULL || co->status > LUA_YIELD)
    return 0;
  if (co->status == LUA_OK) {
    if (o == co->base) return 0;  /* Check for presence of initial func. */
    if (o+1+n > tvref(co->maxstack)) return 0;
    copyTV(L, o, o-1);  /* Move initial function up. */
    o++;
  } else if (o+n > tvref(co->maxstack)) {
    return 0;
  }
  co->top = o+n;
  src = wrap ? base : base+1;  /* Keep resumed thread in stack for GC. */
  L->base = base;
  L->top = src;
  for (i = 0; i < n; i++)
    copyTV(L, &o[i], &src[i]);
  status = lj_vm_resume(co, o, 0, 0);
  base = L->base;
  setgcref(g->cur_L, obj2gco(L));
  setvmstate(g, INTERP);
  if (status <= LUA_YIELD) {
    n = (MSize)(co->top - co->base);
    if (LJ_UNLIKELY(base+n > tvref(L->maxstack))) {
      /* Handle stack expansion on return from yield. */
      lj_state_growstack(L, n);
      base = L->base;
    }
    src = co->base;
    co->top = src;  /* Clear coroutine stack. */
    for (i = 0; i < n; i++)
      copyTV(L, &base[i], &src[i]);
    if (wrap) return n+1;
    setboolV(base-1, 1);  /* Prepend true to results. */
    return n+2;
  }
  if (wrap)
    lj_ffh_coroutine_wrap_err(L, co);  /* Does not return. */
  setboolV(base-1, 0);  /* Prepend false to results. */
  co->top--;  /* Clear error from coroutine stack. */
  copyTV(L, base, co->top);
  return 3;
}

/* -- Hooks --------------------------------------------------------------- */

#if LJ_VM_TAIL || LJ_HASHOOK

/* All hook handlers return the new base. */

/* Instruction and line hooks. */
static VM_COLD TValue *vm_inshook(lua_State *L, TValue *base, const BCIns *pc)
{
  global_State *g = G(L);
  if (!hook_active(g) && (g->hookmask & (LUA_MASKLINE|LUA_MASKCOUNT)) &&
      (--g->hookcount == 0 || (g->hookmask & LUA_MASKLINE))) {
    L->base = base;
    /* C frame must hold the _previous_ PC. The callee updates it with PC. */
    lj_dispatch_ins(L, pc);
    base = L->base;
  }
  return base;
}

/* Return hooks. */
static VM_COLD TValue *vm_rethook(lua_State *L, TValue *base, const BCIns *pc)
{
  if (!hook_active(G(L))) {
    L->base = base;
    lj_dispatch_ins(L, pc);
    base = L->base;
  }
  return base;
}

/* Call hooks. Returns the new number of arguments in L->top - base. */
static VM_COLD TValue *vm_callhook(lua_State *L, TValue *base,
				   const BCIns *pc, VMOpnd rd)
{
  vm_savepc(L, pc);
  L->base = base;
  L->top = base + rd - 1;
  lj_dispatch_call(L);
  vm_savepc(L, NULL);  /* Invalidate for subsequent line hook. */
  return L->base;
}

/* Profiler hook. HOOK_PROFILE is off afterwards. */
static VM_COLD TValue *vm_profhook(lua_State *L, TValue *base,
				   const BCIns *pc)
{
#if LJ_HASPROFILE
  L->base = base;
  lj_dispatch_profile(L, pc);
  base = L->base;
#else
  UNUSED(L); UNUSED(pc);
#endif
  return base;
}

#endif

/* Slow paths of instructions. */
#define VMSLOWINSDEF(_) \
  _(tget) _(tset) _(tgetr) _(tsetr) _(comp) _(equal) _(equal_cd) _(istype) \
  _(arith) _(bitop) _(len) _(barrieruv) _(uclo) _(for) _(growvarg)
/* Slow paths of calls. RD = nargs+1. */
#define VMSLOWCALLDEF(_) \
  _(call) _(callt)
/* Slow paths of function headers, fast functions and returns. */
#define VMSLOWFUNCDEF(_) \
  _(growf) _(growc) _(fftailcall) _(ffcall) _(cont)

/* -- Shape-specific definitions ------------------------------------------ */

#if LJ_VM_TAIL

#define VMTAIL		__attribute__((musttail)) return

typedef VMCONV int VMHandler(VMARGS);

#define VMPASS(ra, rd)	(base, pc, kbase, disp, L, ra, rd)

#define OP(name)	static VMCONV int op_##name(VMARGS)
#define OPX(name)	static LJ_NOINLINE VMCONV int op_##name(VMARGS)
#define OPC(name)	static VM_COLD VMCONV int op_##name(VMARGS)
#define OPH(name)	OP(name)
#define JUMPOP(name)	VMTAIL op_##name VMPASS(ra, rd)
#define DISPATCHTO(f, ra, rd)	VMTAIL ((VMHandler *)(f)) VMPASS(ra, rd)

/* Dispatch next instruction. */
#define NEXT \
  do { \
    BCIns ins_ = *pc++; \
    DISPATCHTO(disp[bc_op(ins_)], (VMOpnd)bc_a(ins_), (VMOpnd)bc_d(ins_)); \
  } while (0)
/* Dispatch function header. Keeps RD = nargs+1. */
#define ENTER \
  do { \
    BCIns ins_ = *pc++; \
    DISPATCHTO(disp[bc_op(ins_)], (VMOpnd)bc_a(ins_), rd); \
  } while (0)
#define ENTERAGAIN	ENTER
/* Dispatch the current instruction again, but bypass the hooks. */
#define REDISPATCH \
  do { \
    BCIns ins_ = pc[-1]; \
    DISPATCHTO(disp[GG_LEN_DDISP+bc_op(ins_)], (VMOpnd)bc_a(ins_), \
	       (VMOpnd)bc_d(ins_)); \
  } while (0)

#define SLOW(name)	VMTAIL slow_##name VMPASS(ra, rd)
#define LEAVE(status)	return (status)

#define BRANCH(cond) \
  do { \
    if ((cond)) { TAKEN(); NEXT; } else { pc++; NEXT; } \
  } while (0)

#define DISP2G()	((global_State *)((char *)(uintptr_t)disp + GG_DISP2G))

/* Hooks are checked by the dispatch table. */
#define MODECHECK(how)	((void)0)
#define LOOPCHECK()	((void)0)

#define VMSLOWWRAP(name) \
static VM_COLD VMCONV int slow_##name(VMARGS) \
{ \
  UNUSED(ra); \
  pc = vm_##name(L, base, pc, kbase, rd); \
  base = L->base; \
  if (LJ_LIKELY(pc != NULL)) NEXT; \
  rd = (VMOpnd)(L->top - base) + 1; \
  kbase = vm_kbase_below(base, kbase); \
  pc = FUNCPC(CURFUNC()); \
  ENTER; \
}
VMSLOWINSDEF(VMSLOWWRAP)
VMSLOWCALLDEF(VMSLOWWRAP)
VMSLOWFUNCDEF(VMSLOWWRAP)
#undef VMSLOWWRAP

#else

/* All handlers continue at the same place, which fetches the next instruction.
** This is better for WebAssembly, since fewer variables are live there. And
** there must only be one way into this loop, because WebAssembly has no goto.
** The operands are decoded by the handlers. Function headers are dispatched
** separately.
*/
#define VM_ONEFETCH	(LJ_TARGET_WASM || VM_HOOKS)

#define DECODE() \
  do { if (VM_ONEFETCH) { ra = PC_RA(pc); rd = PC_RD(pc); } } while (0)

#define OP(name) \
  case BC_##name: \
    if (VM_ONEFETCH) pc++; \
    DECODE(); \
    goto op_##name; \
  op_##name:
#define OPX(name)	op_##name:
#define OPC(name)	op_##name:
#define JUMPOP(name)	goto op_##name
/* Function headers. */
#define OPH(name)	VMHEADER(BC_##name, op_##name)

/* Ways to continue in the interpreter. The state is kept in VMRun. */
enum {
  VMRUN_NEXT,		/* Dispatch the next instruction. */
  VMRUN_ENTER,		/* Dispatch the function header. */
  VMRUN_REDO,		/* Dispatch the current instruction, bypass hooks. */
  VMRUN_RET,		/* Return. Needs PC = frame link. */
  VMRUN_FFRES		/* Return from a fast function. Ditto. */
};

/* State of the interpreter, except for BASE in L->base. */
typedef struct VMRun {
  lua_State *L;
  const BCIns *pc;
  const TValue *kbase;
  VMOpnd ra, rd;
  int how;
#if LJ_VM_REENTER
  uint32_t budget;	/* Loop iterations and calls until leaving. */
#endif
} VMRun;

/* Returned if the interpreter needs to be entered again. */
#define VMRUN_AGAIN	(-1)

/* Leave this copy of the interpreter and continue in the matching one. */
#define SWITCHCOPY(how_) \
  do { \
    r->how = (how_); \
    if ((how_) == VMRUN_RET) r->ra = ra; \
    if ((how_) != VMRUN_NEXT) r->rd = rd; \
    goto switchcopy; \
  } while (0)

/* The fast copy must check for hooks after everything which can set a hook,
** i.e. most C calls. And in every loop, because a signal handler can set
** a hook, too. The hook copy checks before every instruction.
*/
#define HOOKSET()	(*(volatile uint8_t *)&gl->dispatchmode != 0)
#define MODECHECK(how) \
  do { \
    if (LJ_HASHOOK && !VM_HOOKS && LJ_UNLIKELY(HOOKSET())) SWITCHCOPY(how); \
  } while (0)
#if LJ_VM_REENTER
/* There are no signals. But the engine needs a chance to replace the code. */
#define LOOPCHECK() \
  do { if (!VM_HOOKS && LJ_UNLIKELY(--r->budget == 0)) SWITCHCOPY(VMRUN_REDO); } while (0)
#else
#define LOOPCHECK()	MODECHECK(VMRUN_REDO)
#endif

#define NEXT \
  do { \
    if (!VM_ONEFETCH) { \
      BCIns ins_ = *pc++; \
      ra = bc_a(ins_); rd = bc_d(ins_); op = bc_op(ins_); \
      goto execute; \
    } \
    goto fetch; \
  } while (0)
#define ENTER \
  do { \
    if (!VM_ONEFETCH) { \
      BCIns ins_ = *pc++; \
      ra = bc_a(ins_); op = bc_op(ins_); \
      goto execute; \
    } \
    goto enter; \
  } while (0)
/* Ditto, but from a function header or a return. This must not jump back to
** the dispatch of function headers, since that would be another way into a loop.
*/
#define ENTERAGAIN \
  do { \
    if (!VM_ONEFETCH) ENTER; \
    r->how = VMRUN_ENTER; r->pc = pc; r->rd = rd; \
    pc = &vm_entry[2]; \
    goto fetch; \
  } while (0)
#define REDISPATCH	do { pc--; skiphook = 1; NEXT; } while (0)

#define SLOW(name)	goto slow_##name
#define LEAVE(status)	return (status)

#define BRANCH(cond) \
  do { if ((cond)) TAKEN(); else pc++; NEXT; } while (0)

#define DISP2G()	(gl)

#endif

/* The WebAssembly compiler of V8 stores a variable to the stack every time it
** is changed, if it is used after some C call. This is very bad for variables
** which change with every instruction. So none of them may be live across a
** call: they are saved explicitly and loaded again after the call.
*/
#if LJ_TARGET_WASM
#define VM_LOAD(v)	(*(__typeof__(v) volatile *)&(v))
#define CALLSAVE()	((void)(L->base = base, r->kbase = kbase))
#define CALLLOAD()	((void)(base = L->base, kbase = VM_LOAD(r->kbase)))
#define CALLSAVEPC()	((void)(r->pc = pc))
#define CALLLOADPC()	((void)(pc = VM_LOAD(r->pc)))
#define CALLDECODE()	DECODE()
#define CALLAGAIN(expr)	((void)(expr))
/* The compiler knows that some slow paths always return the PC. */
#define CALLPC()	(r->pc = pc, VM_LOAD(r->pc))
#else
#define CALLSAVE()	((void)0)
#define CALLLOAD()	((void)0)
#define CALLSAVEPC()	((void)0)
#define CALLLOADPC()	((void)0)
#define CALLDECODE()	((void)0)
#define CALLAGAIN(expr)	((void)0)
#define CALLPC()	(pc)
#endif

/* An instruction which always needs a C call, but no metamethod. */
#define CALLOUT(name) \
  do { \
    CALLSAVE(); \
    pc = vm_##name(L, base, CALLPC(), kbase, rd); \
    CALLLOAD(); \
    base = L->base; \
    MODECHECK(VMRUN_NEXT); \
    NEXT; \
  } while (0)

#define JUMP(d)		(pc += (ptrdiff_t)(d) - BCBIAS_J)
#define TAKEN()		(pc += (ptrdiff_t)JMP_RD(pc) - (BCBIAS_J-1))

#if LJ_TARGET_WASM
#define RB		((VMOpnd)PC_RB(pc))
#define RC		((VMOpnd)PC_RC(pc))
#else
#define RB		(rd >> 8)
#define RC		(rd & 0xff)
#endif

/* -- Shared instruction bodies ------------------------------------------- */

#define COMPARE(name, cond) \
  OP(name) \
  { \
    LOADNUM2(a, b, &base[ra], &base[rd], SLOW(comp)); \
    BRANCH(cond); \
  }

#define ISCDATAV(v)	(LJ_HASFFI && TAGOF(v) == LJ_TCDATA)

#define EQUALV(name, ne) \
  OP(name) \
  { \
    const TValue *ap = &base[ra], *bp = &base[rd]; \
    if (LJ_LIKELY(!NOTNUM2(*ap, *bp))) BRANCH(NUMNE(ap->n, bp->n) == ne); \
    uint64_t a = ap->u64, b = bp->u64; \
    if (LJ_UNLIKELY(ISCDATAV(a) || ISCDATAV(b))) SLOW(equal_cd); \
    if (ISNUMV(ap->u64) || ISNUMV(bp->u64)) BRANCH(ne); \
    if (a == b) BRANCH(!ne); \
    if (TAGOF(a) != TAGOF(b) || TAGOF(a) > LJ_TISTABUD) \
      BRANCH(ne); \
    /* Different tables or userdatas. Need to check __eq metamethod. */ \
    /* Field metatable must be at same offset for GCtab and GCudata! */ \
    GCtab *mt = tabref(TABV(a)->metatable); \
    if (NOMM(mt, MM_eq)) BRANCH(ne); \
    SLOW(equal); \
  }

#define EQUALS(name, ne) \
  OP(name) \
  { \
    uint64_t v = base[ra].u64; \
    if (v == MKV(KSTR(rd), LJ_TSTR)) BRANCH(!ne); \
    if (LJ_UNLIKELY(ISCDATAV(v))) SLOW(equal_cd); \
    BRANCH(ne); \
  }

#define EQUALN(name, ne) \
  OP(name) \
  { \
    const TValue *a = &base[ra]; \
    double k = kbase[rd].n; \
    if (LJ_LIKELY(!NOTNUMK(*a, k))) \
      BRANCH(NUMNE(a->n, k) == ne); \
    if (LJ_UNLIKELY(ISCDATAV(a->u64))) SLOW(equal_cd); \
    BRANCH(ne); \
  }

#define EQUALP(name, ne) \
  OP(name) \
  { \
    uint64_t v = base[ra].u64; \
    if (TAGOF(v) == ~(uint32_t)rd) BRANCH(!ne); \
    if (LJ_UNLIKELY(ISCDATAV(v))) SLOW(equal_cd); \
    BRANCH(ne); \
  }

/* CHK is the operand which is not a constant. */
#if LJ_TARGET_WASM
#define ARITHLOAD(xv, yv, chk) \
  const TValue *x_ = &(xv), *y_ = &(yv); \
  if (LJ_UNLIKELY(NOTNUM1(*chk##_))) SLOW(arith); \
  double x = x_->n, y = y_->n
#else
#define ARITHLOAD(xv, yv, chk) \
  double x = (xv).n, y = (yv).n; \
  if (LJ_UNLIKELY(__builtin_isnan(chk))) SLOW(arith)
#endif

#define ARITH1(name, xv, yv, chk, expr) \
  OP(name) \
  { \
    ARITHLOAD(xv, yv, chk); \
    base[ra].n = (expr); \
    NEXT; \
  }

#define ARITH(name, expr) \
  ARITH1(name##VN, base[RB], kbase[RC], x, expr) \
  ARITH1(name##NV, kbase[RC], base[RB], y, expr) \
  OP(name##VV) \
  { \
    LOADNUM2(x, y, &base[RB], &base[RC], SLOW(arith)); \
    base[ra].n = (expr); \
    NEXT; \
  }

#define BITOP(name, expr) \
  OP(name) \
  { \
    const TValue *x = &base[RB], *y = &base[RC]; \
    if (LJ_UNLIKELY(NOTNUM2(*x, *y))) { \
      if (!ISNUMV(x->u64) || !ISNUMV(y->u64)) SLOW(bitop); \
    } \
    uint32_t a = vm_num2bit(x->n), b = vm_num2bit(y->n); \
    base[ra].n = (double)(int32_t)(expr); \
    NEXT; \
  }

/* Negative metamethod cache. */
#define NOMM(mt, mm)	(!(mt) || ((mt)->nomm & (1u<<(mm))))

/* The key is at the first position of the hash chain in most cases. The loops
** for the rest of the chain are somewhere else, because V8 aligns every loop
** and checks for interrupts in it.
*/
#if LJ_TARGET_WASM

#define FIRSTNODE(t, s)	(&noderef((t)->node)[(s)->sid & (t)->hmask])

/* Find string key. V is set to the value or nil. */
#define FINDSTR(v, t, s) \
  do { \
    const Node *n_ = FIRSTNODE(t, s); \
    while (LJ_UNLIKELY(!ISKEY(n_, k_, s))) { \
      if (!(n_ = nextnode(n_))) break; \
    } \
    v = n_ ? n_->val.u64 : NILV; \
  } while (0)

#define TGETSTR(t, s, miss) \
  do { \
    const Node *n_ = FIRSTNODE(t, s); \
    ht = (t); \
    if (LJ_LIKELY(ISKEY(n_, k_, s))) { \
      uint64_t v_ = n_->val.u64; \
      if (LJ_UNLIKELY(v_ == NILV)) goto tgetstr_nil; \
      base[ra].u64 = v_; \
      NEXT; \
    } \
    hn = n_; hs = (s); \
    goto tgetstr_next; \
  } while (0)

#define TSETSTR(t, s) \
  do { \
    const Node *n_ = FIRSTNODE(t, s); \
    ht = (t); hs = (s); hn = n_; \
    ht->nomm = 0;  /* Clear metamethod cache. */ \
    if (LJ_UNLIKELY(!ISKEY(n_, k_, s))) goto tsetstr_next; \
    if (LJ_UNLIKELY(n_->val.u64 == NILV)) goto tsetstr_nil; \
    if (LJ_UNLIKELY(isblack(obj2gco(ht)))) \
      lj_gc_barrierback(DISP2G(), ht); \
    ((Node *)n_)->val = base[ra]; \
    NEXT; \
  } while (0)

#else

/* Find string key. V is set to the value or nil. */
#define FINDSTR(v, t, s) \
  do { \
    const Node *n_ = &noderef((t)->node)[(s)->sid & (t)->hmask]; \
    KEYDEF(k_, s); \
    v = NILV; \
    do { \
      if (LJ_LIKELY(ISKEY(n_, k_, s))) { v = n_->val.u64; break; } \
    } while ((n_ = nextnode(n_))); \
  } while (0)

#define TGETSTR(t, s, miss) \
  do { \
    const Node *n_ = &noderef((t)->node)[(s)->sid & (t)->hmask]; \
    KEYDEF(k_, s); \
    do { \
      if (LJ_LIKELY(ISKEY(n_, k_, s))) { \
	uint64_t v_ = n_->val.u64; \
	if (LJ_UNLIKELY(v_ == NILV)) break; \
	base[ra].u64 = v_; \
	NEXT; \
      } \
    } while ((n_ = nextnode(n_))); \
    if (LJ_UNLIKELY(!NOMM(tabref((t)->metatable), MM_index))) miss; \
    base[ra].u64 = NILV; \
    NEXT; \
  } while (0)

#define TSETSTR(t, s) \
  do { \
    Node *n_ = &noderef((t)->node)[(s)->sid & (t)->hmask]; \
    KEYDEF(k_, s); \
    (t)->nomm = 0;  /* Clear metamethod cache. */ \
    do { \
      if (LJ_LIKELY(ISKEY(n_, k_, s))) { \
	if (LJ_UNLIKELY(n_->val.u64 == NILV) && \
	    !NOMM(tabref((t)->metatable), MM_newindex)) break; \
	if (LJ_UNLIKELY(isblack(obj2gco(t)))) \
	  lj_gc_barrierback(DISP2G(), (t)); \
	n_->val = base[ra]; \
	NEXT; \
      } \
    } while ((n_ = nextnode(n_))); \
    SLOW(tset); \
  } while (0)

#endif

#define TGETINT(t, i, miss) \
  do { \
    if (LJ_UNLIKELY((uint32_t)(i) >= (t)->asize)) miss; \
    uint64_t v_ = tvref((t)->array)[(uint32_t)(i)].u64; \
    if (LJ_UNLIKELY(v_ == NILV) && \
	!NOMM(tabref((t)->metatable), MM_index)) SLOW(tget); \
    base[ra].u64 = v_; \
    NEXT; \
  } while (0)

#define TSETINT(t, i) \
  do { \
    if (LJ_UNLIKELY((uint32_t)(i) >= (t)->asize)) SLOW(tset); \
    TValue *o_ = &tvref((t)->array)[(uint32_t)(i)]; \
    if (LJ_UNLIKELY(o_->u64 == NILV) && \
	!NOMM(tabref((t)->metatable), MM_newindex)) SLOW(tset); \
    if (LJ_UNLIKELY(isblack(obj2gco(t)))) \
      lj_gc_barrierback(DISP2G(), (t)); \
    *o_ = base[ra]; \
    NEXT; \
  } while (0)

#define FORLOOP(jumpif) \
  do { \
    double idx_ = o[0].n, stop_ = o[1].n; \
    o[3].n = idx_; \
    if (LJ_LIKELY(o[2].it64 >= 0) ? idx_ <= stop_ : stop_ <= idx_) { \
      if (jumpif) JUMP(rd); \
    } else { \
      if (!(jumpif)) JUMP(rd); \
    } \
    NEXT; \
  } while (0)

#define UVPTR(i)	(&gcref(CURFUNC()->l.uvptr[(i)])->uv)

/* -- Bytecode handlers --------------------------------------------------- */

#if !LJ_VM_TAIL
/* IDs of fast functions with a handler. */
enum {
#define FFENUM(name)	ASMFF_##name,
FFASMDEF(FFENUM)
#undef FFENUM
  ASMFF__MAX
};

/* Pseudo-instructions to enter the interpreter in the middle. */
enum { VMOP_RETURN = BC__MAX+ASMFF__MAX, VMOP_FFRES, VMOP_ENTER };
static const BCIns vm_entry[] = { VMOP_RETURN, VMOP_FFRES, VMOP_ENTER };
#endif

#endif  /* !VM_HOOKCOPY */

#if LJ_VM_TAIL
OP(RET); OPC(RETURN); OPX(TGETINDEX); OPX(TGETBASEMT); OPX(TGETHASH); OPX(LENTAB); OPX(FFBYTEAT); OPX(FFRES); OPX(FFFALLBACK);
OPX(FFIPAIRSHASH); OPC(TRAP);
#else
#undef VM_HOOKS
#undef VMHEADER
#if LJ_TARGET_WASM || defined(VM_HOOKCOPY)
#define VMHEADER(op, label)	label:
#else
#define VMHEADER(op, label)	case op: label: __attribute__((unused));
#endif
#ifdef VM_HOOKCOPY
#define VM_HOOKS	1
static LJ_NOINLINE int vm_run_hook(VMRun *r)
#else
#define VM_HOOKS	0
static LJ_NOINLINE int vm_run_fast(VMRun *r)
#endif
{
  lua_State *L = r->L;
  TValue *base = L->base;
  const TValue *kbase = r->kbase;
  const BCIns *pc = r->pc;
  global_State *gl = G(L);
  VMOpnd ra, rd = r->rd;
  VMOpnd op;
  int skiphook = 0;
#if LJ_TARGET_WASM
  const Node *hn;  /* Search for a string key in a hash chain. */
  const GCstr *hs;
  GCtab *ht;
#endif
#if LJ_VM_REENTER
  r->budget = LJ_VM_REENTER;
#endif
  UNUSED(skiphook);
  switch (r->how) {
  case VMRUN_NEXT: break;
  case VMRUN_REDO:
    pc--;
    skiphook = 1;
    if (bc_op(*pc) >= GG_LEN_SDISP) pc = &vm_entry[2];
    break;
  case VMRUN_ENTER: pc = &vm_entry[2]; break;
  case VMRUN_RET: pc = &vm_entry[0]; break;
  default: pc = &vm_entry[1]; break;
  }
  NEXT;
switchcopy:
  L->base = base;
  r->pc = pc; r->kbase = kbase;
  return VMRUN_AGAIN;
/* Return from a slow path. */
#define SLOWRET(enter_) \
  CALLLOAD(); \
  base = L->base; \
  if (LJ_LIKELY(pc != NULL)) { MODECHECK(VMRUN_NEXT); NEXT; } \
  rd = (VMOpnd)(L->top - base) + 1; \
  kbase = vm_kbase_below(base, kbase); \
  pc = FUNCPC(CURFUNC()); \
  MODECHECK(VMRUN_ENTER); \
  enter_
slowret: SLOWRET(ENTER);
slowfuncret: SLOWRET(ENTERAGAIN);
#undef SLOWRET
fetch: __attribute__((unused));
  /* The handlers increment the PC. Otherwise both values would be live. */
  op = *(const uint8_t *)pc;
#ifdef VM_HOOKCOPY
  if (op >= VMOP_RETURN) {
    /* Keep SKIPHOOK for VMOP_ENTER. */
  } else if (skiphook) {
    skiphook = 0;
  } else {
    uint32_t mode = *(volatile uint8_t *)&gl->dispatchmode;
    if (mode == 0) {
      pc++;
      SWITCHCOPY(VMRUN_REDO);
    } else if ((mode & DISPMODE_PROF)) {
      base = vm_profhook(L, base, pc+1);
      NEXT;  /* Dispatch again. Another hook may still be active. */
    } else if ((mode & DISPMODE_INS)) {
      base = vm_inshook(L, base, pc+1);
    } else if ((mode & DISPMODE_RET) && bc_isret((BCOp)op)) {
      base = vm_rethook(L, base, pc+1);
    }
  }
#endif
execute: __attribute__((unused));
  switch (op) {
#endif

  /* -- Comparison ops ---------------------------------------------------- */

  COMPARE(ISLT, NUMLT(a, b))
  COMPARE(ISGE, !NUMLT(a, b))
  COMPARE(ISLE, NUMLE(a, b))
  COMPARE(ISGT, !NUMLE(a, b))

  EQUALV(ISEQV, 0)
  EQUALV(ISNEV, 1)
  EQUALS(ISEQS, 0)
  EQUALS(ISNES, 1)
  EQUALN(ISEQN, 0)
  EQUALN(ISNEN, 1)
  EQUALP(ISEQP, 0)
  EQUALP(ISNEP, 1)

  /* -- Unary test and copy ops ------------------------------------------- */

  OP(ISTC)
  {
    TValue v = base[rd];
    if (ISTRUTHY(v.u64)) { base[ra] = v; TAKEN(); NEXT; }
    pc++;
    NEXT;
  }

  OP(ISFC)
  {
    TValue v = base[rd];
    if (!ISTRUTHY(v.u64)) { base[ra] = v; TAKEN(); NEXT; }
    pc++;
    NEXT;
  }

  OP(IST) { BRANCH(ISTRUTHY(base[rd].u64)); }
  OP(ISF) { BRANCH(!ISTRUTHY(base[rd].u64)); }

  OP(ISTYPE)
  {
    if (LJ_UNLIKELY(rd >= (BCX__MIN << 8))) {
      if (LJ_UNLIKELY((rd >> 8) == BCX_VARGT)) CALLOUT(vargt);
      base[ra].n = lj_vm_floor(base[rd & 0xff].n);
      NEXT;
    }
    if (LJ_UNLIKELY(TAGOF(base[ra].u64) + (uint32_t)rd != 0)) SLOW(istype);
    NEXT;
  }

  OP(ISNUM)
  {
    if (LJ_UNLIKELY(!ISNUMV(base[ra].u64))) SLOW(istype);
    NEXT;
  }

  /* -- Unary ops --------------------------------------------------------- */

  OP(MOV) { base[ra] = base[rd]; NEXT; }

  OP(NOT)
  {
    base[ra].u64 = PRIV(1 + (uint64_t)!ISTRUTHY(base[rd].u64));
    NEXT;
  }

  OP(UNM)
  {
    if (LJ_UNLIKELY(!ISNUMV(base[rd].u64))) SLOW(arith);
    base[ra].n = NUMNEG(base[rd]);
    NEXT;
  }

  OP(LEN)
  {
    GETSTRG(s, base[rd].u64, JUMPOP(LENTAB));
    base[ra].n = (double)(int32_t)s->len;
    NEXT;
  }

  OPX(LENTAB)
  {
    GETTAB(t, base[rd].u64, SLOW(len));
#if LJ_52
    if (!NOMM(tabref(t->metatable), MM_len)) SLOW(len);
#endif
    CALLSAVE(); CALLSAVEPC();
    MSize len = lj_tab_len(t);
    CALLLOAD(); CALLLOADPC(); CALLDECODE();
    base[ra].n = (double)(int32_t)len;
    NEXT;
  }

  /* -- Binary ops -------------------------------------------------------- */

  ARITH(ADD, x + y)
  ARITH(SUB, x - y)
  ARITH(MUL, x * y)
  ARITH(DIV, x / y)
  ARITH(MOD, vm_modfloor(x, y))

  OP(POW)
  {
    LOADNUM2(x, y, &base[RB], &base[RC], SLOW(arith));
    CALLSAVE(); CALLSAVEPC();
    x = pow(x, y);
    CALLLOAD(); CALLLOADPC(); CALLDECODE();
    base[ra].n = x;
    NEXT;
  }

  OP(CAT)
  {
    CALLSAVE();
    pc = vm_cat(L, base, pc, kbase, rd);
    CALLLOAD();
    base = L->base;
    if (LJ_LIKELY(pc != NULL)) { MODECHECK(VMRUN_NEXT); NEXT; }
    rd = (VMOpnd)(L->top - base) + 1;  /* Call __concat metamethod. */
    kbase = vm_kbase_below(base, kbase);
    pc = FUNCPC(CURFUNC());
    MODECHECK(VMRUN_ENTER);
    ENTER;
  }

  /* -- Bitwise ops ------------------------------------------------------- */

  OP(BNOT)
  {
    const TValue *x = &base[rd];
    if (LJ_UNLIKELY(!ISNUMV(x->u64))) SLOW(bitop);
    base[ra].n = (double)(int32_t)~vm_num2bit(x->n);
    NEXT;
  }

  BITOP(BAND, a & b)
  BITOP(BOR, a | b)
  BITOP(BXOR, a ^ b)
  BITOP(BSHL, a << (b & 31))
  BITOP(BSHR, a >> (b & 31))
  BITOP(BSAR, (int32_t)a >> (b & 31))

  /* -- Constant ops ------------------------------------------------------ */

  OP(KSTR) { base[ra].u64 = MKV(KSTR(rd), LJ_TSTR); NEXT; }

  OP(KCDATA)
  {
#if LJ_HASFFI
    base[ra].u64 = MKV(vm_kgc(kbase, rd), LJ_TCDATA);
#endif
    NEXT;
  }

  OP(KSHORT) { base[ra].n = (double)(int16_t)rd; NEXT; }
  OP(KNUM) { base[ra] = kbase[rd]; NEXT; }
  OP(KPRI) { base[ra].u64 = PRIV(rd); NEXT; }

  OP(KNIL)
  {
    TValue *o = base + ra, *oe = base + rd;
    do { o->u64 = NILV; o++; } while (o <= oe);
    NEXT;
  }

  /* -- Upvalue and function ops ------------------------------------------ */

  OP(UGET) { base[ra] = *uvval(UVPTR(rd)); NEXT; }

  OP(USETV)
  {
    GCupval *uv = UVPTR(ra);
    *uvval(uv) = base[rd];
    if (LJ_UNLIKELY(isblack(obj2gco(uv)))) { if (uv->closed) SLOW(barrieruv); }
    NEXT;
  }

  OP(USETS)
  {
    GCupval *uv = UVPTR(ra);
    uvval(uv)->u64 = MKV(KSTR(rd), LJ_TSTR);
    if (LJ_UNLIKELY(isblack(obj2gco(uv)))) { if (uv->closed) SLOW(barrieruv); }
    NEXT;
  }

  OP(USETN) { *uvval(UVPTR(ra)) = kbase[rd]; NEXT; }
  OP(USETP) { uvval(UVPTR(ra))->u64 = PRIV(rd); NEXT; }

  OP(UCLO)
  {
    if (gcref(L->openupval) != NULL) SLOW(uclo);
    JUMP(rd);
    NEXT;
  }

  OP(FNEW) { CALLOUT(fnew); }

  /* -- Table ops --------------------------------------------------------- */

  OP(TNEW) { CALLOUT(tnew); }
  OP(TDUP) { CALLOUT(tdup); }

  OP(GGET)
  {
    GCtab *t = tabref(CURFUNC()->l.env);
    GCstr *s = KSTR(rd);
    TGETSTR(t, s, SLOW(tget));
  }

  OP(GSET)
  {
    GCtab *t = tabref(CURFUNC()->l.env);
    GCstr *s = KSTR(rd);
    TSETSTR(t, s);
  }

  OP(TGETV)
  {
    TValue k = base[RC];
    GETTAB(t, base[RB].u64, SLOW(tget));
    int32_t i = vm_num2idx(k.n);
    if (LJ_LIKELY((double)i == k.n)) TGETINT(t, i, JUMPOP(TGETHASH));  /* False for non-numbers. */
    if (TAGOF(k.u64) != LJ_TSTR) SLOW(tget);
    GCstr *s = STRV(k.u64);
    TGETSTR(t, s, SLOW(tget));
  }

  /* Integer key, which is not in the array part. */
  OPX(TGETHASH)
  {
    CALLSAVE(); CALLSAVEPC();
    cTValue *o = lj_tab_getinth(TABV(base[RB].u64), vm_num2int(base[RC].n));
    CALLLOAD(); CALLLOADPC(); CALLDECODE();
    GCtab *t = TABV(base[RB].u64);
    uint64_t v = o ? o->u64 : NILV;
    if (LJ_UNLIKELY(v == NILV) &&
	!NOMM(tabref(t->metatable), MM_index)) SLOW(tget);
    base[ra].u64 = v;
    NEXT;
  }

  OP(TGETS)
  {
    GETTAB(t, base[RB].u64, JUMPOP(TGETBASEMT));
    GCstr *s = KSTR(RC);
    TGETSTR(t, s, JUMPOP(TGETINDEX));
  }

  /* Follow a chain of __index tables. */
  /* Method of a string. */
  OPX(TGETBASEMT)
  {
    const GCstr *s = KSTR(RC), *mmname = mmname_str(DISP2G(), MM_index);
    const GCtab *t = tabref(DISP2G()->gcroot[GCROOT_BASEMT + ~LJ_TSTR]);
    uint64_t v;
    if (LJ_UNLIKELY(TAGOF(base[RB].u64) != LJ_TSTR || !t)) SLOW(tget);
    FINDSTR(v, t, mmname);
    if (LJ_UNLIKELY(TAGOF(v) != LJ_TTAB)) SLOW(tget);
    t = TABV(v);
    FINDSTR(v, t, s);
    if (LJ_UNLIKELY(v == NILV)) SLOW(tget);
    base[ra].u64 = v;
    NEXT;
  }

  OPX(TGETINDEX)
  {
    const GCtab *t = TABV(base[RB].u64);
    const GCstr *s = KSTR(RC), *mmname = mmname_str(DISP2G(), MM_index);
    uint64_t v;
    int loop;
    for (loop = 0; loop < LJ_MAX_IDXCHAIN; loop++) {
      const GCtab *mt = tabref(t->metatable);
      if (NOMM(mt, MM_index)) { base[ra].u64 = NILV; NEXT; }
      FINDSTR(v, mt, mmname);
      if (LJ_UNLIKELY(TAGOF(v) != LJ_TTAB)) break;
      t = TABV(v);
      FINDSTR(v, t, s);
      if (LJ_LIKELY(v != NILV)) { base[ra].u64 = v; NEXT; }
    }
    SLOW(tget);
  }

  OP(TGETB)
  {
    GETTAB(t, base[RB].u64, SLOW(tget));
    TGETINT(t, RC, SLOW(tget));
  }

  OP(TGETR)
  {
    GCtab *t = TABV(base[RB].u64);
    uint32_t i = (uint32_t)vm_num2int(base[RC].n);
    if (LJ_UNLIKELY(i >= t->asize)) SLOW(tgetr);
    base[ra] = tvref(t->array)[i];
    NEXT;
  }

  OP(TSETV)
  {
    TValue k = base[RC];
    GETTAB(t, base[RB].u64, SLOW(tset));
    int32_t i = vm_num2idx(k.n);
    if (LJ_LIKELY((double)i == k.n)) TSETINT(t, i);  /* False for non-numbers. */
    if (TAGOF(k.u64) != LJ_TSTR) SLOW(tset);
    GCstr *s = STRV(k.u64);
    TSETSTR(t, s);
  }

  OP(TSETS)
  {
    GETTAB(t, base[RB].u64, SLOW(tset));
    GCstr *s = KSTR(RC);
    TSETSTR(t, s);
  }

  OP(TSETB)
  {
    GETTAB(t, base[RB].u64, SLOW(tset));
    TSETINT(t, RC);
  }

  OP(TSETM) { CALLOUT(tsetm); }

  OP(TSETR)
  {
    GCtab *t = TABV(base[RB].u64);
    uint32_t i = (uint32_t)vm_num2int(base[RC].n);
    if (LJ_UNLIKELY(i >= t->asize || isblack(obj2gco(t)))) SLOW(tsetr);
    tvref(t->array)[i] = base[ra];
    NEXT;
  }

  /* -- Calls and vararg handling ----------------------------------------- */

  /* RD = nargs+1. The header of the called function does the rest. */
#define DOCALL() \
  do { \
    GETFUNC(fn, base[ra].u64, SLOW(call)); \
    base += ra + 2; \
    base[-1].u64 = (uint64_t)(uintptr_t)pc; \
    pc = FUNCPC(fn); \
    ENTER; \
  } while (0)

  OP(CALLM) { rd = RC + L->multres; DOCALL(); }
  OP(CALL) { rd = RC; DOCALL(); }

#define DOCALLT() \
  do { \
    TValue *o = base + ra; \
    uint64_t fv = o->u64, link; \
    VMOpnd i_; \
    GETFUNC(fn, fv, SLOW(callt)); \
    link = base[-1].u64; \
    if (LJ_UNLIKELY((link & FRAME_TYPEP) == FRAME_VARG)) \
      base = (TValue *)((char *)base - (link - FRAME_VARG)); \
    base[-2].u64 = fv; \
    o += 2; \
    for (i_ = 0; i_ + 1 < rd; i_++) base[i_] = o[i_]; \
    if (LJ_UNLIKELY(fn->c.ffid > FF_C)) kbase = vm_kbase_below(base, kbase); \
    pc = FUNCPC(fn); \
    ENTER; \
  } while (0)

  OP(CALLMT) { rd += L->multres; DOCALLT(); }
  OP(CALLT) { DOCALLT(); }

  OP(ITERC)
  {
    TValue *o = base + ra;
    o[2] = o[-2];
    o[3] = o[-1];
    o[0] = o[-3];
    rd = 3;
    GETFUNC(fn, o[0].u64, SLOW(call));
    base = o + 2;
    base[-1].u64 = (uint64_t)(uintptr_t)pc;
    pc = FUNCPC(fn);
    ENTER;
  }

  OP(ITERN)
  {
    TValue *o = base + ra;
    GCtab *t = TABV(o[-2].u64);
    uint32_t i = o[-1].u32.lo, asize = t->asize;
    LOOPCHECK();
    pc++;
    for (; i < asize; i++) {
      uint64_t v = tvref(t->array)[i].u64;
      if (LJ_LIKELY(v != NILV)) {
	o[1].u64 = v;
	o[0].n = (double)(int32_t)i;
	o[-1].u32.lo = i + 1;
	JUMP(PC_RD(pc));
	NEXT;
      }
    }
    for (i -= asize; i <= t->hmask; i++) {
      const Node *n = &noderef(t->node)[i];
      uint64_t v = n->val.u64;
      if (LJ_LIKELY(v != NILV)) {
	o[0] = n->key;
	o[1].u64 = v;
	o[-1].u32.lo = i + asize + 1;
	JUMP(PC_RD(pc));
	NEXT;
      }
    }
    NEXT;
  }

  OP(ISNEXT)
  {
    TValue *o = base + ra;
    const BCIns *target = pc + ((ptrdiff_t)rd - BCBIAS_J);
    if (LJ_LIKELY(TAGOF(o[-3].u64) == LJ_TFUNC &&
		  TAGOF(o[-2].u64) == LJ_TTAB && o[-1].u64 == NILV &&
		  FUNCV(o[-3].u64)->c.ffid == FF_next)) {
      o[-1].u64 = (uint64_t)LJ_KEYINDEX << 32;  /* Initialize control var. */
    } else {  /* Despecialize bytecode if any of the checks fail. */
      setbc_op((BCIns *)(uintptr_t)pc - 1, BC_JMP);
      setbc_op((BCIns *)(uintptr_t)target, BC_ITERC);
    }
    pc = target;
    NEXT;
  }

  OP(VARG)
  {
    TValue *o = base + ra, *oe;
    /* May be above base-2, if there were less arguments than parameters. */
    TValue *v = (TValue *)((char *)base - (base[-1].u64 - FRAME_VARG)) + RC;
    TValue *ve = base - 2;
    ptrdiff_t n;
    if (RB) {  /* Copy a fixed number of varargs. */
      oe = o + RB - 1;
      while (o < oe && v < ve) *o++ = *v++;
      for (; o < oe; o++) o->u64 = NILV;
      NEXT;
    }
    n = v < ve ? ve - v : 0;
    L->multres = (uint32_t)n + 1;
    if (LJ_UNLIKELY(o + n > tvref(L->maxstack))) SLOW(growvarg);
    while (v < ve) *o++ = *v++;
    NEXT;
  }

  /* -- Returns ----------------------------------------------------------- */

  /* Return N-1 results at O to the Lua function above LINK. */
#define RETURNLUA(link, o) \
  do { \
    TValue *d_ = base - 2; \
    VMOpnd n_, want_ = PC_RB(link); \
    L->multres = (uint32_t)rd; \
    for (n_ = 1; n_ < rd; n_++) *d_++ = *(o)++; \
    for (; n_ < want_; n_++) { d_->u64 = NILV; d_++; } \
    base -= (size_t)PC_RA(link) + 2; \
    SETKBASE(); \
    pc = (link); \
    NEXT; \
  } while (0)

  /* RD = nresults+1. */
  OP(RETM) { rd += L->multres; JUMPOP(RET); }

  OP(RET)
  {
    const BCIns *link = FRAMEPC(base);
    TValue *o;
    VMOpnd n;
    while (LJ_UNLIKELY(((uintptr_t)link & FRAME_TYPE) != FRAME_LUA)) {
      if (((uintptr_t)link & FRAME_TYPEP) != FRAME_VARG) {
	pc = link;
	JUMPOP(RETURN);
      }
      n = ((uintptr_t)link - FRAME_VARG) >> 3;
      base -= n;
      ra += n;
      link = FRAMEPC(base);
    }
    o = base + ra;
    RETURNLUA(link, o);
  }

  OP(RET0)
  {
    const BCIns *link = FRAMEPC(base);
    if (LJ_UNLIKELY(((uintptr_t)link & FRAME_TYPE) != FRAME_LUA)) JUMPOP(RET);
    if (LJ_UNLIKELY(PC_RB(link) > 1)) JUMPOP(RET);
    L->multres = 1;
    base -= (size_t)PC_RA(link) + 2;
    SETKBASE();
    pc = link;
    NEXT;
  }

  OP(RET1)
  {
    const BCIns *link = FRAMEPC(base);
    if (LJ_UNLIKELY(((uintptr_t)link & FRAME_TYPE) != FRAME_LUA)) JUMPOP(RET);
    if (LJ_UNLIKELY(PC_RB(link) > 2)) JUMPOP(RET);
    L->multres = 2;
    base[-2] = base[ra];
    base -= (size_t)PC_RA(link) + 2;
    SETKBASE();
    pc = link;
    NEXT;
  }

  /* General return for any frame type. PC = frame link, RD = nresults+1,
  ** BASE+RA = first result (RA may be negative).
  */
  OPC(RETURN)
  {
    TValue *o = base + (ptrdiff_t)ra;
    for (;;) {
      uint64_t link = (uint64_t)(uintptr_t)pc;
      TValue *pbase;
      if ((link & FRAME_TYPE) == FRAME_LUA) {
	RETURNLUA(pc, o);
      } else if ((link & FRAME_TYPE) == FRAME_C) {
	LEAVE(vm_leave(L, base, o, (MSize)rd, link));
      }
      pbase = (TValue *)((char *)base - (link & ~(uint64_t)FRAME_TYPEP));
      if ((link & FRAME_P)) {  /* Return from pcall or xpcall. */
	base = pbase;
	pc = FRAMEPC(base);  /* Prepending may overwrite the pcall frame. */
	o--;
	setboolV(o, 1);
	rd++;
      } else if ((link & FRAME_TYPEP) == FRAME_VARG) {
	base = pbase;
	pc = FRAMEPC(base);
      } else {  /* Continuation. */
	o[rd-1].u64 = NILV;  /* Ensure one valid result. */
#if LJ_HASFFI
	if (base[-4].u64 == LJ_CONT_FFI_CALLBACK)
	  LEAVE(vm_leave_callback(L, base, o, link));
#endif
	if (base[-4].u64 == LJ_CONT_HOOK) {  /* Continue from hook yield. */
	  L->multres = base[-5].u32.lo;  /* Restore MULTRES for *M ins. */
	  pc = (const BCIns *)(uintptr_t)base[-3].u64 + 1;
	  base = pbase;
	  SETKBASE();
	  REDISPATCH;
	}
	L->top = o;
	if (base[-4].u64 != LJ_CONT_TAILCALL)
	  kbase = FUNCK(FUNCV(pbase[-2].u64));
	SLOW(cont);
      }
    }
  }

  /* -- Loops and branches ------------------------------------------------ */

  OP(FORI)
  {
    TValue *o = base + ra;
    if (LJ_UNLIKELY(!ISNUMV(o[0].u64) || !ISNUMV(o[1].u64) ||
		    !ISNUMV(o[2].u64))) SLOW(for);
    FORLOOP(0);
  }

  OP(FORL)
  {
    TValue *o = base + ra;
    LOOPCHECK();
    o[0].n += o[2].n;
    FORLOOP(1);
  }

  OP(ITERL)
  {
    TValue *o = base + ra;
    LOOPCHECK();
    if (o->u64 != NILV) { o[-1] = *o; JUMP(rd); NEXT; }
    NEXT;
  }

  /* Every other loop has one of these. */
  OP(LOOP) { LOOPCHECK(); NEXT; }
  OP(JMP) { JUMP(rd); NEXT; }

  /* -- Function headers -------------------------------------------------- */

  /* BASE = new base, RA = framesize, RD = nargs+1. */
  OPH(FUNCF)
  {
    const GCproto *pt = PCPROTO(pc-1);
    if (LJ_UNLIKELY(base + ra > tvref(L->maxstack))) SLOW(growf);
    LOOPCHECK();
    kbase = PROTOK(pt);
    for (; LJ_UNLIKELY(rd <= pt->numparams); rd++) base[rd-1].u64 = NILV;
    NEXT;
  }

  OPH(FUNCV)
  {
    const GCproto *pt = PCPROTO(pc-1);
    TValue *nb = base + rd + 1, *o = base;
    VMOpnd n;
    if (LJ_UNLIKELY(nb + ra > tvref(L->maxstack))) SLOW(growf);
    LOOPCHECK();
    nb[-2] = base[-2];
    nb[-1].u64 = (rd + 1)*8 + FRAME_VARG;
    kbase = PROTOK(pt);
    base = nb;
    for (n = pt->numparams; n; n--, o++, nb++) {
      if (o < base-2) {
	*nb = *o;
	o->u64 = NILV;  /* Clear old fixarg slot (help the GC). */
      } else {
	nb->u64 = NILV;
      }
    }
    NEXT;
  }

#define DOFUNCC(callexpr) \
  do { \
    global_State *g = DISP2G(); \
    TValue *top = base + rd - 1; \
    ptrdiff_t n; \
    if (LJ_UNLIKELY(top + LUA_MINSTACK > tvref(L->maxstack))) SLOW(growc); \
    L->base = base; \
    L->top = top; \
    setvmstate(g, C); \
    CALLSAVE(); \
    n = (callexpr); \
    if (LJ_UNLIKELY(n < 0)) LEAVE(LUA_YIELD); \
    CALLLOAD(); \
    base = L->base; \
    setgcref(g->cur_L, obj2gco(L)); \
    setvmstate(g, INTERP); \
    ra = (VMOpnd)((L->top - base) - n); \
    rd = (VMOpnd)n + 1; \
    pc = FRAMEPC(base); \
    MODECHECK(VMRUN_RET); \
    JUMPOP(RET); \
  } while (0)

  OPH(FUNCC) { DOFUNCC(CURFUNC()->c.f(L)); }
  /* Call through the wrapper function set by LUAJIT_MODE_WRAPCFUNC. */
  OPH(FUNCCW)
  {
    DOFUNCC(((int (*)(lua_State *, lua_CFunction))g->wrapf)(
      L, CURFUNC()->c.f));
  }

  /* -- Fast functions ---------------------------------------------------- */

  /* Entered through the pseudo-instruction at fn->c.pc. RD = nargs+1.
  ** Results go to BASE[-2] upwards. KBASE already belongs to the caller.
  */
#if LJ_VM_TAIL
#define FF(name)	OP(ff_##name)
#else
#define FF(name)	VMHEADER(BC__MAX+ASMFF_##name, op_ff_##name)
#endif

#define FALLBACK	JUMPOP(FFFALLBACK)
#define CHECKNARGS(n)	do { if (LJ_UNLIKELY(rd < (n)+1)) FALLBACK; } while (0)
#define CHECKNUM(v) \
  do { \
    if (LJ_UNLIKELY(NOTNUM1(v))) { if (!ISNUMV((v).u64)) FALLBACK; } \
  } while (0)
#define CHECKNUM2(v, w) \
  do { \
    if (LJ_UNLIKELY(NOTNUM2(v, w))) { \
      if (!ISNUMV((v).u64) || !ISNUMV((w).u64)) FALLBACK; \
    } \
  } while (0)
/* Must be used before anything has been changed: a finalizer may have set
** a hook, which runs the fast function again.
*/
#define FFGCCHECK() \
  do { \
    if (LJ_UNLIKELY(lj_gc_needstep(DISP2G()))) { \
      CALLSAVE(); CALLSAVEPC(); \
      base = vm_ffgcstep(L, base, pc, rd); \
      CALLLOAD(); CALLLOADPC(); \
      CALLAGAIN(rd = (VMOpnd)(L->top - base) + 1); \
      MODECHECK(VMRUN_REDO); \
    } \
  } while (0)

  /* Return N results. STORE may overwrite the frame link. */
#define FFRETPC(n)	do { rd = (n)+1; JUMPOP(FFRES); } while (0)
#define FFRET(n, store)	do { pc = FRAMEPC(base); store; FFRETPC(n); } while (0)
#define FFRETV(v)	FFRET(1, base[-2].u64 = (v))
#define FFRETN(x)	FFRET(1, base[-2].n = (x))
#define FFRETBIT(x)	FFRETN((double)(int32_t)(x))

  /* Return of all fast functions. PC = frame link, RD = nresults+1. */
  OPX(FFRES)
  {
    VMOpnd n, want;
    L->multres = (uint32_t)rd;
    if (LJ_UNLIKELY(((uintptr_t)pc & FRAME_TYPE) != FRAME_LUA)) {
      ra = (VMOpnd)-2;
      JUMPOP(RETURN);
    }
    want = PC_RB(pc);
    for (n = rd; n < want; n++) base[(ptrdiff_t)n-3].u64 = NILV;
    base -= (size_t)PC_RA(pc) + 2;
    NEXT;
  }

  /* Call the fallback handler of a fast function. */
  OPX(FFFALLBACK)
  {
    TValue *top = base + rd - 1;
    int n;
    pc = FRAMEPC(base);  /* Fallback may overwrite it with a result. */
    vm_savepc(L, pc);  /* Redundant (but a defined value). */
    L->base = base;
    L->top = top;
    if (LJ_UNLIKELY(top + LUA_MINSTACK > tvref(L->maxstack))) SLOW(growc);
    CALLSAVE();
    n = CURFUNC()->c.f(L);
    CALLLOAD();
    /* Either throws an error, or recovers and returns -1, 0 or nresults+1. */
    base = L->base;
    rd = (VMOpnd)(ptrdiff_t)n;
    if (LJ_LIKELY(n > 0)) { MODECHECK(VMRUN_FFRES); JUMPOP(FFRES); }
    rd = (VMOpnd)(L->top - base) + 1;
    if (n < 0) SLOW(fftailcall);
    pc = FUNCPC(CURFUNC());  /* Returned 0: retry fast path. */
    MODECHECK(VMRUN_ENTER);
    ENTERAGAIN;
  }

  /* -- Base library: checks ---------------------------------------------- */

  FF(assert)
  {
    CHECKNARGS(1);
    if (LJ_UNLIKELY(!ISTRUTHY(base[0].u64))) FALLBACK;
    pc = FRAMEPC(base);
    for (ra = 1; ra < rd; ra++) base[(ptrdiff_t)ra-3] = base[ra-1];
    JUMPOP(FFRES);
  }

  FF(type)
  {
    CHECKNARGS(1);
    uint32_t t = TAGOF(base[0].u64);
    FFRETV(CURFUNC()->c.upvalue[~(t < LJ_TISNUM ? LJ_TISNUM : t)].u64);
  }

  /* -- Base library: iterators ------------------------------------------- */

  FF(next)
  {
    CHECKNARGS(1);
    if (LJ_UNLIKELY(rd == 2)) base[1].u64 = NILV;  /* Set missing 2nd arg. */
    GETTAB(t, base[0].u64, FALLBACK);
    pc = FRAMEPC(base);
    CALLSAVE(); CALLSAVEPC();
    int res = lj_tab_next(t, base+1, base-2);
    CALLLOAD(); CALLLOADPC();
    if (LJ_LIKELY(res > 0)) FFRETPC(2);  /* Key and value are already in place. */
    if (LJ_UNLIKELY(res < 0)) { rd = 3; FALLBACK; }  /* Invalid key. */
    FFRETV(NILV);
  }

  FF(pairs)
  {
    CHECKNARGS(1);
    TValue tv = base[0];
    GETTAB(t, tv.u64, FALLBACK);
#if LJ_52
    if (gcref(t->metatable) != NULL) FALLBACK;
#else
    UNUSED(t);
#endif
    pc = FRAMEPC(base);
    base[-2] = CURFUNC()->c.upvalue[0];
    base[-1] = tv;
    base[0].u64 = NILV;
    FFRETPC(3);
  }

  FF(ipairs_aux)
  {
    CHECKNARGS(2);
    GETTAB(t, base[0].u64, FALLBACK);
    CHECKNUM(base[1]);
    int32_t i = (int32_t)((uint32_t)vm_num2int(base[1].n) + 1);
    if (LJ_UNLIKELY((uint32_t)i >= t->asize)) JUMPOP(FFIPAIRSHASH);
    uint64_t v = tvref(t->array)[(uint32_t)i].u64;
    if (LJ_UNLIKELY(v == NILV)) FFRET(0, (void)0);
    FFRET(2, (base[-2].n = (double)i, base[-1].u64 = v));
  }

  /* Separate, so the hot path of ipairs_aux doesn't have a C call. */
  OPX(FFIPAIRSHASH)
  {
    int32_t i = (int32_t)((uint32_t)vm_num2int(base[1].n) + 1);
    CALLSAVE();
    cTValue *o = vm_tab_getint(TABV(base[0].u64), i);
    CALLLOAD();
    CALLAGAIN(i = (int32_t)((uint32_t)vm_num2int(base[1].n) + 1));
    if (!o || tvisnil(o)) FFRET(0, (void)0);
    uint64_t v = o->u64;
    FFRET(2, (base[-2].n = (double)i, base[-1].u64 = v));
  }

  FF(ipairs)
  {
    CHECKNARGS(1);
    TValue tv = base[0];
    GETTAB(t, tv.u64, FALLBACK);
#if LJ_52
    if (gcref(t->metatable) != NULL) FALLBACK;
#else
    UNUSED(t);
#endif
    pc = FRAMEPC(base);
    base[-2] = CURFUNC()->c.upvalue[0];
    base[-1] = tv;
    base[0].n = 0;
    FFRETPC(3);
  }

  /* -- Base library: getters and setters --------------------------------- */

  FF(getmetatable)
  {
    CHECKNARGS(1);
    uint64_t v = base[0].u64, res = NILV;
    uint32_t t = TAGOF(v);
    const GCtab *mt;
    if (t == LJ_TTAB || t == LJ_TUDATA)
      mt = tabref(TABV(v)->metatable);
    else
      mt = tabref(DISP2G()->gcroot[GCROOT_BASEMT +
				   ~(t < LJ_TISNUM ? LJ_TISNUM : t)]);
    if (mt) {
      const GCstr *s = mmname_str(DISP2G(), MM_metatable);
      FINDSTR(res, mt, s);
      if (LJ_LIKELY(res == NILV)) res = MKV(mt, LJ_TTAB);
    }
    FFRETV(res);
  }

  FF(setmetatable)
  {
    CHECKNARGS(2);
    uint64_t v = base[0].u64;
    GETTAB(t, v, FALLBACK);
    /* Fast path: no mt for table yet and not clearing the mt. */
    if (LJ_UNLIKELY(gcref(t->metatable) != NULL)) FALLBACK;
    GETTAB(mt, base[1].u64, FALLBACK);
    setgcref(t->metatable, obj2gco(mt));
    if (LJ_UNLIKELY(isblack(obj2gco(t)))) lj_gc_barrierback(DISP2G(), t);
    FFRETV(v);
  }

  FF(rawget)
  {
    CHECKNARGS(2);
    GETTAB(t, base[0].u64, FALLBACK);
    CALLSAVE();
    uint64_t v = lj_tab_get(L, t, base+1)->u64;
    CALLLOAD();
    FFRETV(v);
  }

  /* -- Base library: conversions ----------------------------------------- */

  FF(tonumber)
  {
    /* Only handles the number case inline (without a base argument). */
    if (LJ_UNLIKELY(rd != 2)) FALLBACK;
    CHECKNUM(base[0]);
    FFRETV(base[0].u64);
  }

  FF(tostring)
  {
    /* Only handles the string or number case inline. */
    CHECKNARGS(1);
    uint64_t v = base[0].u64;
    /* A __tostring method in the string base metatable is ignored. */
    if (LJ_LIKELY(TAGOF(v) == LJ_TSTR)) FFRETV(v);
    /* Handle numbers inline, unless a number base metatable is present. */
    if (!ISNUMV(base[0].u64) || gcref(DISP2G()->gcroot[GCROOT_BASEMT_NUM]) != NULL)
      FALLBACK;
    FFGCCHECK();
    pc = FRAMEPC(base);
    L->base = base;
    L->top = base + rd - 1;
    vm_savepc(L, pc);
    CALLSAVE(); CALLSAVEPC();
    GCstr *s = lj_strfmt_num(L, base);
    CALLLOAD(); CALLLOADPC();
    base = L->base;
    FFRETV(MKV(s, LJ_TSTR));
  }

  /* -- Base library: catch errors ---------------------------------------- */

#define DOFFCALL(nb) \
  do { \
    if (LJ_UNLIKELY(TAGOF((nb)[-2].u64) != LJ_TFUNC)) { \
      L->top = (nb); \
      SLOW(ffcall); \
    } \
    base = (nb); \
    base[-1].u64 = (uint64_t)(uintptr_t)pc; \
    pc = FUNCPC(CURFUNC()); \
    ENTERAGAIN; \
  } while (0)

  FF(pcall)
  {
    CHECKNARGS(1);
    if (LJ_UNLIKELY(base + rd > tvref(L->maxstack))) FALLBACK;
    TValue *nb = base + 2;
    /* Remember active hook before pcall. */
    uint64_t link = 2*8 + FRAME_PCALL +
      ((DISP2G()->hookmask >> HOOK_ACTIVE_SHIFT) & 1);
    rd--;
    for (ra = rd; ra > 1; ra--) nb[(ptrdiff_t)ra-2] = nb[(ptrdiff_t)ra-3];
    pc = (const BCIns *)(uintptr_t)link;
    DOFFCALL(nb);
  }

  FF(xpcall)
  {
    CHECKNARGS(2);
    if (LJ_UNLIKELY(base + rd > tvref(L->maxstack))) FALLBACK;
    if (LJ_UNLIKELY(TAGOF(base[1].u64) != LJ_TFUNC)) FALLBACK;
    TValue *nb = base + 3, fn = base[0];
    uint64_t link = 3*8 + FRAME_PCALL +
      ((DISP2G()->hookmask >> HOOK_ACTIVE_SHIFT) & 1);
    base[0] = base[1];  /* Swap function and traceback. */
    base[1] = fn;
    rd -= 2;
    for (ra = rd; ra > 1; ra--) nb[(ptrdiff_t)ra-2] = nb[(ptrdiff_t)ra-3];
    pc = (const BCIns *)(uintptr_t)link;
    DOFFCALL(nb);
  }

  /* -- Coroutine library ------------------------------------------------- */

  FF(coroutine_yield)
  {
    if (LJ_UNLIKELY(!cframe_canyield(L->cframe))) FALLBACK;
    L->base = base;
    L->top = base + rd - 1;
    L->cframe = NULL;
    L->status = LUA_YIELD;
    setvmstate(DISP2G(), C);
    LEAVE(LUA_YIELD);
  }

  FF(coroutine_resume)
  {
    CHECKNARGS(1);
    GETOBJ(lua_State, co, base[0].u64, LJ_TTHREAD, FALLBACK);
    pc = FRAMEPC(base);
    CALLSAVE(); CALLSAVEPC();
    VMOpnd n = vm_coresume(L, co, base, rd, 0);
    CALLLOAD(); CALLLOADPC();
    if (LJ_UNLIKELY(n == 0)) FALLBACK;
    base = L->base;
    ra = (VMOpnd)-1;
    rd = n;
    MODECHECK(VMRUN_RET);
    if (LJ_LIKELY(((uintptr_t)pc & FRAME_TYPE) == FRAME_LUA)) {
      TValue *o = base-1;
      RETURNLUA(pc, o);
    }
    JUMPOP(RETURN);
  }

  FF(coroutine_wrap_aux)
  {
    lua_State *co = threadV(&CURFUNC()->c.upvalue[0]);
    pc = FRAMEPC(base);
    CALLSAVE(); CALLSAVEPC();
    VMOpnd n = vm_coresume(L, co, base, rd, 1);
    CALLLOAD(); CALLLOADPC();
    if (LJ_UNLIKELY(n == 0)) FALLBACK;
    base = L->base;
    ra = 0;
    rd = n;
    MODECHECK(VMRUN_RET);
    if (LJ_LIKELY(((uintptr_t)pc & FRAME_TYPE) == FRAME_LUA)) {
      TValue *o = base;
      RETURNLUA(pc, o);
    }
    JUMPOP(RETURN);
  }

  /* -- Math library ------------------------------------------------------ */

  FF(math_abs)
  {
    CHECKNARGS(1);
    CHECKNUM(base[0]);
    FFRETV(base[0].u64 & U64x(7fffffff,ffffffff));
  }

#define FFMATH1(name, expr) \
  FF(math_##name) \
  { \
    CHECKNARGS(1); \
    CHECKNUM(base[0]); \
    double x = base[0].n; \
    CALLSAVE(); \
    x = (expr); \
    CALLLOAD(); \
    FFRETN(x); \
  }

#define FFMATH2(name, expr) \
  FF(math_##name) \
  { \
    CHECKNARGS(2); \
    CHECKNUM2(base[0], base[1]); \
    double x = base[0].n, y = base[1].n; \
    CALLSAVE(); \
    x = (expr); \
    CALLLOAD(); \
    FFRETN(x); \
  }

  FFMATH1(floor, lj_vm_floor(x))
  FFMATH1(ceil, lj_vm_ceil(x))
  FFMATH1(sqrt, lj_vm_sqrt(x))
  FFMATH1(log10, log10(x))
  FFMATH1(exp, exp(x))
  FFMATH1(sin, sin(x))
  FFMATH1(cos, cos(x))
  FFMATH1(tan, tan(x))
  FFMATH1(asin, asin(x))
  FFMATH1(acos, acos(x))
  FFMATH1(atan, atan(x))
  FFMATH1(sinh, sinh(x))
  FFMATH1(cosh, cosh(x))
  FFMATH1(tanh, tanh(x))
  FFMATH2(atan2, atan2(x, y))
  FFMATH2(pow, pow(x, y))
  FFMATH2(fmod, fmod(x, y))
  FFMATH2(ldexp, vm_ldexp(x, y))

  FF(math_log)
  {
    if (LJ_UNLIKELY(rd != 2)) FALLBACK;  /* Exactly one argument. */
    CHECKNUM(base[0]);
    CALLSAVE();
    double x = log(base[0].n);
    CALLLOAD();
    FFRETN(x);
  }

  FF(math_frexp)
  {
    CHECKNARGS(1);
    CHECKNUM(base[0]);
    int *ep = (int *)&DISP2G()->tmptv;
    *ep = 0;  /* Not every C library stores an exponent for NaN and Inf. */
    CALLSAVE();
    double m = frexp(base[0].n, ep);
    CALLLOAD();
    FFRET(2, (base[-2].n = m, base[-1].n = (double)*ep));
  }

  FF(math_modf)
  {
    CHECKNARGS(1);
    CHECKNUM(base[0]);
    CALLSAVE();
    double fr = modf(base[0].n, &base[-2].n);
    CALLLOAD();
    FFRET(2, base[-1].n = fr);
  }

#define FFMINMAX(name, cmpop) \
  FF(math_##name) \
  { \
    CHECKNARGS(1); \
    CHECKNUM(base[0]); \
    double x = base[0].n, y; \
    for (ra = 1; ra + 1 < rd; ra++) { \
      CHECKNUM(base[ra]); \
      y = base[ra].n; \
      x = x cmpop y ? x : y;  /* Same as minsd/maxsd. */ \
    } \
    FFRETN(x); \
  }

  FFMINMAX(min, <)
  FFMINMAX(max, >)

  /* -- Bit library ------------------------------------------------------- */

#define FFBIT1(name, expr) \
  FF(bit_##name) \
  { \
    CHECKNARGS(1); \
    CHECKNUM(base[0]); \
    uint32_t a = vm_num2bit(base[0].n); \
    FFRETBIT(expr); \
  }

#define FFBITSH(name, expr) \
  FF(bit_##name) \
  { \
    CHECKNARGS(2); \
    CHECKNUM2(base[0], base[1]); \
    uint32_t a = vm_num2bit(base[0].n), b = vm_num2bit(base[1].n) & 31; \
    FFRETBIT(expr); \
  }

#define FFBITN(name, bitop) \
  FF(bit_##name) \
  { \
    CHECKNARGS(1); \
    CHECKNUM(base[0]); \
    uint32_t a = vm_num2bit(base[0].n); \
    for (ra = rd - 2; ra; ra--) { \
      CHECKNUM(base[ra]); \
      a bitop vm_num2bit(base[ra].n); \
    } \
    FFRETBIT(a); \
  }

  FFBIT1(tobit, a)
  FFBIT1(bnot, ~a)
  FFBIT1(bswap, lj_bswap(a))
  FFBITSH(lshift, a << b)
  FFBITSH(rshift, a >> b)
  FFBITSH(arshift, (int32_t)a >> b)
  FFBITSH(rol, lj_rol(a, b))
  FFBITSH(ror, lj_ror(a, b))
  FFBITN(band, &=)
  FFBITN(bor, |=)
  FFBITN(bxor, ^=)

  /* -- String library ---------------------------------------------------- */

  /* The functions which create strings save the PC of the fast function, like
  ** LuaJIT. So the line hook is called again for the line after the call.
  */

  FF(string_byte)  /* Only handle a single character here. */
  {
    if (LJ_UNLIKELY(rd != 2)) JUMPOP(FFBYTEAT);
    GETSTRG(s, base[0].u64, FALLBACK);
    if (LJ_UNLIKELY(s->len == 0)) FFRET(0, (void)0);
    FFRETN((double)(int32_t)*(const uint8_t *)strdata(s));
  }

  OPX(FFBYTEAT)
  {
    if (LJ_UNLIKELY(rd != 3)) FALLBACK;
    GETSTRG(s, base[0].u64, FALLBACK);
    CHECKNUM(base[1]);
    int32_t n = vm_num2int(base[1].n);
    if (LJ_UNLIKELY((double)n != base[1].n)) FALLBACK;
    MSize i = (MSize)(n < 0 ? n + (int32_t)s->len : n - 1);
    if (LJ_UNLIKELY(n == 0 || i >= s->len)) FALLBACK;
    FFRETN((double)(int32_t)((const uint8_t *)strdata(s))[i]);
  }

  FF(string_char)  /* Only handle the 1-arg case here. */
  {
    FFGCCHECK();
    if (LJ_UNLIKELY(rd != 2)) FALLBACK;
    CHECKNUM(base[0]);
    uint32_t c = (uint32_t)vm_num2int(base[0].n);
    if (LJ_UNLIKELY(c > 255)) FALLBACK;
    L->base = base;
    L->top = base + rd - 1;
    vm_savepc(L, pc);
    DISP2G()->tmptv.u32.lo = c;
    CALLSAVE();
    GCstr *s = lj_str_new(L, (const char *)&DISP2G()->tmptv, 1);
    CALLLOAD();
    base = L->base;
    FFRETV(MKV(s, LJ_TSTR));
  }

  FF(string_sub)
  {
    FFGCCHECK();
    CHECKNARGS(2);
    int32_t start, end = -1, len;
    if (rd > 3) { CHECKNUM(base[2]); end = vm_num2int(base[2].n); }
    GETSTRG(s, base[0].u64, FALLBACK);
    CHECKNUM(base[1]);
    start = vm_num2int(base[1].n);
    len = (int32_t)s->len;
    if ((uint32_t)len < (uint32_t)end) end = end < 0 ? end + len + 1 : len;
    if (start <= 0) {
      if (start) start += len + 1;
      if (start <= 0) start = 1;
    }
    L->base = base;
    L->top = base + rd - 1;
    vm_savepc(L, pc);
    CALLSAVE();
    s = lj_str_new(L, strdata(s) + start - 1,
		   end < start ? 0 : (size_t)(end - start + 1));
    CALLLOAD();
    base = L->base;
    FFRETV(MKV(s, LJ_TSTR));
  }

#define FFSTRBUF(name) \
  FF(string_##name) \
  { \
    FFGCCHECK(); \
    CHECKNARGS(1); \
    GETSTRG(s, base[0].u64, FALLBACK); \
    SBuf *sb = &DISP2G()->tmpbuf; \
    L->base = base; \
    L->top = base + rd - 1; \
    vm_savepc(L, pc); \
    setsbufL(sb, L); \
    lj_buf_reset(sb); \
    CALLSAVE(); \
    s = lj_buf_tostr(lj_buf_putstr_##name(sb, s)); \
    CALLLOAD(); \
    base = L->base; \
    FFRETV(MKV(s, LJ_TSTR)); \
  }

  FFSTRBUF(reverse)
  FFSTRBUF(lower)
  FFSTRBUF(upper)

#if LJ_VM_TAIL

/* -- Hooks --------------------------------------------------------------- */

/* Dispatch target for instruction and line hooks. */
OPC(INSHOOK)
{
  UNUSED(ra); UNUSED(rd);
  base = vm_inshook(L, base, pc);
  REDISPATCH;
}

/* Dispatch target for return hooks. */
OPC(RETHOOK)
{
  UNUSED(ra); UNUSED(rd);
  base = vm_rethook(L, base, pc);
  REDISPATCH;
}

/* Dispatch target for call hooks. */
OPC(CALLHOOK)
{
  base = vm_callhook(L, base, pc, rd);
  ra = PC_RA(pc);
  rd = (VMOpnd)(L->top - base) + 1;
  DISPATCHTO(lj_vm_ops[bc_op(pc[-1])], ra, rd);
}

/* Dispatch target for profiler hook. */
OPC(PROFHOOK)
{
  UNUSED(ra); UNUSED(rd);
  base = vm_profhook(L, base, pc);
  pc--;  /* Re-dispatch to dynamic instruction. */
  NEXT;
}

/* Bytecode instructions which are only used by the JIT compiler. */
OPC(TRAP)
{
  UNUSED(base); UNUSED(pc); UNUSED(kbase); UNUSED(disp); UNUSED(L);
  UNUSED(ra); UNUSED(rd);
  lj_assertL(0, "bad bytecode instruction");
  __builtin_trap();
}

/* -- Dispatch targets ---------------------------------------------------- */

#define op_IFORL	op_FORL
#define op_IITERL	op_ITERL
#define op_ILOOP	op_LOOP
#define op_IFUNCF	op_FUNCF
#define op_IFUNCV	op_FUNCV
#define op_JFORI	op_TRAP
#define op_JFORL	op_TRAP
#define op_JITERL	op_TRAP
#define op_JLOOP	op_TRAP
#define op_JFUNCF	op_TRAP
#define op_JFUNCV	op_TRAP

/* Static dispatch targets, in the same order as the dispatch table. */
LJ_DATADEF const ASMFunction lj_vm_ops[LJ_VMOP__MAX] = {
#define BCOPDEF(name, ma, mb, mc, mt)	(ASMFunction)op_##name,
BCDEF(BCOPDEF)
#undef BCOPDEF
#define FFOPDEF(name)			(ASMFunction)op_ff_##name,
FFASMDEF(FFOPDEF)
#undef FFOPDEF
  (ASMFunction)op_INSHOOK,
  (ASMFunction)op_RETHOOK,
  (ASMFunction)op_CALLHOOK,
  (ASMFunction)op_PROFHOOK
};

/* -- Entry point --------------------------------------------------------- */

VMCONV int lj_vm_run_call(lua_State *L)
{
  const ASMFunction *disp = L2GG(L)->dispatch;
  TValue *base = L->base;
  const TValue *kbase = NULL;
  const BCIns *pc = FUNCPC(CURFUNC());
  BCIns ins = *pc++;
  /* Dispatch the function header. */
  return ((VMHandler *)disp[bc_op(ins)])
	 VMPASS((VMOpnd)bc_a(ins), (VMOpnd)(L->top - base) + 1);
}

VMCONV int lj_vm_run_ret(lua_State *L, TValue *o)
{
  const ASMFunction *disp = L2GG(L)->dispatch;
  TValue *base = L->base;
  const TValue *kbase = NULL;
  const BCIns *pc = FRAMEPC(base);
  return op_RETURN VMPASS((VMOpnd)(o - base), (VMOpnd)(L->top - o) + 1);
}

VMCONV int lj_vm_run_err(lua_State *L)
{
  const ASMFunction *disp = L2GG(L)->dispatch;
  TValue *base = L->base;
  const TValue *kbase = NULL;
  const BCIns *pc = FRAMEPC(base);
  setboolV(base-1, 0);
  return op_RETURN VMPASS((VMOpnd)-1, 3);
}

#else

  /* Pseudo-instructions, see above. */
  case VMOP_RETURN: pc = r->pc; ra = r->ra; rd = r->rd; goto op_RETURN;
  case VMOP_FFRES: pc = r->pc; rd = r->rd; goto op_FFRES;
  case VMOP_ENTER:
    pc = r->pc;
    if (r->how == VMRUN_REDO) pc--;
    rd = r->rd;
    ENTER;

  default:
    lj_assertL(0, "bad bytecode instruction");
    __builtin_trap();
  }

#if LJ_TARGET_WASM
tgetstr_next:
  while ((hn = nextnode(hn))) {
    if (LJ_LIKELY(ISKEY(hn, k, hs))) {
      uint64_t v = hn->val.u64;
      if (LJ_UNLIKELY(v == NILV)) break;
      base[ra].u64 = v;
      NEXT;
    }
  }
tgetstr_nil:
  if (LJ_LIKELY(NOMM(tabref(ht->metatable), MM_index))) {
    base[ra].u64 = NILV;
    NEXT;
  }
  if (PC_OP(pc) == BC_TGETS) JUMPOP(TGETINDEX);
  SLOW(tget);

tsetstr_next:
  do {
    if (!(hn = nextnode(hn))) SLOW(tset);
  } while (LJ_UNLIKELY(!ISKEY(hn, k, hs)));
tsetstr_nil:
  if (LJ_UNLIKELY(hn->val.u64 == NILV) &&
      !NOMM(tabref(ht->metatable), MM_newindex)) SLOW(tset);
  if (LJ_UNLIKELY(isblack(obj2gco(ht))))
    lj_gc_barrierback(gl, ht);
  ((Node *)hn)->val = base[ra];
  NEXT;
#endif

#define VMSLOW(name, decode, cont) \
slow_##name: __attribute__((unused)); \
  decode; \
  CALLSAVE(); \
  pc = vm_##name(L, base, CALLPC(), kbase, rd); \
  goto cont;
#define VMSLOWINS(name)		VMSLOW(name, DECODE(), slowret)
#define VMSLOWCALL(name)	VMSLOW(name, (void)0, slowret)
#define VMSLOWFUNC(name)	VMSLOW(name, (void)0, slowfuncret)
VMSLOWINSDEF(VMSLOWINS)
VMSLOWCALLDEF(VMSLOWCALL)
VMSLOWFUNCDEF(VMSLOWFUNC)
#undef VMSLOW
#undef VMSLOWINS
#undef VMSLOWCALL
#undef VMSLOWFUNC

#if LJ_TARGET_WASM || defined(VM_HOOKCOPY)
enter:  /* Dispatch a function header. Keeps RD = nargs+1. */
  op = *(const uint8_t *)pc++;
#ifdef VM_HOOKCOPY
  if (skiphook) {
    skiphook = 0;
  } else {
    uint32_t mode = *(volatile uint8_t *)&gl->dispatchmode;
    if (mode == 0) SWITCHCOPY(VMRUN_REDO);
    if ((mode & DISPMODE_CALL)) {
      base = vm_callhook(L, base, pc, rd);
      rd = (VMOpnd)(L->top - base) + 1;
    }
  }
#endif
  ra = PC_RA(pc);
  if (LJ_LIKELY(op == BC_FUNCF)) goto op_FUNCF;
  switch (op) {
  case BC_FUNCV: goto op_FUNCV;
  case BC_FUNCC: goto op_FUNCC;
  case BC_FUNCCW: goto op_FUNCCW;
#define FFENTER(name)	case BC__MAX+ASMFF_##name: goto op_ff_##name;
FFASMDEF(FFENTER)
#undef FFENTER
  default:
    lj_assertL(0, "bad function header");
    __builtin_trap();
  }
#else
enter: __attribute__((unused));
  __builtin_unreachable();
#endif
}

#ifndef VM_HOOKCOPY

#if LJ_HASHOOK
/* Compile the handlers again for the copy with hooks. */
#define VM_HOOKCOPY	1
#include "lj_vm.c"
#undef VM_HOOKCOPY
#endif

/* -- Entry point --------------------------------------------------------- */

int lj_vm_run(lua_State *L, int how, TValue *o)
{
  VMRun r;
  TValue *base = L->base;
  global_State *g = G(L);
  int status;
  r.L = L;
  r.kbase = NULL;
  r.ra = 0;
  if (how == LJ_VMRUN_CALL) {
    r.pc = FUNCPC(CURFUNC());
    r.rd = (VMOpnd)(L->top - base) + 1;
    r.how = VMRUN_ENTER;
  } else {
    r.pc = FRAMEPC(base);
    r.how = VMRUN_RET;
    if (how == LJ_VMRUN_RET) {
      r.ra = (VMOpnd)(o - base);
      r.rd = (VMOpnd)(L->top - o) + 1;
    } else {
      setboolV(base-1, 0);
      r.ra = (VMOpnd)-1;
      r.rd = 3;
    }
  }
#if LJ_HASHOOK
#define VMRUN(r) \
  (LJ_UNLIKELY(g->dispatchmode) ? vm_run_hook((r)) : vm_run_fast((r)))
#else
#define VMRUN(r)	(UNUSED(g), vm_run_fast((r)))
#endif
  /* Two calls, since wasm-opt inlines functions with a single caller. */
  status = VMRUN(&r);
  while (LJ_UNLIKELY(status == VMRUN_AGAIN))
    status = VMRUN(&r);
#undef VMRUN
  return status;
}

#endif

#endif

