// lj — the ljb4 image reader, the mode-driven verifier, and load/loadbc.
//
// An image is untrusted: load() reaches the reader through any string that
// starts with "ljb4".  The verifier checks every operand the interpreter does
// not re-check per dispatch, plus the structural rules (pairjmp successors,
// FORI/FORL and ITERC/ITERL pairing, ISNEXT targets, termination, nesting and
// exact image length).  A malformed image raises an ordinary Lua error and
// never leaves a temporary root behind.

#include <stdlib.h>
#include <string.h>

#include "lj.h"

#define MAX_PROTO_DEPTH 128
#define MAX_IMAGE_CODE  (1u << 24)

typedef struct Reader {
    const uint8_t *p, *end;
    const uint8_t *pool, *poolEnd;
    uint16_t poolCount;
    int debug;
    uint32_t depth;
    size_t roots;
} Reader;

// Operand modes and flags, straight from the generated table.
typedef struct { uint8_t a, b, c, flags; } OpInfo;
static const OpInfo opInfo[] = {
#define OP(name, ma, mb, mc, f) { ma, mb, mc, f },
    LJ_OPS(OP)
#undef OP
};

static void readFail(Reader *r, const char *msg) __attribute__((noreturn));
static void readFail(Reader *r, const char *msg) {
    gcRootSetDepth(r->roots);
    fail(msg);
}

static uint8_t r8(Reader *r) {
    if (r->p >= r->end) readFail(r, "truncated bytecode");
    return *r->p++;
}
static uint16_t r16(Reader *r) {
    uint16_t a = r8(r);
    return (uint16_t)(a | ((uint16_t)r8(r) << 8));
}
static uint32_t r32(Reader *r) {
    uint32_t a = r16(r);
    return a | ((uint32_t)r16(r) << 16);
}
static uint32_t rvar(Reader *r) {
    uint32_t v = 0;
    for (int shift = 0; shift <= 28; shift += 7) {
        uint8_t b = r8(r);
        v |= (uint32_t)(b & 0x7F) << shift;
        if (!(b & 0x80)) return v;
    }
    readFail(r, "bad debug info");
}
static int32_t unzig(uint32_t v) { return (int32_t)(v >> 1) ^ -(int32_t)(v & 1); }

static void poolStr(Reader *r, uint16_t index, const uint8_t **out, uint32_t *len) {
    if (!r->pool || index == 0 || index > r->poolCount) readFail(r, "bad string index");
    const uint8_t *p = r->pool;
    for (uint16_t i = 1; i <= r->poolCount; i++) {
        if (p + 2 > r->poolEnd) readFail(r, "truncated string table");
        uint16_t n = (uint16_t)(p[0] | ((uint16_t)p[1] << 8));
        p += 2;
        if (p + n > r->poolEnd) readFail(r, "truncated string table");
        if (i == index) { *out = p; *len = n; return; }
        p += n;
    }
    readFail(r, "bad string index");
}

// --- verification ----------------------------------------------------------

static inline void needReg(Reader *r, uint32_t reg, uint32_t frames) {
    if (reg >= frames) readFail(r, "register out of range");
}

static inline void needK(Reader *r, uint32_t k, Proto *p) {
    if (k > p->nk) readFail(r, "constant index out of range");
}
static inline void needKNonNil(Reader *r, uint32_t k, Proto *p) {
    if (k < 1 || k > p->nk) readFail(r, "constant index out of range");
}

static void badField(Reader *r, const char *field, uint32_t op, uint32_t pc) __attribute__((noreturn));
static void badField(Reader *r, const char *field, uint32_t op, uint32_t pc) {
    char msg[96];
    snprintf(msg, sizeof msg, "unused %s operand (op %u pc %u)", field, op, pc);
    readFail(r, msg);
}

static void verifyProto(Reader *r, Proto *p) {
    if (p->framesize > 250) readFail(r, "frame too large");
    if (p->numparams > p->framesize) readFail(r, "parameters exceed frame");
    if (p->isvararg > 1) readFail(r, "bad vararg flag");
    if (p->ncode == 0) readFail(r, "empty code");

    for (uint32_t i = 0; i < p->ncode; i++) {
        uint32_t ins = p->code[i];
        uint32_t op = ins & 0xFF;
        if (op >= OP_COUNT) readFail(r, "bad opcode");
        const OpInfo *oi = &opInfo[op];
        if (oi->flags & LJ_OPF_RBO) readFail(r, "runtime-only opcode in image");
        uint32_t a = (ins >> 8) & 0xFF;
        uint32_t b = (ins >> 16) & 0xFF;
        uint32_t c = (ins >> 24) & 0xFF;
        uint32_t d = ins >> 16;
        int hasd = (oi->b == LJ_MODE_NONE && oi->c != LJ_MODE_NONE);

        if (oi->a == LJ_MODE_NONE) {
            if (a != 0) badField(r, "A", op, i);
        } else if (oi->a == LJ_MODE_K || oi->a == LJ_MODE_KN ||
                   oi->a == LJ_MODE_KS || oi->a == LJ_MODE_KP ||
                   oi->a == LJ_MODE_LIT || oi->a == LJ_MODE_JMP ||
                   oi->a == LJ_MODE_UV || oi->a == LJ_MODE_PROTO ||
                   oi->a == LJ_MODE_CNT) {
            readFail(r, "bad A mode");
        } else if (oi->a == LJ_MODE_DST || oi->a == LJ_MODE_REG) {
            needReg(r, a, p->framesize);
        } else if (oi->a == LJ_MODE_BASE) {
            int wide = (op == OP_JMP || op == OP_UCLO || op == OP_LOOP);
            if (wide ? (a > p->framesize) : (a >= p->framesize))
                readFail(r, "base register out of range");
        }

        if (hasd) {
            switch (oi->c) {
            case LJ_MODE_REG: needReg(r, d, p->framesize); break;
            case LJ_MODE_BASE:
                if (d > p->framesize) readFail(r, "base out of range");
                break;
            case LJ_MODE_K:
                needK(r, d, p);
                break;
            case LJ_MODE_KN:
                needKNonNil(r, d, p);
                if (!isNum(p->k[d])) readFail(r, "constant is not a number");
                break;
            case LJ_MODE_KS:
                needKNonNil(r, d, p);
                if (!isKind(p->k[d], O_STR)) readFail(r, "constant is not a string");
                break;
            case LJ_MODE_KP:
                if (d > 2) readFail(r, "bad primitive");
                break;
            case LJ_MODE_UV:
                if (d >= p->nupvals) readFail(r, "bad upvalue index");
                break;
            case LJ_MODE_PROTO:
                needKNonNil(r, d, p);
                if (!isKind(p->k[d], O_PRO)) readFail(r, "constant is not a proto");
                break;
            case LJ_MODE_JMP: {
                int64_t target = (int64_t)i + 1 + ((int32_t)d - 0x8000);
                if (target < 0 || target >= (int64_t)p->ncode)
                    readFail(r, "branch target out of range");
                break;
            }
            case LJ_MODE_CNT:
            case LJ_MODE_LIT:
            case LJ_MODE_NONE:
            case LJ_MODE_DST:
                break;
            }
            if (oi->b != LJ_MODE_NONE) readFail(r, "bad AD operand shape");
        } else {
            if (oi->b == LJ_MODE_NONE) {
                if (b != 0) badField(r, "B", op, i);
            } else {
                switch (oi->b) {
                case LJ_MODE_REG: needReg(r, b, p->framesize); break;
                case LJ_MODE_BASE:
                    if (b > p->framesize) readFail(r, "base out of range");
                    break;
                case LJ_MODE_K: needK(r, b, p); break;
                case LJ_MODE_KN:
                    needKNonNil(r, b, p);
                    if (!isNum(p->k[b])) readFail(r, "constant is not a number");
                    break;
                case LJ_MODE_KS:
                    needKNonNil(r, b, p);
                    if (!isKind(p->k[b], O_STR)) readFail(r, "constant is not a string");
                    break;
                case LJ_MODE_KP: if (b > 2) readFail(r, "bad primitive"); break;
                case LJ_MODE_UV: if (b >= p->nupvals) readFail(r, "bad upvalue index"); break;
                case LJ_MODE_PROTO:
                    needKNonNil(r, b, p);
                    if (!isKind(p->k[b], O_PRO)) readFail(r, "constant is not a proto");
                    break;
                case LJ_MODE_JMP: {
                    int64_t target = (int64_t)i + 1 + ((int32_t)b - 0x8000);
                    if (target < 0 || target >= (int64_t)p->ncode)
                        readFail(r, "branch target out of range");
                    break;
                }
                default: break;
                }
            }
            if (oi->c == LJ_MODE_NONE) {
                if (c != 0) badField(r, "C", op, i);
            } else {
                switch (oi->c) {
                case LJ_MODE_REG: needReg(r, c, p->framesize); break;
                case LJ_MODE_BASE:
                    if (c > p->framesize) readFail(r, "base out of range");
                    break;
                case LJ_MODE_K: needK(r, c, p); break;
                case LJ_MODE_KN:
                    needKNonNil(r, c, p);
                    if (!isNum(p->k[c])) readFail(r, "constant is not a number");
                    break;
                case LJ_MODE_KS:
                    needKNonNil(r, c, p);
                    if (!isKind(p->k[c], O_STR)) readFail(r, "constant is not a string");
                    break;
                case LJ_MODE_KP: if (c > 2) readFail(r, "bad primitive"); break;
                case LJ_MODE_UV: if (c >= p->nupvals) readFail(r, "bad upvalue index"); break;
                case LJ_MODE_PROTO:
                    needKNonNil(r, c, p);
                    if (!isKind(p->k[c], O_PRO)) readFail(r, "constant is not a proto");
                    break;
                case LJ_MODE_JMP: {
                    int64_t target = (int64_t)i + 1 + ((int32_t)c - 0x8000);
                    if (target < 0 || target >= (int64_t)p->ncode)
                        readFail(r, "branch target out of range");
                    break;
                }
                default: break;
                }
            }
            if (oi->c == LJ_MODE_CNT && c == 0) {
                // 0 is the "to top / all" spelling only where the op allows it.
            }
        }

        if (oi->flags & LJ_OPF_PAIRJMP) {
            if (i + 2 >= p->ncode || (p->code[i + 1] & 0xFF) != OP_JMP)
                readFail(r, "comparison not followed by JMP");
        }

        switch (op) {
        case OP_KNIL:
            if (d < a || d >= p->framesize) readFail(r, "KNIL range");
            break;
        case OP_CAT:
            if (b > c || c >= p->framesize) readFail(r, "CAT range");
            break;
        case OP_CALL:
            if (a >= p->framesize) readFail(r, "CALL base");
            if (b && a + b > p->framesize) readFail(r, "CALL args");
            if (c > 1 && a + c - 2 >= p->framesize) readFail(r, "CALL results");
            break;
        case OP_CALLT:
            if (a >= p->framesize) readFail(r, "CALLT base");
            if (b && a + b > p->framesize) readFail(r, "CALLT args");
            break;
        case OP_RET:
            if (a > p->framesize) readFail(r, "RET base");
            if (d && a + d - 1 > p->framesize) readFail(r, "RET results");
            break;
        case OP_RET1:
            if (a >= p->framesize) readFail(r, "RET1 register");
            break;
        case OP_VARG:
            if (a >= p->framesize) readFail(r, "VARG base");
            if (b && a + b - 1 > p->framesize) readFail(r, "VARG results");
            break;
        case OP_SETLIST: {
            if (a >= p->framesize) readFail(r, "SETLIST base");
            if (b && a + b > p->framesize) readFail(r, "SETLIST range");
            double start = asNum(p->k[c]);
            if (!(start >= 1.0 && start <= 4294967295.0) || (double)(uint32_t)start != start)
                readFail(r, "SETLIST start index");
            break;
        }
        case OP_ITERC:
            if (a < 3 || a >= p->framesize) readFail(r, "ITERC base");
            if (b < 2 || a + b - 2 >= p->framesize) readFail(r, "ITERC results");
            if (c != 3) readFail(r, "ITERC args");
            break;
        case OP_SELF:
            if (a + 1 >= p->framesize || b >= p->framesize) readFail(r, "SELF range");
            break;
        case OP_TNEW:
            if (c > 20) readFail(r, "TNEW hint");
            break;
        case OP_ISEQP:
        case OP_ISNEP:
            if (d > 2) readFail(r, "bad primitive");
            break;
        case OP_ISEQK:
        case OP_ISNEK:
            if (d < 1 || d > p->nk ||
                !(isNum(p->k[d]) || isKind(p->k[d], O_STR)))
                readFail(r, "comparison constant is not a string or number");
            break;
        case OP_KGET:
            if (d <= p->nk && isKind(p->k[d], O_PRO)) readFail(r, "KGET of a proto");
            break;
        case OP_ISNEXT: {
            if (a < 3 || a >= p->framesize) readFail(r, "ISNEXT base");
            int64_t target = (int64_t)i + 1 + ((int32_t)d - 0x8000);
            if (target <= (int64_t)i || target >= (int64_t)p->ncode)
                readFail(r, "ISNEXT target");
            uint32_t t = p->code[target];
            if ((t & 0xFF) != OP_ITERC || ((t >> 8) & 0xFF) != a ||
                ((t >> 16) & 0xFF) > 3)
                readFail(r, "ISNEXT target is not ITERC");
            break;
        }
        case OP_FORI: {
            if (a + 3 >= p->framesize) readFail(r, "for base");
            int64_t target = (int64_t)i + 1 + ((int32_t)d - 0x8000);
            if (target < 1 || target > (int64_t)p->ncode) readFail(r, "FORI target");
            uint32_t t = p->code[target - 1];
            if ((t & 0xFF) != OP_FORL || ((t >> 8) & 0xFF) != a)
                readFail(r, "FORI/FORL pairing");
            break;
        }
        case OP_FORL: {
            if (a + 3 >= p->framesize) readFail(r, "for base");
            int64_t target = (int64_t)i + 1 + ((int32_t)d - 0x8000);
            if (target < 1 || target > (int64_t)p->ncode) readFail(r, "FORL target");
            uint32_t t = p->code[target - 1];
            if ((t & 0xFF) != OP_FORI || ((t >> 8) & 0xFF) != a)
                readFail(r, "FORL/FORI pairing");
            break;
        }
        case OP_ITERL: {
            if (a < 3 || a >= p->framesize) readFail(r, "ITERL base");
            int64_t target = (int64_t)i + 1 + ((int32_t)d - 0x8000);
            if (target < 0 || target >= (int64_t)p->ncode) readFail(r, "ITERL target");
            break;
        }
        case OP_ISLTK: case OP_ISGEK: case OP_ISLEK: case OP_ISGTK:
            // Number K verified by the mode; ordering comparisons may still
            // invoke metamethods at run time.
            break;
        default: break;
        }

        // Call sites get consecutive cfb indexes in the hint payload.
        if (oi->flags & LJ_OPF_CALL) {
            uint32_t ci = p->hint[i] & 0xFFFFFFu;
            if (ci >= p->ncallsites) readFail(r, "call-site index");
        }
    }

    if (!(opInfo[p->code[p->ncode - 1] & 0xFF].flags & LJ_OPF_TERM))
        readFail(r, "code does not end in a terminator");
}

// --- reading ---------------------------------------------------------------

static Proto *readProto(Reader *r, uint32_t parentFrames, uint32_t parentUps, int isRoot) {
    if (++r->depth > MAX_PROTO_DEPTH) readFail(r, "proto nesting too deep");

    uint8_t numparams = r8(r);
    uint8_t isvararg = r8(r);
    uint8_t framesize = r8(r);
    uint16_t nupvals = r16(r);
    uint16_t nk = r16(r);
    uint32_t ncode = r32(r);

    if (framesize > 250 || numparams > framesize) readFail(r, "bad frame size");
    if (isvararg > 1) readFail(r, "bad vararg flag");
    if (isRoot && nupvals != 0) readFail(r, "root proto has upvalues");
    if (ncode == 0 || ncode > MAX_IMAGE_CODE) readFail(r, "bad code length");

    Proto *p = gcAllocZeroed(sizeof(Proto), O_PRO);
    gcPushRoot(p);
    p->numparams = numparams;
    p->isvararg = isvararg;
    p->framesize = framesize;
    p->nupvals = nupvals;
    p->nk = nk;
    p->ncode = ncode;
    p->hot = G.hot ? G.hot : LJ_HOT_DEFAULT;

    if (nupvals) {
        p->uvdesc = malloc((size_t)nupvals * sizeof(int16_t));
        if (!p->uvdesc) readFail(r, "out of memory");
        for (uint32_t j = 0; j < nupvals; j++) {
            int16_t v = (int16_t)r16(r);
            p->uvdesc[j] = v;
            if (v >= 0) {
                if ((uint32_t)v >= parentFrames) readFail(r, "upvalue captures a bad slot");
            } else if ((uint32_t)(-v - 1) >= parentUps) {
                readFail(r, "upvalue references a bad parent upvalue");
            }
        }
    }

    p->k = calloc((size_t)nk + 1, sizeof(Value));
    if (!p->k) readFail(r, "out of memory");
    p->k[0] = NIL;   // K[0] is the implicit nil constant
    for (uint32_t i = 1; i <= nk; i++) {
        uint8_t tag = r8(r);
        switch (tag) {
        case 0: p->k[i] = NIL; break;
        case 1: p->k[i] = FALSE; break;
        case 2: p->k[i] = TRUE; break;
        case 3: {
            uint64_t bits = r32(r);
            bits |= (uint64_t)r32(r) << 32;
            double d;
            memcpy(&d, &bits, 8);
            p->k[i] = num(numCanonicalDouble(d));
            break;
        }
        case 4: {
            uint16_t idx = r16(r);
            const uint8_t *s;
            uint32_t len;
            poolStr(r, idx, &s, &len);
            p->k[i] = newStr((const char *)s, len);
            break;
        }
        case 5: {
            Proto *child = readProto(r, framesize, nupvals, 0);
            p->k[i] = obj(child);
            break;
        }
        default: readFail(r, "bad constant tag");
        }
    }

    p->code = malloc((size_t)ncode * sizeof(uint32_t));
    p->hint = calloc(ncode, sizeof(uint32_t));
    if (!p->code || !p->hint) readFail(r, "out of memory");
    for (uint32_t i = 0; i < ncode; i++) p->code[i] = r32(r);

    if (r->debug) {
        p->lines = calloc(ncode, sizeof(uint32_t));
        p->cols = calloc(ncode, sizeof(uint32_t));
        if (!p->lines || !p->cols) readFail(r, "out of memory");
        uint32_t at = 0;
        int32_t line = 0, col = 0;
        while (at < ncode) {
            uint32_t count = rvar(r);
            if (count == 0 || at + count > ncode) readFail(r, "bad debug run");
            line += unzig(rvar(r));
            col += unzig(rvar(r));
            for (uint32_t j = 0; j < count; j++) {
                p->lines[at + j] = (uint32_t)line;
                p->cols[at + j] = (uint32_t)col;
            }
            at += count;
        }
    }

    // Count call sites before verification assigns their hint payloads.
    uint32_t calls = 0;
    for (uint32_t i = 0; i < ncode; i++) {
        uint32_t op = p->code[i] & 0xFF;
        if (op < OP_COUNT && (opInfo[op].flags & LJ_OPF_CALL)) {
            p->hint[i] = calls++;
        }
    }
    p->ncallsites = calls;
    if (calls) {
        p->cfb = malloc((size_t)calls * sizeof(Value));
        if (!p->cfb) readFail(r, "out of memory");
        for (uint32_t i = 0; i < calls; i++) p->cfb[i] = NIL;
    }

    verifyProto(r, p);

    for (uint32_t i = 0; i < ncode; i++)
        if ((p->code[i] & 0xFF) == OP_FNEW) p->pflags |= PF_HASFNEW;

    gcPopRoot();
    r->depth--;
    return p;
}

Proto *readImage(const uint8_t *data, size_t size) {
    Reader r;
    memset(&r, 0, sizeof r);
    r.p = data;
    r.end = data + size;
    r.roots = gcRootDepth();
    if (size < 6 || memcmp(data, "ljb4", 4) != 0) readFail(&r, "not an ljb4 image");
    r.p += 4;
    uint8_t flags = r8(&r);
    if (flags & ~1u) readFail(&r, "bad image flags");
    r.debug = flags & 1;
    r.poolCount = r16(&r);
    r.pool = r.p;
    for (uint32_t i = 0; i < r.poolCount; i++) {
        uint16_t len = r16(&r);
        if (r.p + len > r.end) readFail(&r, "truncated string table");
        r.p += len;
    }
    r.poolEnd = r.p;
    Proto *root = readProto(&r, 0, 0, 1);
    if (r.p != r.end) readFail(&r, "trailing image bytes");
    return root;
}

// --- chunk names -----------------------------------------------------------

static void tagProtoRec(Proto *p, Str *name) {
    p->name = name;
    for (uint32_t i = 0; i <= p->nk; i++)
        if (isKind(p->k[i], O_PRO)) tagProtoRec((Proto *)asObj(p->k[i]), name);
}

void tagProto(Proto *p, const char *name) {
    Str *n = (Str *)asObj(str(name));
    tagProtoRec(p, n);
}

// --- source and the load natives ------------------------------------------

static int hasImageMagic(const Str *s) {
    return s->len >= 4 && !memcmp(s->data, "ljb4", 4);
}

static int looksLikeSource(const Str *s) {
    for (uint32_t i = 0; i < s->len; i++) {
        uint8_t b = (uint8_t)s->data[i];
        if (b != '\t' && b != '\n' && b != '\r' && (b < 0x20 || b > 0x7E))
            return 0;
    }
    return 1;
}

static Value compileSource(Value src, Value name, Value *err) {
    loadCompilerBundle();
    if (isNil(G.compilerFn)) { *err = str("not an lj bytecode chunk"); return NIL; }
    Value args[2] = { src, name }, out[2] = { NIL, NIL };
    call(G.compilerFn, args, 2, out, 2);
    if (!isKind(out[0], O_STR)) {
        *err = isNil(out[1]) ? str("compilation failed") : out[1];
        return NIL;
    }
    return out[0];
}

Value toBytecode(Value src, Value name, Value *err) {
    Str *s = (Str *)asObj(src);
    if (hasImageMagic(s)) return src;
    return compileSource(src, name, err);
}

static Proto *readImageSafe(Str *bytes, Value *err) {
    jmp_buf jb, *prev = G.errJmp;
    size_t base = gcRootDepth();
    G.errJmp = &jb;
    if (setjmp(jb)) {
        G.errJmp = prev;
        gcRootSetDepth(base);
        *err = G.errValue;
        return NULL;
    }
    Proto *proto = readImage((const uint8_t *)bytes->data, bytes->len);
    G.errJmp = prev;
    return proto;
}

static Closure *closureFromProto(Proto *proto, Value *err) {
    jmp_buf jb, *prev = G.errJmp;
    size_t base = gcRootDepth();
    gcPushRoot(proto);
    G.errJmp = &jb;
    if (setjmp(jb)) {
        G.errJmp = prev;
        gcRootSetDepth(base);
        *err = G.errValue;
        return NULL;
    }
    Closure *cl = newClosure(proto);
    tagProto(proto, "=(load)");
    gcPopRoot();
    G.errJmp = prev;
    return cl;
}

int nativeLoad(Value *args, int nargs, Value *ret) {
    checkStr(ARG(0), "load expects a string");
    Str *input = (Str *)asObj(ARG(0));
    Value err = NIL;
    Value bc = toBytecode(ARG(0), ARG(1), &err);
    if (isNil(bc)) { RET(0, NIL); RET(1, err); return 2; }

    size_t base = gcRootDepth();
    gcPushRoot(asObj(bc));
    Value imageErr = NIL;
    Proto *proto = readImageSafe((Str *)asObj(bc), &imageErr);
    if (!proto && hasImageMagic(input) && looksLikeSource(input)) {
        gcPopRoot();
        Value sourceErr = NIL;
        Value recompiled = compileSource(ARG(0), ARG(1), &sourceErr);
        if (!isNil(recompiled)) {
            bc = recompiled;
            gcPushRoot(asObj(bc));
            proto = readImageSafe((Str *)asObj(bc), &imageErr);
        }
    }
    if (!proto) {
        gcRootSetDepth(base);
        RET(0, NIL);
        RET(1, imageErr);
        return 2;
    }
    Closure *cl = closureFromProto(proto, &err);
    if (!cl) {
        gcRootSetDepth(base);
        RET(0, NIL);
        RET(1, err);
        return 2;
    }
    gcRootSetDepth(base);
    RET(0, obj(cl));
    return 1;
}

int nativeLoadBc(Value *args, int nargs, Value *ret) {
    checkStr(ARG(0), "loadbc expects a string");
    Value err = NIL;
    Value bc = toBytecode(ARG(0), ARG(1), &err);
    if (isNil(bc)) { RET(0, NIL); RET(1, err); return 2; }
    RET(0, bc);
    return 1;
}
