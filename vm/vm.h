/*
 * vm.h — Bytecode VM for lj.
 *
 * Defines the Proto (compiled function), Closure (runtime function with
 * captured upvalues), and the VM execution state.
 */
#ifndef LJ_VM_H
#define LJ_VM_H

#include "value.h"
#include "string.h"
#include "table.h"

#include <stdint.h>
#include <stdbool.h>
#include <setjmp.h>

/* --- Opcodes (must match opcode.lua) --- */
enum LjOp {
    OP_MOVE     = 0,
    OP_LOADK    = 1,
    OP_LOADBOOL = 2,
    OP_LOADNIL  = 3,
    OP_ADD      = 4,
    OP_SUB      = 5,
    OP_MUL      = 6,
    OP_DIV      = 7,
    OP_EQ       = 8,
    OP_LT       = 9,
    OP_NOT      = 10,
    OP_JMP      = 11,
    OP_JF       = 12,
    OP_RETURN   = 13,
    OP_CALL     = 14,
    OP_NEWTABLE = 15,
    OP_SETFIELD = 16,
    OP_GETFIELD = 17,
    OP_SETTABLE = 18,
    OP_GETTABLE = 19,
    OP_CONCAT   = 20,
    OP_UNM      = 21,
    OP_LEN      = 22,
    OP_MOD      = 23,
    OP_POW      = 24,
    OP_BOR      = 25,
    OP_BAND     = 26,
    OP_BXOR     = 27,
    OP_SHL      = 28,
    OP_SHR      = 29,
    OP_VARARG   = 30,
    OP_GETUPVAL = 31,
    OP_SETUPVAL = 32,
    OP_CLOSURE  = 33,
    OP_CLOSE    = 34,
    OP_TFORCALL = 35,
    OP_TFORLOOP = 36,
    OP_IDIV     = 37,
    OP_SAR      = 38,
    OP_BNOT     = 39,
    OP_COUNT    = 40,
};

/* --- Instruction --- */
typedef struct {
    uint8_t op;
    int16_t a;
    int16_t b;
    int16_t c;
} LjInstruction;

/* --- Proto (compiled function) --- */
struct LjProto {
    LjValue      *constants;    /* constant pool */
    uint32_t      num_constants;
    LjInstruction *ops;         /* instruction array */
    uint32_t      op_count;
    uint8_t       num_params;
    bool          has_vararg;
    int16_t      *upvalue_descs; /* upvalue descriptors: positive=outer reg, negative=indirect */
    uint16_t      num_upvalues;
};

/* --- Upvalue (runtime) --- */
typedef struct LjUpvalue {
    bool     open;     /* true if still pointing into a register frame */
    uint16_t reg;      /* register index (if open) */
    LjValue  value;    /* closed-over value (if !open) */
    LjValue *frame;    /* pointer to the register frame (if open) */
    struct LjUpvalue *next; /* linked list for frame's open upvalues */
} LjUpvalue;

/* --- Closure (runtime function with captured upvalues) --- */
struct LjClosure {
    LjProto   *proto;
    LjUpvalue **upvalues;   /* array of pointers to upvalues */
    uint16_t   num_upvalues;
};

/* --- Call frame (for the call stack) --- */
#define MAX_REGISTERS 512
#define MAX_CALL_DEPTH 256

typedef struct {
    LjProto      *proto;
    LjInstruction *ip;       /* saved instruction pointer */
    uint32_t      ip_idx;    /* saved pc index */
    LjValue      *regs;     /* base of register window */
    LjUpvalue    **upvalues; /* closure upvalues for this frame */
    uint16_t      num_upvalues;
    uint32_t      op_count;  /* proto's op count (to know when to stop) */

    /* Vararg info */
    LjValue      *varargs;
    int           vararg_count;

    /* Call result info */
    int           call_result_count;
} LjCallFrame;

/* --- Error handling --- */
typedef struct LjErrorHandler {
    jmp_buf                jmp;
    struct LjErrorHandler *prev;
} LjErrorHandler;

/* --- VM State --- */
typedef struct LjVM {
    LjTable      *globals;       /* global environment */

    /* Call stack */
    LjCallFrame   frames[MAX_CALL_DEPTH];
    int           frame_count;

    /* Open upvalue list per frame (for closing) */
    LjUpvalue    *open_upvalues; /* linked list of all open upvalues in current frame */

    /* Error handling */
    LjErrorHandler *error_handler;
    LjValue         error_value;    /* the error object from last error() */

    /* Require system (set externally) */
    LjValue (*require_fn)(struct LjVM *vm, const char *modname);
} LjVM;

/* --- API --- */

/* Create and initialize a VM. */
LjVM *lj_vm_new(void);

/* Execute a proto (top-level chunk). Returns the result. */
LjValue lj_vm_exec(LjVM *vm, LjProto *proto);

/* Call a closure with arguments. Returns result(s) in out_results.
 * Returns number of results. */
int lj_vm_call(LjVM *vm, LjValue func, int nargs, LjValue *args,
               LjValue *out_results, int max_results);

/* Raise an error (longjmps to nearest pcall handler or aborts). */
void lj_vm_error(LjVM *vm, const char *fmt, ...);
void lj_vm_error_val(LjVM *vm, LjValue err);

/* Multi-return helpers */
#define MULTIRET (-1)

#endif /* LJ_VM_H */
