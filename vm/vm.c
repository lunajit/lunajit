/*
 * vm.c — Bytecode interpreter for lj.
 *
 * Direct port of src/interpreter/vm.lua to C.
 * Executes the same 39 opcodes with the same semantics.
 */
#include "vm.h"
#include "alloc.h"
#include "string.h"
#include "table.h"

#include <stdio.h>
#include <stdlib.h>
#include <stdarg.h>
#include <string.h>
#include <math.h>

/* --- VM creation --- */

LjVM *lj_vm_new(void) {
    LjVM *vm = (LjVM *)lj_alloc(sizeof(LjVM));
    memset(vm, 0, sizeof(LjVM));
    vm->globals = lj_tab_new();
    vm->frame_count = 0;
    vm->open_upvalues = NULL;
    vm->error_handler = NULL;
    vm->require_fn = NULL;
    return vm;
}

/* --- Error handling --- */

void lj_vm_error(LjVM *vm, const char *fmt, ...) {
    char buf[512];
    va_list ap;
    va_start(ap, fmt);
    vsnprintf(buf, sizeof(buf), fmt, ap);
    va_end(ap);

    LjString *s = lj_str_intern(buf, strlen(buf));
    vm->error_value = lj_string(s);

    if (vm->error_handler) {
        longjmp(vm->error_handler->jmp, 1);
    }
    fprintf(stderr, "lj: %s\n", buf);
    exit(1);
}

void lj_vm_error_val(LjVM *vm, LjValue err) {
    vm->error_value = err;
    if (vm->error_handler) {
        longjmp(vm->error_handler->jmp, 1);
    }
    if (lj_is_string(err)) {
        fprintf(stderr, "lj: %s\n", lj_str_data(lj_as_string(err)));
    } else {
        fprintf(stderr, "lj: (error object)\n");
    }
    exit(1);
}

/* --- Upvalue management --- */

static LjUpvalue *capture_upvalue(LjVM *vm, LjValue *frame, uint16_t reg) {
    /* Check if we already have an open upvalue for this frame+reg */
    LjUpvalue *uv = vm->open_upvalues;
    while (uv) {
        if (uv->frame == frame && uv->reg == reg && uv->open) {
            return uv;
        }
        uv = uv->next;
    }

    /* Create new upvalue */
    LjUpvalue *new_uv = (LjUpvalue *)lj_alloc(sizeof(LjUpvalue));
    new_uv->open = true;
    new_uv->reg = reg;
    new_uv->value = lj_nil();
    new_uv->frame = frame;
    new_uv->next = vm->open_upvalues;
    vm->open_upvalues = new_uv;
    return new_uv;
}

static void close_upvalues(LjVM *vm, LjValue *frame, int from_reg) {
    LjUpvalue **pp = &vm->open_upvalues;
    while (*pp) {
        LjUpvalue *uv = *pp;
        if (uv->frame == frame && uv->reg >= (uint16_t)from_reg && uv->open) {
            uv->value = frame[uv->reg];
            uv->open = false;
            uv->frame = NULL;
            /* Remove from linked list */
            *pp = uv->next;
        } else {
            pp = &uv->next;
        }
    }
}

/* --- Value to string conversion (for concat) --- */

static LjString *value_tostring(LjVM *vm __attribute__((unused)), LjValue v) {
    if (lj_is_string(v)) return lj_as_string(v);
    if (lj_is_number(v)) {
        char buf[64];
        double n = lj_as_number(v);
        if (n == (double)(int64_t)n && n >= -1e15 && n <= 1e15) {
            snprintf(buf, sizeof(buf), "%lld", (long long)(int64_t)n);
        } else {
            snprintf(buf, sizeof(buf), "%.14g", n);
        }
        return lj_str_intern(buf, strlen(buf));
    }
    if (lj_is_nil(v)) return lj_str_intern_cstr("nil");
    if (lj_is_bool(v)) return lj_str_intern_cstr(lj_as_bool(v) ? "true" : "false");
    if (lj_is_table(v)) {
        char buf[64];
        snprintf(buf, sizeof(buf), "table: 0x%llx", (unsigned long long)(uintptr_t)lj_as_table(v));
        return lj_str_intern(buf, strlen(buf));
    }
    if (lj_is_closure(v) || lj_is_cfunc(v)) {
        char buf[64];
        snprintf(buf, sizeof(buf), "function: 0x%llx", (unsigned long long)(v & PTR_MASK));
        return lj_str_intern(buf, strlen(buf));
    }
    return lj_str_intern_cstr("?");
}

/* --- Concat helper --- */

static LjValue concat_range(LjVM *vm, LjValue *regs, int from, int to) {
    /* Calculate total length */
    size_t total_len = 0;
    for (int i = from; i <= to; i++) {
        LjString *s = value_tostring(vm, regs[i]);
        total_len += lj_str_len(s);
    }

    /* Build concatenated string */
    char *buf = (char *)lj_alloc(total_len + 1);
    size_t pos = 0;
    for (int i = from; i <= to; i++) {
        LjString *s = value_tostring(vm, regs[i]);
        memcpy(buf + pos, lj_str_data(s), lj_str_len(s));
        pos += lj_str_len(s);
    }
    buf[total_len] = '\0';

    LjString *result = lj_str_intern(buf, total_len);
    return lj_string(result);
}

/* --- Internal call (call a Lua closure or C function) --- */

static void vm_execute(LjVM *vm, LjCallFrame *cf);

/*
 * Call a function value. Results are placed starting at regs[dst].
 * Returns the number of results produced.
 */
static int vm_do_call(LjVM *vm, LjValue func, int nargs, LjValue *args,
                      LjValue *dst_regs, int nresults) {
    if (lj_is_cfunc(func)) {
        /* C function call */
        LjCFunc cfn = lj_as_cfunc(func);

        /* Reset multi-return state */
        extern LjValue lj_cresults[];
        extern int lj_cresult_count;
        lj_cresult_count = 0;

        LjValue result = cfn(nargs, args);

        if (lj_cresult_count > 1) {
            /* Multi-return from C function */
            int count = lj_cresult_count;
            int copy = (nresults == MULTIRET) ? count :
                       (count < nresults ? count : nresults);
            for (int i = 0; i < copy; i++) {
                dst_regs[i] = lj_cresults[i];
            }
            return count;
        }

        if (nresults != 0) {
            dst_regs[0] = result;
        }
        return 1;
    }

    if (lj_is_closure(func)) {
        LjClosure *cls = lj_as_closure(func);
        LjProto *proto = cls->proto;

        if (vm->frame_count >= MAX_CALL_DEPTH) {
            lj_vm_error(vm, "stack overflow");
        }

        /* Set up new call frame */
        LjCallFrame *cf = &vm->frames[vm->frame_count++];
        cf->proto = proto;
        cf->ip = proto->ops;
        cf->ip_idx = 0;
        cf->op_count = proto->op_count;
        cf->upvalues = cls->upvalues;
        cf->num_upvalues = cls->num_upvalues;
        cf->call_result_count = 0;

        /* Allocate registers */
        cf->regs = (LjValue *)lj_alloc(MAX_REGISTERS * sizeof(LjValue));
        for (int i = 0; i < MAX_REGISTERS; i++) cf->regs[i] = lj_nil();

        /* R[0] = global env */
        cf->regs[0] = lj_table(vm->globals);

        /* Copy arguments to registers 1..numParams */
        int num_params = proto->num_params;
        for (int i = 0; i < nargs && i < num_params; i++) {
            cf->regs[i + 1] = args[i];
        }

        /* Varargs */
        if (proto->has_vararg) {
            int vararg_count = nargs > num_params ? nargs - num_params : 0;
            cf->vararg_count = vararg_count;
            if (vararg_count > 0) {
                cf->varargs = (LjValue *)lj_alloc(vararg_count * sizeof(LjValue));
                for (int i = 0; i < vararg_count; i++) {
                    cf->varargs[i] = args[num_params + i];
                }
            } else {
                cf->varargs = NULL;
            }
        } else {
            cf->varargs = NULL;
            cf->vararg_count = 0;
        }

        /* Execute */
        vm_execute(vm, cf);
        vm->frame_count--;

        /* Collect results */
        /* The frame's result is stored via OP_RETURN into cf->regs.
         * We use a convention: on RETURN, results are left in cf->regs[ret_base..] */
        int actual_results = cf->call_result_count;
        if (actual_results < 0) actual_results = 0;

        int copy_count = nresults == MULTIRET ? actual_results :
                        (nresults < actual_results ? nresults : actual_results);

        for (int i = 0; i < copy_count; i++) {
            dst_regs[i] = cf->regs[i];  /* results stored at base of frame temp area */
        }
        /* Pad with nil if nresults > actual */
        if (nresults != MULTIRET) {
            for (int i = copy_count; i < nresults; i++) {
                dst_regs[i] = lj_nil();
            }
        }

        return actual_results;
    }

    lj_vm_error(vm, "attempt to call a %s value", lj_typename(func));
    return 0;  /* unreachable */
}

/* --- Main execution loop --- */

/* Result storage for return values between frames */
static LjValue return_buf[MAX_REGISTERS];
static int return_count;

static void vm_execute(LjVM *vm, LjCallFrame *cf) {
    LjValue *R = cf->regs;
    LjValue *K = (LjValue *)cf->proto->constants;  /* Not directly — see below */
    LjProto *proto = cf->proto;
    uint32_t pc = 0;

    /* We don't cast constants to LjValue[] because they ARE LjValue[].
     * The loader creates them as LjValue*. */

    while (pc < proto->op_count) {
        LjInstruction ins = proto->ops[pc];
        int dst = ins.a;
        int a   = ins.b;
        int b   = ins.c;

        switch (ins.op) {

        case OP_MOVE:
            R[dst] = R[a];
            break;

        case OP_LOADK:
            R[dst] = K[a - 1];  /* constants are 1-indexed in Lua */
            break;

        case OP_LOADBOOL:
            R[dst] = lj_bool(a != 0);
            break;

        case OP_LOADNIL:
            for (int i = 0; i < a; i++) {
                R[dst + i] = lj_nil();
            }
            break;

        case OP_ADD: {
            double na = lj_as_number(R[a]);
            double nb = lj_as_number(R[b]);
            R[dst] = lj_number(na + nb);
            break;
        }

        case OP_SUB: {
            double na = lj_as_number(R[a]);
            double nb = lj_as_number(R[b]);
            R[dst] = lj_number(na - nb);
            break;
        }

        case OP_MUL: {
            double na = lj_as_number(R[a]);
            double nb = lj_as_number(R[b]);
            R[dst] = lj_number(na * nb);
            break;
        }

        case OP_DIV: {
            double na = lj_as_number(R[a]);
            double nb = lj_as_number(R[b]);
            R[dst] = lj_number(na / nb);
            break;
        }

        case OP_EQ:
            R[dst] = lj_bool(lj_equal(R[a], R[b]));
            break;

        case OP_LT: {
            double na = lj_as_number(R[a]);
            double nb = lj_as_number(R[b]);
            R[dst] = lj_bool(na < nb);
            break;
        }

        case OP_NOT:
            R[dst] = lj_bool(!lj_truthy(R[a]));
            break;

        case OP_JMP:
            pc += a;  /* a is the offset */
            break;

        case OP_JF:
            if (!lj_truthy(R[dst])) {
                pc += a;
            }
            break;

        case OP_RETURN: {
            int count = a;  /* number of return values */
            int base = dst; /* first return register */

            if (count == MULTIRET) {
                /* Use the call result count from last call */
                count = cf->call_result_count;
                if (count < 1) count = 1;
            }

            /* Store results for caller to pick up */
            cf->call_result_count = count;
            /* Move results to beginning of regs for caller to read */
            for (int i = 0; i < count; i++) {
                return_buf[i] = R[base + i];
            }
            return_count = count;

            /* Copy back to regs[0..] so caller can read them */
            for (int i = 0; i < count; i++) {
                R[i] = return_buf[i];
            }

            /* Close all upvalues in this frame */
            close_upvalues(vm, R, 0);
            pc = proto->op_count;  /* exit loop */
            break;
        }

        case OP_CALL: {
            LjValue func = R[dst];
            int nargs = a;
            int nresults = b;

            /* Gather arguments from R[dst+1..dst+nargs] */
            LjValue args[256];
            for (int i = 0; i < nargs; i++) {
                args[i] = R[dst + 1 + i];
            }

            /* Call and receive results into R[dst..] */
            LjValue results[256];
            int actual = vm_do_call(vm, func, nargs, args, results, nresults);

            /* Place results */
            if (nresults == MULTIRET) {
                for (int i = 0; i < actual; i++) {
                    R[dst + i] = results[i];
                }
                cf->call_result_count = actual;
            } else {
                int copy = actual < nresults ? actual : nresults;
                for (int i = 0; i < copy; i++) {
                    R[dst + i] = results[i];
                }
                for (int i = copy; i < nresults; i++) {
                    R[dst + i] = lj_nil();
                }
                cf->call_result_count = nresults;
            }
            break;
        }

        case OP_NEWTABLE:
            R[dst] = lj_table(lj_tab_new());
            break;

        case OP_SETFIELD: {
            /* R[dst][K[a]] = R[b] */
            LjTable *t = lj_as_table(R[dst]);
            LjValue key = K[a - 1];  /* 1-indexed */
            lj_tab_set(t, key, R[b]);
            break;
        }

        case OP_GETFIELD: {
            /* R[dst] = R[a][K[b]] */
            LjTable *t = lj_as_table(R[a]);
            LjValue key = K[b - 1];  /* 1-indexed */
            R[dst] = lj_tab_get(t, key);
            break;
        }

        case OP_SETTABLE: {
            /* R[dst][R[a]] = R[b] */
            LjTable *t = lj_as_table(R[dst]);
            lj_tab_set(t, R[a], R[b]);
            break;
        }

        case OP_GETTABLE: {
            /* R[dst] = R[a][R[b]] */
            LjTable *t = lj_as_table(R[a]);
            R[dst] = lj_tab_get(t, R[b]);
            break;
        }

        case OP_CONCAT: {
            /* R[dst] = R[a] .. R[a+1] .. ... .. R[b] */
            R[dst] = concat_range(vm, R, a, b);
            break;
        }

        case OP_UNM:
            R[dst] = lj_number(-lj_as_number(R[a]));
            break;

        case OP_LEN: {
            LjValue v = R[a];
            if (lj_is_table(v)) {
                R[dst] = lj_number((double)lj_tab_len(lj_as_table(v)));
            } else if (lj_is_string(v)) {
                R[dst] = lj_number((double)lj_str_len(lj_as_string(v)));
            } else {
                lj_vm_error(vm, "attempt to get length of a %s value", lj_typename(v));
            }
            break;
        }

        case OP_MOD: {
            double na = lj_as_number(R[a]);
            double nb = lj_as_number(R[b]);
            R[dst] = lj_number(fmod(na, nb));
            break;
        }

        case OP_POW: {
            double na = lj_as_number(R[a]);
            double nb = lj_as_number(R[b]);
            R[dst] = lj_number(pow(na, nb));
            break;
        }

        case OP_BOR: {
            int32_t ia = (int32_t)lj_as_number(R[a]);
            int32_t ib = (int32_t)lj_as_number(R[b]);
            R[dst] = lj_number((double)(ia | ib));
            break;
        }

        case OP_BAND: {
            int32_t ia = (int32_t)lj_as_number(R[a]);
            int32_t ib = (int32_t)lj_as_number(R[b]);
            R[dst] = lj_number((double)(ia & ib));
            break;
        }

        case OP_BXOR: {
            int32_t ia = (int32_t)lj_as_number(R[a]);
            int32_t ib = (int32_t)lj_as_number(R[b]);
            R[dst] = lj_number((double)(ia ^ ib));
            break;
        }

        case OP_SHL: {
            int32_t ia = (int32_t)lj_as_number(R[a]);
            int32_t ib = (int32_t)lj_as_number(R[b]);
            R[dst] = lj_number((double)((uint32_t)ia << (ib & 31)));
            break;
        }

        case OP_SHR: {
            uint32_t ua = (uint32_t)(int32_t)lj_as_number(R[a]);
            int32_t ib = (int32_t)lj_as_number(R[b]);
            R[dst] = lj_number((double)(ua >> (ib & 31)));
            break;
        }

        case OP_SAR: {
            int32_t ia = (int32_t)lj_as_number(R[a]);
            int32_t ib = (int32_t)lj_as_number(R[b]);
            R[dst] = lj_number((double)(ia >> (ib & 31)));
            break;
        }

        case OP_IDIV: {
            double na = lj_as_number(R[a]);
            double nb = lj_as_number(R[b]);
            R[dst] = lj_number(floor(na / nb));
            break;
        }

        case OP_BNOT: {
            int32_t ia = (int32_t)lj_as_number(R[a]);
            R[dst] = lj_number((double)(~ia));
            break;
        }

        case OP_VARARG: {
            int count = a;  /* number of varargs to copy (0 = all) */
            int fixed = b;  /* number of fixed expressions before varargs */
            int avail = cf->vararg_count;

            if (count == 0) count = avail;  /* VARARG_ALL */

            for (int i = 0; i < count; i++) {
                if (i < avail) {
                    R[dst + i] = cf->varargs[i];
                } else {
                    R[dst + i] = lj_nil();
                }
            }
            cf->call_result_count = fixed + count;
            break;
        }

        case OP_GETUPVAL: {
            /* R[dst] = upvalues[a].value */
            LjUpvalue *uv = cf->upvalues[a - 1];  /* 1-indexed in Lua */
            if (uv->open) {
                R[dst] = uv->frame[uv->reg];
            } else {
                R[dst] = uv->value;
            }
            break;
        }

        case OP_SETUPVAL: {
            /* upvalues[dst].value = R[a] */
            LjUpvalue *uv = cf->upvalues[dst - 1];  /* 1-indexed */
            if (uv->open) {
                uv->frame[uv->reg] = R[a];
            } else {
                uv->value = R[a];
            }
            break;
        }

        case OP_CLOSURE: {
            /* Create a closure from constant[a] (which is a sub-Proto) */
            /* K[a-1] stores a LjValue that wraps the proto pointer.
             * Actually, for sub-protos, the loader stores the LjProto* in the constant
             * slot as a special value. We'll use a convention: proto constants are stored
             * as lj_closure(NULL) placeholder and the actual proto is in a parallel array.
             * 
             * SIMPLER: store protos in constants as the raw pointer cast. The loader
             * puts them there. We extract with a cast. */
            LjProto *sub_proto = (LjProto *)(uintptr_t)(K[a - 1] & PTR_MASK);

            LjClosure *cls = (LjClosure *)lj_alloc(sizeof(LjClosure));
            cls->proto = sub_proto;
            cls->num_upvalues = sub_proto->num_upvalues;

            if (sub_proto->num_upvalues > 0) {
                cls->upvalues = (LjUpvalue **)lj_alloc(
                    sub_proto->num_upvalues * sizeof(LjUpvalue *));

                for (int i = 0; i < sub_proto->num_upvalues; i++) {
                    int16_t desc = sub_proto->upvalue_descs[i];
                    if (desc > 0) {
                        /* Direct capture from current frame's register */
                        cls->upvalues[i] = capture_upvalue(vm, R, (uint16_t)desc);
                    } else {
                        /* Indirect: copy from enclosing closure's upvalue */
                        int idx = -desc;
                        cls->upvalues[i] = cf->upvalues[idx - 1];
                    }
                }
            } else {
                cls->upvalues = NULL;
            }

            R[dst] = lj_closure(cls);
            break;
        }

        case OP_CLOSE:
            close_upvalues(vm, R, dst);
            break;

        case OP_TFORCALL: {
            /* R(dst+3)..R(dst+2+a) = R(dst)(R(dst+1), R(dst+2)) */
            LjValue iter_fn = R[dst];
            LjValue state = R[dst + 1];
            LjValue control = R[dst + 2];
            int nvars = a;

            LjValue args[2] = { state, control };
            LjValue results[16];
            int actual = vm_do_call(vm, iter_fn, 2, args, results,
                                    nvars > 16 ? 16 : nvars);

            for (int i = 0; i < nvars; i++) {
                R[dst + 3 + i] = (i < actual) ? results[i] : lj_nil();
            }
            break;
        }

        case OP_TFORLOOP: {
            /* if R(dst+3) ~= nil then R(dst+2) = R(dst+3); pc += offset */
            if (!lj_is_nil(R[dst + 3])) {
                R[dst + 2] = R[dst + 3];
                pc += a;  /* a is the offset */
            }
            break;
        }

        default:
            lj_vm_error(vm, "unknown opcode: %d", ins.op);
            break;
        }

        pc++;
    }
}

/* --- Public API --- */

LjValue lj_vm_exec(LjVM *vm, LjProto *proto) {
    LjCallFrame *cf = &vm->frames[vm->frame_count++];
    cf->proto = proto;
    cf->ip = proto->ops;
    cf->ip_idx = 0;
    cf->op_count = proto->op_count;
    cf->upvalues = NULL;
    cf->num_upvalues = 0;
    cf->call_result_count = 0;
    cf->varargs = NULL;
    cf->vararg_count = 0;

    /* Allocate registers */
    cf->regs = (LjValue *)lj_alloc(MAX_REGISTERS * sizeof(LjValue));
    for (int i = 0; i < MAX_REGISTERS; i++) cf->regs[i] = lj_nil();

    /* R[0] = global env */
    cf->regs[0] = lj_table(vm->globals);

    vm_execute(vm, cf);
    vm->frame_count--;

    /* Return the first result */
    LjValue result = cf->regs[0];
    return result;
}

int lj_vm_call(LjVM *vm, LjValue func, int nargs, LjValue *args,
               LjValue *out_results, int max_results) {
    return vm_do_call(vm, func, nargs, args, out_results, max_results);
}
