/*
** FFI C call handling.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
*/

#ifndef _LJ_CCALL_H
#define _LJ_CCALL_H

#include "lj_obj.h"
#include "lj_ctype.h"

#if LJ_HASFFI

/* -- C calling conventions ----------------------------------------------- */

#if LJ_TARGET_X64

#if LJ_ABI_WIN
#define CCALL_NARG_GPR		4
#define CCALL_NARG_FPR		4
#define CCALL_NRET_GPR		1
#define CCALL_NRET_FPR		1
#else
#define CCALL_NARG_GPR		6
#define CCALL_NARG_FPR		8
#define CCALL_NRET_GPR		2
#define CCALL_NRET_FPR		2
#define CCALL_VECTOR_REG	1	/* Pass vectors in registers. */
#endif

#define CCALL_ALIGN_CALLSTATE	16

typedef LJ_ALIGN(16) union FPRArg {
  double d[2];
  float f[4];
  uint8_t b[16];
  uint16_t s[8];
  int i[4];
  int64_t l[2];
} FPRArg;

typedef intptr_t GPRArg;

#elif LJ_TARGET_ARM64

#define CCALL_NARG_GPR		8
#define CCALL_NRET_GPR		2
#define CCALL_NARG_FPR		8
#define CCALL_NRET_FPR		4
#if LJ_TARGET_OSX
#define CCALL_PACK_STACKARG	1
#endif

/* Clang can pass a pointer in x8. Otherwise a buffer of a fixed size is needed
** for structs which are returned in memory.
*/
#if defined(__clang__)
#define CCALL_HAS_RETP		1
#else
#define CCALL_HAS_RETP		0
#endif
#define CCALL_SIZE_RETMEM	4096

typedef intptr_t GPRArg;
typedef union FPRArg {
  double d;
  struct { LJ_ENDIAN_LOHI(float f; , float g;) };
  struct { LJ_ENDIAN_LOHI(uint32_t lo; , uint32_t hi;) };
} FPRArg;

#elif LJ_TARGET_WASM

/* Every argument has its own slot. The stack holds varargs and structs. */
#define CCALL_NARG_GPR		WASM_MAXARG
#define CCALL_NRET_GPR		1
#define CCALL_NARG_FPR		0
#define CCALL_NRET_FPR		0
#define CCALL_NUM_STACK		63
#define CCALL_SIZE_STACK	((CCALL_NUM_STACK+1) * 8)

typedef WasmArg GPRArg;

#else
#error "Missing calling convention definitions for this architecture"
#endif

#ifndef CCALL_VECTOR_REG
#define CCALL_VECTOR_REG	0
#endif
#ifndef CCALL_ALIGN_STACKARG
#define CCALL_ALIGN_STACKARG	1
#endif
#ifndef CCALL_PACK_STACKARG
#define CCALL_PACK_STACKARG	0
#endif
#ifndef CCALL_ALIGN_CALLSTATE
#define CCALL_ALIGN_CALLSTATE	8
#endif

#define CCALL_NUM_GPR \
  (CCALL_NARG_GPR > CCALL_NRET_GPR ? CCALL_NARG_GPR : CCALL_NRET_GPR)
#define CCALL_NUM_FPR \
  (CCALL_NARG_FPR > CCALL_NRET_FPR ? CCALL_NARG_FPR : CCALL_NRET_FPR)

/* Check against constants in lj_ctype.h. */
LJ_STATIC_ASSERT(CCALL_NUM_GPR <= CCALL_MAX_GPR);
LJ_STATIC_ASSERT(CCALL_NUM_FPR <= CCALL_MAX_FPR);

#ifndef CCALL_NUM_STACK
#define CCALL_NUM_STACK		31
#define CCALL_SIZE_STACK	(CCALL_NUM_STACK * CTSIZE_PTR)
#endif

/* -- C call state -------------------------------------------------------- */

/* Registers which hold the return value. */
enum {
  CCALL_RET_GPR,	/* Up to two GPRs. */
  CCALL_RET_FPR,	/* Up to two FPRs. Up to four on ARM64. */
  CCALL_RET_MIXED,	/* First GPR and first FPR. Used for all scalars. */
  CCALL_RET_VECTOR,	/* 128 bit vector in first FPR. */
  CCALL_RET_MEM		/* Struct in memory, needs a special register. */
};

typedef LJ_ALIGN(CCALL_ALIGN_CALLSTATE) struct CCallState {
#if LJ_TARGET_WASM
  WasmSig sig;			/* Signature of the called function. */
#endif
  void (*func)(void);		/* Pointer to called function. */
  uint8_t ret;			/* Registers for return value: CCALL_RET_* */
#if LJ_TARGET_WASM
  uint16_t nsp;
#else
  uint8_t nsp;			/* Number of bytes on stack. */
#endif
  uint8_t retref;		/* Return value by reference. */
  uint8_t nref;			/* Number of anchored arguments by reference. */
#if LJ_TARGET_X64
  uint8_t ngpr;			/* Number of arguments in GPRs. */
  uint8_t nfpr;			/* Number of arguments in FPRs. */
#elif LJ_TARGET_ARM64
  void *retp;			/* Aggregate return pointer in x8. */
  CTSize retsize;		/* Size of aggregate at retp. */
#endif
#if LJ_32
  int32_t align1;
#endif
#if CCALL_NUM_FPR
  FPRArg fpr[CCALL_NUM_FPR];	/* Arguments/results in FPRs. */
#endif
  GPRArg gpr[CCALL_NUM_GPR];	/* Arguments/results in GPRs. */
  GPRArg stack[CCALL_NUM_STACK+1];	/* Stack slots, rounded up. */
} CCallState;

/* -- C call handling ----------------------------------------------------- */

LJ_FUNC CTypeID lj_ccall_ctid_vararg(CTState *cts, cTValue *o);
LJ_FUNC int lj_ccall_func(lua_State *L, GCcdata *cd);
#if LJ_TARGET_WASM
LJ_FUNC WasmSig lj_ccall_sig(CTState *cts, CType *ct);
LJ_FUNC const char *lj_ccall_sigstr(lua_State *L, WasmSig sig);
#endif

#endif

#endif
