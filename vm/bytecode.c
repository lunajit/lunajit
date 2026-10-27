#include <stdlib.h>
#include <string.h>

#include "bytecode.h"
#include "error.h"
#include "gc.h"
#include "strings.h"

// readFail throws for readProto, which roots the object it is building (see
// gcPushRoot) and has to undo that on the way out: a malformed image throws
// part-way through and the caller may catch it.  A stale root pinpoints a dead
// object for the rest of the process, and enough of them exhaust the root
// stack.  `base` is the depth readProto found on entry.
static void readFail(size_t base, const char *msg) __attribute__((noreturn));
static void readFail(size_t base, const char *msg) {
    gcRootSetDepth(base);
    fail(msg);
}

void tagProto(Proto *p, const char *name) {
    p->srcName = name;
    for (int i = 1; i <= p->numConsts; i++)
        if (isKind(p->consts[i], O_PRO)) tagProto(asObj(p->consts[i]), name);
}

static uint8_t r8(Reader *r) {
    if (r->p >= r->end) fail("truncated bytecode");
    return *r->p++;
}
static uint16_t r16(Reader *r) { uint16_t a = r8(r); return a | ((uint16_t)r8(r) << 8); }

// Unsigned LEB128, by way of readFail so a truncated or overlong encoding
// unwinds the temporary roots readProto pushed.  Five bytes is the most a
// 32-bit value can need; a sixth continuation byte is a malformed image.
static uint32_t rvar(Reader *r, size_t base) {
    uint32_t v = 0;
    for (int shift = 0; shift <= 28; shift += 7) {
        if (r->p >= r->end) readFail(base, "truncated bytecode");
        uint8_t b = *r->p++;
        v |= (uint32_t)(b & 0x7F) << shift;
        if (!(b & 0x80)) return v;
    }
    readFail(base, "bad debug info");
}

// Zigzag: even n is n/2, odd n is -(n+1)/2, so a delta either way stays small.
static int32_t unzig(uint32_t v) { return (int32_t)(v >> 1) ^ -(int32_t)(v & 1); }

// ljb3 string table lookup.  The table is kept as length-prefixed bytes; a
// linear scan is cheap here (a few thousand references, one image load) and
// avoids an allocation that could leak if the image is malformed and
// readProto unwinds a caught error.
static const uint8_t *poolStr(Reader *r, uint16_t index, uint16_t *outLen, size_t base) {
    if (!r->pool || index == 0 || index > r->poolCount)
        readFail(base, "bad string index");
    const uint8_t *p = r->pool;
    for (uint16_t i = 1; i <= r->poolCount; i++) {
        if (p + 2 > r->poolEnd) readFail(base, "truncated string table");
        uint16_t len = (uint16_t)p[0] | ((uint16_t)p[1] << 8);
        p += 2;
        if (p + len > r->poolEnd) readFail(base, "truncated string table");
        if (i == index) { *outLen = len; return p; }
        p += len;
    }
    readFail(base, "bad string index");
}

// ---------------------------------------------------------------------------
// Image verification
//
// A .ljbc image is untrusted input: load()/loadstring() reach the reader
// through any string that starts with the magic.  The interpreter's hot
// handlers rely on the reader for the bounds they do not repeat per dispatch,
// so every operand used by an opcode -- registers, register spans, constants
// (including the fused and nibble-packed forms), upvalue indexes, CLOSURE
// descriptors and branch targets -- is checked here, once.  The rules are the
// compiler's own invariants: an image from Proto:bytecode, including the
// fusion passes the embedded bundles run, must still load.
// ---------------------------------------------------------------------------

// The deepest constant-proto nesting an image may declare.  Normal compiler
// output nests a handful of levels; the cap exists so a crafted image cannot
// turn readProto's recursion into a C-stack overflow.
#define MAX_PROTO_DEPTH 128

// One register index.
static void needReg(size_t base, int regs, uint32_t r) {
    if (r >= (uint32_t)regs) readFail(base, "register span out of range");
}

// `count` registers starting at `first` (count 0 checks `first` alone).
static void needSpan(size_t base, int regs, uint32_t first, uint32_t count) {
    if (count == 0) { needReg(base, regs, first); return; }
    if ((uint64_t)first + count > (uint64_t)regs)
        readFail(base, "register span out of range");
}

// A constant index.  0 is the always-nil constant, so it is always valid.
static void needConst(size_t base, uint32_t k, uint32_t numConsts) {
    if (k > numConsts) readFail(base, "constant index out of range");
}

// An upvalue index: the interpreter does `cl->upvals[i - 1]`.
static void needUp(size_t base, uint32_t up, uint32_t numUpvals) {
    if (up < 1 || up > numUpvals) readFail(base, "bad upvalue index");
}

// A pc-relative branch target.  Offsets are relative to the next instruction,
// and a target of numOps would fetch past the code array.
static void needBranch(size_t base, uint32_t pc, int32_t off, uint32_t numOps) {
    int64_t target = (int64_t)pc + 1 + off;
    if (target < 0 || target >= (int64_t)numOps)
        readFail(base, "branch target out of range");
}

// Every fall-through path has to end in RET.  Reachability, not a scan for a
// final RET, is what matters: a `while true do end` chunk legitimately has
// dead instructions after its only loop.  Unreachable instructions are still
// verified above, so dead bytes cannot smuggle in an unvalidated operand.
static void verifyTermination(Proto *p, size_t rootBase) {
    uint32_t n = p->numOps;
    uint8_t *seen = calloc(n, 1);
    uint32_t *work = malloc((size_t)n * sizeof *work);
    if (!seen || !work) {
        free(seen);
        free(work);
        readFail(rootBase, "out of memory");
    }
    uint32_t sp = 0;
    seen[0] = 1;
    work[sp++] = 0;
    while (sp) {
        uint32_t pc = work[--sp];
        const uint8_t *ins = p->code + (size_t)pc * 4;
        int32_t target = INT32_MIN;
        int term = 0;
        switch (ins[0]) {
        case RET: term = 1; break;
        case JMP:
            target = (int32_t)pc + 1 + (int16_t)((uint16_t)ins[2] | ((uint16_t)ins[3] << 8));
            term = 2;
            break;
        case JF: case JNIL: case JT: case FPREP: case FLOOP: case FFLOOP:
            target = (int32_t)pc + 1 + (int16_t)((uint16_t)ins[2] | ((uint16_t)ins[3] << 8));
            break;
        case EQKJF: case LTKJF: case LEKJF: case ADDLOOP:
            target = (int32_t)pc + 1 + (int8_t)ins[3];
            break;
        case TYPEEQ:
            target = (int32_t)pc + 1 + (ins[3] >> 4);
            break;
        case MULSETTABLOOP: case TABADDLOOP:
            target = (int32_t)pc + 1 + ((int)ins[3] >> 4) - 8;
            break;
        case MULKMODADDLOOP:
            target = (int32_t)pc + 1 + ((int)ins[1] >> 4) - 8;
            break;
        default: break;
        }
        if (target != INT32_MIN && target >= 0 && (uint32_t)target < n &&
            !seen[target]) {
            seen[target] = 1;
            work[sp++] = (uint32_t)target;
        }
        if (term) continue;
        if (pc + 1 >= n) {
            free(seen);
            free(work);
            readFail(rootBase, "code falls off the end");
        }
        if (!seen[pc + 1]) {
            seen[pc + 1] = 1;
            work[sp++] = pc + 1;
        }
    }
    free(seen);
    free(work);
}

static void verifyProto(Proto *p, size_t rootBase) {
    uint32_t n = p->numOps;
    if (n == 0) readFail(rootBase, "empty code");
    // numRegs == 0 means an image without the field: the frame clears and the
    // verifier allows every slot, the same fallback the interpreter uses.
    int regs = p->numRegs ? p->numRegs : REGS;
    // The caller clears numRegs slots and then copies numParams arguments into
    // R[1..].  More parameters than registers means the extra parameter slots
    // are neither cleared nor written: they keep the previous frame's values.
    // Equality is allowed: a hand-built image that declares exactly its
    // parameter registers (the compiler itself always reserves one more) still
    // has every parameter written by the caller.
    if (p->numRegs && p->numParams > p->numRegs)
        readFail(rootBase, "register/parameter count inconsistent");
    uint32_t nk = p->numConsts, nup = p->numUpvals;

    for (uint32_t pc = 0; pc < n; pc++) {
        const uint8_t *ins = p->code + (size_t)pc * 4;
        uint32_t op = ins[0], a = ins[1], b = ins[2], c = ins[3];
        uint32_t bc = b | (c << 8);
        // Packed operands: a low/high nibble is a register or a constant.
        uint32_t lo = c & 0x0F, hi = c >> 4;
        switch (op) {
        case MOVE: needReg(rootBase, regs, a); needReg(rootBase, regs, b); break;
        case LOADK: needReg(rootBase, regs, a); needConst(rootBase, bc, nk); break;
        case GETTAB: case SETTAB:
        case ADD: case SUB: case MUL: case DIV: case IDIV: case MOD: case POW:
        case BAND: case BOR: case BXOR: case SHL: case SHR: case SAR:
        case CONCAT: case EQ: case LT: case LE:
        case TABADD:
            needReg(rootBase, regs, a);
            needReg(rootBase, regs, b);
            needReg(rootBase, regs, c);
            break;
        case GETFIELD: case SETFIELD:
        case ADDK: case SUBK: case MULK: case MODK:
        case EQK: case LTK: case LEK:
        case MULSETTAB:
            needReg(rootBase, regs, a);
            needReg(rootBase, regs, b);
            needConst(rootBase, c, nk);
            break;
        case NEWTAB: case CLOSE:
            needReg(rootBase, regs, a);
            break;
        case LEN: case NOT: case UNM: case BNOT:
            needReg(rootBase, regs, a);
            needReg(rootBase, regs, b);
            break;
        case JMP:
            needBranch(rootBase, pc, (int16_t)bc, n);
            break;
        case JF:
            needReg(rootBase, regs, a);
            needBranch(rootBase, pc, (int16_t)bc, n);
            break;
        case CALL:
        case CALL0:
        case CALL1:
            // For CALL, b is one past the last argument and 0 means "up to the
            // stack top"; for the fused forms b is the register holding the
            // callee copy or the argument.  c is one past the last result in
            // every form, and 0 means "as many as the callee returns".
            needReg(rootBase, regs, a);
            if (op == CALL) {
                if (b) needSpan(rootBase, regs, a, b);
            } else {
                needReg(rootBase, regs, b);
                if (op == CALL1) needSpan(rootBase, regs, a, 2);
            }
            if (c) needSpan(rootBase, regs, a, c - 1);
            break;
        case RET:
            needReg(rootBase, regs, a);
            if (b > 1) needSpan(rootBase, regs, a, b - 1);
            break;
        case CLOSURE: {
            needReg(rootBase, regs, a);
            needConst(rootBase, bc, nk);
            if (bc < 1 || !isKind(p->consts[bc], O_PRO))
                readFail(rootBase, "closure constant out of range");
            // The descriptor list is instantiated against *this* frame: a
            // negative entry indexes the parent's upvalue array, a
            // non-negative one this frame's registers.
            Proto *sub = asObj(p->consts[bc]);
            for (int j = 0; j < sub->numUpvals; j++) {
                int16_t d = sub->upvals[j];
                if (d < 0) {
                    if ((uint32_t)(-d) > nup)
                        readFail(rootBase, "bad upvalue descriptor");
                } else if ((uint32_t)d >= (uint32_t)regs) {
                    readFail(rootBase, "bad upvalue descriptor");
                }
            }
            break;
        }
        case GETUPV:
            needReg(rootBase, regs, a);
            needUp(rootBase, b, nup);
            break;
        case SETUPV:
            needUp(rootBase, a, nup);
            needReg(rootBase, regs, b);
            break;
        case VARARG:
            needReg(rootBase, regs, a);
            if (b > 1) needSpan(rootBase, regs, a, b - 1);
            break;
        case SETLIST:
            // R[a][R[c] + i] = R[b + i] for i up to the runtime stack top;
            // top is bounded by the frame, so only the base needs checking.
            needReg(rootBase, regs, a);
            needReg(rootBase, regs, b);
            needReg(rootBase, regs, c);
            break;
        case FPREP: case FLOOP: case FFLOOP:
            needSpan(rootBase, regs, a, 3);
            needBranch(rootBase, pc, (int16_t)bc, n);
            break;
        case SELF:
            needSpan(rootBase, regs, a, 2);
            needReg(rootBase, regs, b);
            needConst(rootBase, c, nk);
            break;
        case SETLISTK:
            needReg(rootBase, regs, a);
            needSpan(rootBase, regs, b, c);
            break;
        case NEWREC: {
            // R[a+1] = record(R[a], R[a+2..a+1+b], K[c..c+b-1]).
            needSpan(rootBase, regs, a, (uint32_t)b + 2);
            uint32_t first = c, nf = b;
            if (first < 1 || nf < 1 || first + nf - 1 > nk)
                readFail(rootBase, "record field list out of range");
            for (uint32_t i = 0; i < nf; i++)
                if (!isKind(p->consts[first + i], O_STR))
                    readFail(rootBase, "record field name is not a string");
            break;
        }
        case TFORCALL:
            // R[a], R[a+1], R[a+2] are the iterator, state and control;
            // R[b..b+c-1] receive the results and c >= 1 keeps JNIL meaningful.
            needSpan(rootBase, regs, a, 3);
            if (c < 1) readFail(rootBase, "register span out of range");
            needSpan(rootBase, regs, b, c);
            break;
        case JNIL:
            needReg(rootBase, regs, a);
            needBranch(rootBase, pc, (int16_t)bc, n);
            break;
        case GETUPVSELF:
            needSpan(rootBase, regs, a, 2);
            needUp(rootBase, b, nup);
            needConst(rootBase, c, nk);
            break;
        case GETUPV2:
            needSpan(rootBase, regs, a, 2);
            needUp(rootBase, b, nup);
            needUp(rootBase, c, nup);
            break;
        case JT:
            needReg(rootBase, regs, a);
            needBranch(rootBase, pc, (int16_t)bc, n);
            break;
        case MOVE2:
            needSpan(rootBase, regs, a, 2);
            needReg(rootBase, regs, b);
            needReg(rootBase, regs, c);
            break;
        case CALLG: case CALLU: {
            // shape = (nargs+1) | ((nresult+1) << 4).
            needReg(rootBase, regs, a);
            if (op == CALLG) needConst(rootBase, b, nk);
            else needUp(rootBase, b, nup);
            uint32_t nargs = lo, nres = hi;
            if (nargs) needSpan(rootBase, regs, a, nargs);
            if (nres) needSpan(rootBase, regs, a, nres - 1);
            break;
        }
        case GETUPVFIELD:
            needReg(rootBase, regs, a);
            needUp(rootBase, b, nup);
            needConst(rootBase, c, nk);
            break;
        case CALLG1:
            needSpan(rootBase, regs, a, 2);
            needConst(rootBase, b, nk);
            needReg(rootBase, regs, c);
            break;
        case CALLU1SUB:
            needSpan(rootBase, regs, a, 2);
            needUp(rootBase, b, nup);
            needReg(rootBase, regs, lo);
            needConst(rootBase, hi, nk);
            break;
        case SELFCALL1:
            needSpan(rootBase, regs, a, 3);
            needReg(rootBase, regs, b);
            needConst(rootBase, lo, nk);
            needReg(rootBase, regs, hi);
            break;
        case MODKADDK: case MULKMODK:
            needReg(rootBase, regs, a);
            needReg(rootBase, regs, b);
            needConst(rootBase, lo, nk);
            needConst(rootBase, hi, nk);
            break;
        case EQKJF: case LTKJF: case LEKJF:
            needReg(rootBase, regs, a);
            needConst(rootBase, b, nk);
            needBranch(rootBase, pc, (int8_t)c, n);
            break;
        case ADDLOOP:
            // ADD a,a,b, then the numeric-for control at a+1..a+3.
            needReg(rootBase, regs, b);
            needSpan(rootBase, regs, a, 4);
            needBranch(rootBase, pc, (int8_t)c, n);
            break;
        case TYPEEQ:
            needReg(rootBase, regs, a);
            needReg(rootBase, regs, b);
            needConst(rootBase, lo, nk);
            needBranch(rootBase, pc, (int32_t)hi, n);
            break;
        case GETFIELD2: case FIELDADD: case FIELDMUL:
            // K[c>>4] is the key; c&15 is the second table's register.
            needSpan(rootBase, regs, a, 2);
            needReg(rootBase, regs, b);
            needConst(rootBase, hi, nk);
            needReg(rootBase, regs, lo);
            break;
        case MULSETTABLOOP:
            // MULSETTAB a,b,K[c&15], then the loop control based at b.
            needReg(rootBase, regs, a);
            needConst(rootBase, lo, nk);
            needSpan(rootBase, regs, b, 3);
            needBranch(rootBase, pc, (int32_t)hi - 8, n);
            break;
        case TABADDLOOP:
            // R[a] += R[b][R[c&15]], then the control based at a+1.
            needReg(rootBase, regs, b);
            needReg(rootBase, regs, lo);
            needSpan(rootBase, regs, a, 4);
            needBranch(rootBase, pc, (int32_t)hi - 8, n);
            break;
        case MULKMODADDLOOP: {
            // sum = a&15, src = b&15, K[b>>4] and K[c&15]; control at sum+1.
            uint32_t sum = a & 0x0F, src = b & 0x0F;
            needConst(rootBase, b >> 4, nk);
            needConst(rootBase, lo, nk);
            needSpan(rootBase, regs, sum, 4);
            needReg(rootBase, regs, src);
            needBranch(rootBase, pc, (int32_t)(a >> 4) - 8, n);
            break;
        }
        case UPVADD:
            needReg(rootBase, regs, a);
            needUp(rootBase, b, nup);
            needConst(rootBase, c, nk);
            break;
        case NEWTAB2:
            // (value register | key constant << 4) in each of b and c.
            needReg(rootBase, regs, a);
            needConst(rootBase, b >> 4, nk);
            needReg(rootBase, regs, b & 0x0F);
            needConst(rootBase, hi, nk);
            needReg(rootBase, regs, lo);
            break;
        default:
            // Reached for any byte >= OP_COUNT; the dispatch table has a
            // handler for every byte, but none of them is this opcode.
            readFail(rootBase, "bad opcode");
        }
    }
    verifyTermination(p, rootBase);
}

Proto *readImage(const uint8_t *data, size_t size) {
    Reader r = {0};
    r.end = data + size;
    if (size < 4) fail("truncated bytecode");
    if (!memcmp(data, "ljb3", 4)) {
        r.p = data + 4;
        uint8_t flags = r8(&r);
        r.hasDebug = (flags & 1) != 0;
        r.poolCount = r16(&r);
        r.pool = r.p;
        for (uint16_t i = 0; i < r.poolCount; i++) {
            if (r.p + 2 > r.end) fail("truncated string table");
            uint16_t len = (uint16_t)r.p[0] | ((uint16_t)r.p[1] << 8);
            r.p += 2;
            if (r.p + len > r.end) fail("truncated string table");
            r.p += len;
        }
        r.poolEnd = r.p;
    } else if (!memcmp(data, "ljb2", 4)) {
        r.p = data + 4;
        r.hasDebug = 1;
    } else {
        fail("not an ljbc image");
    }
    Proto *p = readProto(&r);
    // The root proto is the whole body: bytes left over mean the image was
    // padded, truncated in a way the run-length debug data hid, or spliced.
    if (r.p != r.end) fail("trailing bytes");
    // The chunk's closure is built without a parent, so it has no upvalue
    // cells to point at: a root that declares one could only load a null
    // Upval*.  No compiler output does this.
    if (p->numUpvals != 0) fail("bad upvalue index");
    return p;
}

Proto *readProto(Reader *r) {
    // The heap is left exactly as it was found, even though a malformed image
    // makes this function throw part-way through: the temporary roots below
    // are a stack and an unwinding caller would otherwise leave it dirty.
    size_t rootBase = gcRootDepth();
    // A constant tree can nest as deep as the image says.  Recursion is the
    // simplest reader, so cap the depth rather than letting a 65535-deep
    // image overflow the C stack.
    if (r->depth >= MAX_PROTO_DEPTH)
        readFail(rootBase, "proto nesting too deep");
    r->depth++;

    // Zeroed: the fields below are filled in across several further
    // allocations (the upvalue array, then the constants, which may recurse
    // into nested protos, then the code and the debug arrays), and each of
    // those allocations may collect.  A collection must never follow the
    // previous occupant's pointers out of this object.
    Proto *p = gcAllocZeroed(sizeof(Proto), O_PRO);
    // Rooted until the caller has it.  gcAllocZeroed reserves, so no
    // collection can happen between the allocation and this push — but every
    // allocation after it can, and until the last field is assigned the only
    // reference to `p` is this local, which the conservative C stack scan is
    // not obliged to find.
    gcPushRoot(p);
    p->numParams = r8(r);
    p->hasVararg = r8(r);
    p->numRegs = r8(r);
    p->numUpvals = r16(r);
    p->numConsts = r16(r);
    p->numOps = r16(r);
    // A proto with no ops would make run() fetch past its code array.  Check
    // it before any allocation, both for speed and so the message is the same
    // for every zero-op image.
    if (p->numOps == 0) readFail(rootBase, "empty code");

    p->upvals = malloc(p->numUpvals * sizeof(int16_t) + 1);
    if (!p->upvals) readFail(rootBase, "out of memory");
    for (int i = 0; i < p->numUpvals; i++) p->upvals[i] = (int16_t)r16(r);

    // Hot-compilation state (see interp.c): every closure of the proto
    // shares it, so it starts empty here, at the only place a proto is born.
    // Two region slots: the two most common hot loops per function each get
    // their own machine-code region; further loops stay interpreted.
    p->calls = 0;
    p->jit = NIL;
    p->region = NIL;
    p->regionPc = -1;
    p->region2 = NIL;
    p->regionPc2 = -1;

    // Constant 0 is always nil, so LOADK dst,0 is the nil load.  calloc:
    // the GC can run mid-loop and treats the unfilled tail as nil.
    p->consts = calloc(p->numConsts + 1, sizeof(Value));
    if (!p->consts) readFail(rootBase, "out of memory");
    p->consts[0] = NIL;
    for (int i = 1; i <= p->numConsts; i++) {
        switch (r8(r)) {
        case 0: p->consts[i] = NIL; break;
        case 1: p->consts[i] = FALSE; break;
        case 2: p->consts[i] = TRUE; break;
        case 3: {
            uint64_t b = 0;
            for (int j = 0; j < 8; j++) b |= (uint64_t)r8(r) << (j * 8);
            union { uint64_t u; double d; } c = { b };
            p->consts[i] = num(c.d);
            break;
        }
        case 4: {
            if (r->pool) {
                uint16_t index = r16(r);
                uint16_t len = 0;
                const uint8_t *s = poolStr(r, index, &len, rootBase);
                p->consts[i] = newStr((const char *)s, len);
            } else {
                uint16_t len = r16(r);
                if (r->p + len > r->end) readFail(rootBase, "truncated bytecode");
                p->consts[i] = newStr((const char *)r->p, len);
                r->p += len;
            }
            break;
        }
        case 5: p->consts[i] = obj(readProto(r)); break;
        default: readFail(rootBase, "bad constant tag");
        }
    }

    size_t len = (size_t)p->numOps * 4;
    if (r->p + len > r->end) readFail(rootBase, "truncated bytecode");
    p->code = malloc(len);
    if (!p->code) readFail(rootBase, "out of memory");
    memcpy(p->code, r->p, len);
    r->p += len;

    // Every operand is verified once here, so the interpreter's hot
    // handlers can index registers, constants and upvalues without repeating
    // the check (see verifyProto).
    verifyProto(p, rootBase);

    // Debug info: the source position of each op, for error tracebacks (see
    // Proto:serialize).  Run-length encoded -- one run per stretch of ops
    // sharing a position, each a count and the position as a delta from the
    // previous run's, both zigzag LEB128.  The runs are expanded here into the
    // per-op arrays the traceback and profiler paths index directly, so those
    // stay a plain array read and the encoding is confined to this function.
    size_t debugBytes = (size_t)p->numOps * sizeof(uint32_t);
    p->lines = malloc(debugBytes + 1);
    p->cols = malloc(debugBytes + 1);
    if (!p->lines || !p->cols) readFail(rootBase, "out of memory");
    if (!r->hasDebug) {
        memset(p->lines, 0, debugBytes);
        memset(p->cols, 0, debugBytes);
    } else {
        uint32_t line = 0, col = 0, at = 0;
        while (at < p->numOps) {
            uint32_t count = rvar(r, rootBase);
            // A run cannot be empty and cannot run past the op count; either
            // means the image is malformed, so stop rather than write out of
            // bounds.
            if (count == 0 || count > p->numOps - at) readFail(rootBase, "bad debug info");
            line = (uint32_t)((int32_t)line + unzig(rvar(r, rootBase)));
            col = (uint32_t)((int32_t)col + unzig(rvar(r, rootBase)));
            for (uint32_t i = 0; i < count; i++) {
                p->lines[at] = line;
                p->cols[at] = col;
                at++;
            }
        }
    }
    gcPopRoot();
    r->depth--;
    return p;
}
