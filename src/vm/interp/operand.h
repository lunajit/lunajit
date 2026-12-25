// Interpreter: access to operands, tags and frames.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include <math.h>

#include "core/buf.h"
#include "core/func.h"
#include "core/gc.h"
#include "core/obj.h"
#include "core/state.h"
#include "core/str.h"
#include "core/tab.h"
#include "vm/bc.h"
#include "vm/dispatch.h"
#include "vm/err.h"
#include "vm/ff.h"
#include "vm/frame.h"
#include "vm/meta.h"
#if LJ_HASFFI
#include "ffi/ccallback.h"
#include "ffi/cdata.h"
#include "ffi/clib.h"
#include "ffi/ctype.h"
#endif
#include "text/strfmt.h"
#include "vm/vm.h"

// List of fast functions with a handler.
#include "gen/bcdef.h"

#define VM_COLD __attribute__((cold, noinline))

// -- Operand and tag handling -------------------------------------------------

typedef uintptr_t VMOpnd;

#define VMARGS \
	TValue *base, const BCIns *pc, const TValue *kbase, const ASMFunction *disp, lua_State *L, \
		VMOpnd ra, VMOpnd rd

#define VMSLOWARGS lua_State *L, TValue *base, const BCIns *pc, const TValue *kbase, VMOpnd rd

#define TAGV(t) ((uint64_t)(int64_t)(int32_t)(t) << 47)
#define PTRV(v) ((uintptr_t)((v) & LJ_GCVMASK))
#define NILV    ((uint64_t)(int64_t)-1)
#define PRIV(i) (~((uint64_t)(i) << 47))

#define TABV(v)  (&((GCobj *)PTRV(v))->tab)
#define STRV(v)  (&((GCobj *)PTRV(v))->str)
#define FUNCV(v) (&((GCobj *)PTRV(v))->fn)

#if LJ_TARGET_WASM

// Only the upper 32 bits of a value hold the tag, since pointers have 32 bits.
// Constants with 32 bits are part of the machine code. But V8 keeps all other
// constants in registers and loads them again for every instruction. So these
// must be loaded from memory where they are used.
#define TAGHI(t)    ((uint32_t)(t) << 15)
#define VALHI(v)    ((uint32_t)((v) >> 32))
#define TAGOF(v)    ((uint32_t)((int32_t)VALHI(v) >> 15))
#define ISNUMV(v)   (VALHI(v) < TAGHI(LJ_TISNUM))
#define ISTRUTHY(v) (VALHI(v) < TAGHI(LJ_TFALSE))

static const volatile uint64_t vm_tagv[] = {TAGV(~0u), TAGV(~1u), TAGV(~2u), TAGV(~3u), TAGV(~4u),
	TAGV(~5u), TAGV(~6u), TAGV(~7u), TAGV(~8u), TAGV(~9u), TAGV(~10u), TAGV(~11u), TAGV(~12u)};
static const volatile double vm_tobitbias = 6755399441055744.0;
#define TOBITBIAS vm_tobitbias
#define MKV(p, t) ((uint64_t)(uintptr_t)(p) | vm_tagv[~(t)])

// V must be an lvalue.
#define GETOBJ(type, var, v, t, fail) \
	const TValue *var##_ = (const TValue *)&(v); \
	if (LJ_UNLIKELY(var##_->u32.hi != TAGHI(t))) \
		fail; \
	type *var = (type *)(uintptr_t)var##_->u32.lo

// Compare key of node with string. K is unused.
#define ISKEY(node, k, s) (((node)->key.u64 ^ (uint64_t)(uintptr_t)(s)) == TAGV(LJ_TSTR))

#define NOTNUM1(a)    ((a).u32.hi >= TAGHI(LJ_TISNUM))
#define NOTNUM2(a, b) (NOTNUM1(a) || NOTNUM1(b))
#define NOTNUMK(a, k) NOTNUM1(a)
#define NUMNE(a, b)   ((a) != (b))
#define NUMLT(a, b)   ((a) < (b))
#define NUMLE(a, b)   ((a) <= (b))
#define NUMNEG(o)     (-(o).n)

// Check tags in memory first, then load the numbers.
#define LOADNUM2(x, y, xp, yp, fail) \
	const TValue *x##_ = (xp), *y##_ = (yp); \
	double x, y; \
	if (LJ_UNLIKELY(NOTNUM1(*x##_))) \
		fail; \
	if (LJ_UNLIKELY(NOTNUM1(*y##_))) \
		fail; \
	x = x##_->n; \
	y = y##_->n

#else

#define TAGOF(v)    ((uint32_t)((int64_t)(v) >> 47))
#define ISNUMV(v)   (TAGOF(v) < LJ_TISNUM)
#define ISTRUTHY(v) (TAGOF(v) < LJ_TISTRUECOND)
#define TOBITBIAS   6755399441055744.0 // 2^52 + 2^51
#define MKV(p, t)   ((uint64_t)(uintptr_t)(p) | TAGV(t))

// Pointer if the tag matches, otherwise some value with bits above 47 set.
#define GETOBJ(type, var, v, t, fail) \
	uint64_t var##_ = (v) ^ TAGV(t); \
	if (LJ_UNLIKELY((var##_ >> 47) != 0)) \
		fail; \
	type *var = (type *)(uintptr_t)var##_

// Compare key of node with string.
#define KEYDEF(k, s)      uint64_t k = MKV((s), LJ_TSTR)
#define ISKEY(node, k, s) ((node)->key.u64 == (k))

// Every tagged value is a NaN. Slow paths have to look again for real NaNs.
#define NOTNUM1(a)        __builtin_isnan((a).n)
#define NOTNUM2(a, b)     __builtin_isunordered((a).n, (b).n)
#define NOTNUMK(a, k)     __builtin_isunordered((a).n, k)

// The operands are ordered. Phrased to reuse the flags of the check.
#define NUMNE(a, b)       __builtin_islessgreater(a, b)
#define NUMLT(a, b)       (!((a) >= (b)))
#define NUMLE(a, b)       (!((a) > (b)))
#define NUMNEG(o)         (((TValue){.u64 = (o).u64 ^ U64x(80000000, 00000000)}).n)

#define LOADNUM2(x, y, xp, yp, fail) \
	double x = (xp)->n, y = (yp)->n; \
	if (LJ_UNLIKELY(__builtin_isunordered(x, y))) \
	fail

#endif

#define GETTAB(var, v, fail)  GETOBJ(GCtab, var, v, LJ_TTAB, fail)
#define GETSTRG(var, v, fail) GETOBJ(GCstr, var, v, LJ_TSTR, fail)
#define GETFUNC(var, v, fail) GETOBJ(GCfunc, var, v, LJ_TFUNC, fail)

#define CURFUNC()  FUNCV(base[-2].u64)
#define FUNCPC(fn) (mref((fn)->c.pc, const BCIns))
#define FRAMEPC(b) ((const BCIns *)(uintptr_t)(b)[-1].u64)
#define PC_OP(p)   (((const uint8_t *)(p))[-4])
#define PC_RA(p)   (((const uint8_t *)(p))[-3])
#define PC_RB(p)   (((const uint8_t *)(p))[-1])
#define PC_RC(p)   (((const uint8_t *)(p))[-2])
#define PC_RD(p)   (((const uint16_t *)(p))[-1])
#define JMP_RD(p)  (((const uint16_t *)(p))[1])

#define PROTOK(pt)  (mref((pt)->k, const TValue))
#define PCPROTO(pc) ((GCproto *)((char *)(uintptr_t)(pc) - sizeof(GCproto)))
#define FUNCK(fn)   PROTOK(PCPROTO(FUNCPC(fn)))
#define SETKBASE()  (kbase = FUNCK(CURFUNC()))

// GC constants are below KBASE at index ~i. This way of writing it needs
// less code.
static LJ_AINLINE void *vm_kgc(const TValue *kbase, VMOpnd i) {
	return ((void *const *)kbase - 1)[-(intptr_t)i];
}

#define KSTR(i) ((GCstr *)vm_kgc(kbase, (i)))

// Fast functions return without reloading KBASE. It must be set for the Lua
// function below, if the frame of the caller has been replaced or was lost.
static LJ_AINLINE const TValue *vm_kbase_below(TValue *base, const TValue *kbase) {
	const BCIns *link = FRAMEPC(base);
	if (((uintptr_t)link & FRAME_TYPE) == FRAME_LUA)
		kbase = FUNCK(FUNCV(base[-(ptrdiff_t)PC_RA(link) - 4].u64));
	return kbase;
}

static LJ_AINLINE void vm_savepc(lua_State *L, const BCIns *pc) { cframe_raw(L->cframe)->pc = pc; }

static LJ_AINLINE int32_t vm_num2int(double n) { return lj_num2int(n); }

// Convert to integer. Any other result is fine if N is not an integer.
static LJ_AINLINE int32_t vm_num2idx(double n) {
#if LJ_TARGET_WASM
	return __builtin_wasm_trunc_saturate_s_i32_f64(n);
#else
	return lj_num2int(n);
#endif
}

static LJ_AINLINE uint32_t vm_num2bit(double n) {
	TValue tv;
	tv.n = n + TOBITBIAS;
	return tv.u32.lo;
}

#if LJ_TARGET_ARM64
#define vm_ldexp(x, y) ldexp((x), vm_num2int((y)))
#else
// Same as the x87 fscale instruction, which LuaJIT uses on x64.
static LJ_NOINLINE double vm_ldexp(double x, double y) {
	if (LJ_LIKELY(fabs(y) < 65536.0))
		return ldexp(x, (int)y);
	if (y != y)
		return x + y;
	if (isinf(y))
		return y > 0 ? x * y : x * 0.0;
	return ldexp(x, y > 0 ? 65536 : -65536);
}
#endif

static LJ_AINLINE double vm_modfloor(double a, double b) { return a - lj_vm_floor(a / b) * b; }

static LJ_AINLINE cTValue *vm_tab_getint(GCtab *t, int32_t i) {
	return (uint32_t)i < t->asize ? arrayslot(t, i) : t->hmask ? lj_tab_getinth(t, i) : NULL;
}
