// State of an FFI call while its arguments are converted. Only for ffi/ccall.c.
// Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
//
// The header of every calling convention defines these functions:
//
//   abi_result        choose the registers for the result
//   abi_result_ref    ditto for a struct or complex. DP is the memory for it
//   abi_arg_struct    find out how to pass a struct
//   abi_arg_complex   find out how to pass a complex
//   abi_arg_reg       get registers for an argument, NULL if it goes to the stack
//   abi_arg_align     alignment of an argument on the stack
//   abi_arg_done      called after an argument has been converted to DP
//   abi_args_done     called after the last argument
//   abi_call          call the function and store the registers with the result
//   abi_get_struct    copy a struct from registers to DP
//   abi_get_complex   copy a complex from registers to DP
//
// The bool functions return false for types which are not supported.

#pragma once

#include "core/gc.h"
#include "core/str.h"
#include "ffi/abi/regs.h"
#include "ffi/cconv.h"
#include "ffi/cdata.h"

// Registers which hold the return value. Not used for wasm32.
enum {
	CCALL_RET_GPR,    // Up to two GPRs.
	CCALL_RET_FPR,    // Up to two FPRs. Up to four on ARM64.
	CCALL_RET_MIXED,  // First GPR and first FPR. Used for all scalars.
	CCALL_RET_VECTOR, // 128 bit vector in first FPR.
	CCALL_RET_MEM     // Struct in memory, needs a special register.
};

typedef struct CCallState {
	void (*func)(void); // Called function.
	uint8_t ret;        // Registers for the result: CCALL_RET_*.
	bool retref;        // The callee has stored the result.
	uint8_t nref;       // Number of anchored arguments by reference.
	MSize nsp;          // Number of bytes on the stack.
#if LJ_TARGET_ARM64
	void *retp;     // Memory for CCALL_RET_MEM.
	CTSize retsize; // Size of this memory.
#elif LJ_TARGET_WASM
	WasmSig sig; // Signature of the called function.
#endif
#if CCALL_NUM_FPR
	FPRArg fpr[CCALL_NUM_FPR]; // Arguments/results in FPRs.
#endif
	GPRArg gpr[CCALL_NUM_GPR];                      // Arguments/results in GPRs.
	LJ_ALIGN(16) GPRArg stack[CCALL_NUM_STACK + 1]; // Stack slots, rounded up.
} CCallState;

// What has been used up by the arguments so far.
typedef struct CCallAlloc {
	MSize ngpr, nfpr; // Number of registers.
	MSize nsp;        // Number of bytes on the stack.
	MSize maxsp;      // Limit for nsp. Copies of structs may be above.
} CCallAlloc;

typedef struct CCallArg {
	CType *d;   // Raw type.
	CTypeID id; // Declared type.
	CTSize sz;  // Size of the value or of the reference.
	MSize n;    // Number of GPRs or stack slots.
	uint8_t fp; // Passed in FPRs. 2: needs to be split afterwards.
	bool va;    // Variable argument.
	bool stack; // Must be on the stack.
	void *ref;  // Pass a reference to this copy.
} CCallArg;

typedef enum {
	ABI_ARG_OK,   // Go on with registers or the stack.
	ABI_ARG_DONE, // The argument has been passed.
	ABI_ARG_NYI   // Not supported.
} ABIArgStatus;

// Pass a copy by reference.
static LJ_AINLINE void ccall_arg_ref(CTState *cts, CCallArg *a) {
	a->ref = cdataptr(lj_cdata_new(cts, a->id, a->sz));
	a->sz = CTSIZE_PTR;
}

#if defined(__clang__)
#define CCALL_NOSANITIZE __attribute__((no_sanitize("function")))
#else
#define CCALL_NOSANITIZE
#endif

// Define a function which selects a call with enough stack slots. The types and
// values of the slots are appended to a list of arguments.
#define CCALL_STACK0(s)
#define CCALL_STACK2(s)  , (s)[0], (s)[1]
#define CCALL_STACK4(s)  CCALL_STACK2(s) CCALL_STACK2((s) + 2)
#define CCALL_STACK8(s)  CCALL_STACK4(s) CCALL_STACK4((s) + 4)
#define CCALL_STACK16(s) CCALL_STACK8(s) CCALL_STACK8((s) + 8)
#define CCALL_STACK32(s) CCALL_STACK16(s) CCALL_STACK16((s) + 16)

#define CCALL_CALLER(name, rtype) \
	CCALL_NOSANITIZE static rtype abi_call_##name(CCallState *cc) { \
		MSize n = cc->nsp / CTSIZE_PTR; \
		if (n == 0) \
			return CCALL_CALL(rtype, 0); \
		if (n <= 2) \
			return CCALL_CALL(rtype, 2); \
		if (n <= 4) \
			return CCALL_CALL(rtype, 4); \
		if (n <= 8) \
			return CCALL_CALL(rtype, 8); \
		if (n <= 16) \
			return CCALL_CALL(rtype, 16); \
		return CCALL_CALL(rtype, 32); \
	}
