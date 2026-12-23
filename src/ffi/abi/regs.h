// Argument registers and stack slots of all supported calling conventions.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.

#pragma once

#include "ffi/ctype.h"

// CCALL_NARG_*  registers for arguments
// CCALL_NRET_*  registers for results
#if LJ_TARGET_X64

#if LJ_ABI_WIN
#define CCALL_NARG_GPR 4
#define CCALL_NARG_FPR 4
#define CCALL_NRET_GPR 1
#define CCALL_NRET_FPR 1
#else
#define CCALL_NARG_GPR   6
#define CCALL_NARG_FPR   8
#define CCALL_NRET_GPR   2
#define CCALL_NRET_FPR   2
#define CCALL_VECTOR_REG 1 // Pass vectors in registers.
#endif

typedef intptr_t GPRArg;
typedef LJ_ALIGN(16) union FPRArg {
	double d[2];
	int64_t l[2];
} FPRArg;

#elif LJ_TARGET_ARM64

#define CCALL_NARG_GPR 8
#define CCALL_NARG_FPR 8
#define CCALL_NRET_GPR 2
#define CCALL_NRET_FPR 4
#if LJ_TARGET_OSX
#define CCALL_PACK_STACKARG 1
#endif

typedef intptr_t GPRArg;
typedef union FPRArg {
	double d;
	float f;
	uint32_t lo;
} FPRArg;

#elif LJ_TARGET_WASM

// Every argument has its own slot. The stack holds varargs and structs.
#define CCALL_NARG_GPR   WASM_MAXARG
#define CCALL_NARG_FPR   0
#define CCALL_NRET_GPR   1
#define CCALL_NRET_FPR   0
#define CCALL_NUM_STACK  63
#define CCALL_SIZE_STACK ((CCALL_NUM_STACK + 1) * 8)

typedef WasmArg GPRArg;

#endif

#ifndef CCALL_VECTOR_REG
#define CCALL_VECTOR_REG 0
#endif

// Arguments on the stack only take as much space as they need.
#ifndef CCALL_PACK_STACKARG
#define CCALL_PACK_STACKARG 0
#endif

#ifndef CCALL_NUM_STACK
#define CCALL_NUM_STACK  31
#define CCALL_SIZE_STACK (CCALL_NUM_STACK * CTSIZE_PTR)
#endif

#define CCALL_NUM_GPR (CCALL_NARG_GPR > CCALL_NRET_GPR ? CCALL_NARG_GPR : CCALL_NRET_GPR)
#define CCALL_NUM_FPR (CCALL_NARG_FPR > CCALL_NRET_FPR ? CCALL_NARG_FPR : CCALL_NRET_FPR)

static_assert(CCALL_NUM_GPR <= CCALL_MAX_GPR, "adjust CCALL_MAX_GPR");
static_assert(CCALL_NUM_FPR <= CCALL_MAX_FPR, "adjust CCALL_MAX_FPR");
