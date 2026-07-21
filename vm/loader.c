/*
 * loader.c — Binary bytecode loader.
 *
 * Reads the format written by binary.lua:
 *   Header: "LJ\x01\x00"
 *   Proto (recursive):
 *     u8 numParams, u8 flags, u16 numUpvalues,
 *     u32 opCount, u32 numConstants,
 *     upvalues[numUpvalues] as i16,
 *     constants[numConstants] (tagged),
 *     ops[opCount] as (u8 op, i16 a, i16 b, i16 c)
 */
#include "loader.h"
#include "alloc.h"
#include "string.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

/* --- Reader state --- */

typedef struct {
    const uint8_t *data;
    size_t         len;
    size_t         pos;
    const char    *err;
} Reader;

static inline bool reader_ok(Reader *r) {
    return r->err == NULL;
}

static inline bool reader_has(Reader *r, size_t n) {
    if (r->pos + n > r->len) {
        r->err = "unexpected end of bytecode";
        return false;
    }
    return true;
}

static uint8_t read_u8(Reader *r) {
    if (!reader_has(r, 1)) return 0;
    return r->data[r->pos++];
}

static uint16_t read_u16(Reader *r) {
    if (!reader_has(r, 2)) return 0;
    uint16_t v = (uint16_t)r->data[r->pos]
               | ((uint16_t)r->data[r->pos + 1] << 8);
    r->pos += 2;
    return v;
}

static int16_t read_i16(Reader *r) {
    uint16_t u = read_u16(r);
    return (int16_t)u;
}

static uint32_t read_u32(Reader *r) {
    if (!reader_has(r, 4)) return 0;
    uint32_t v = (uint32_t)r->data[r->pos]
               | ((uint32_t)r->data[r->pos + 1] << 8)
               | ((uint32_t)r->data[r->pos + 2] << 16)
               | ((uint32_t)r->data[r->pos + 3] << 24);
    r->pos += 4;
    return v;
}

static double read_f64(Reader *r) {
    if (!reader_has(r, 8)) return 0.0;
    double v;
    memcpy(&v, &r->data[r->pos], 8);
    r->pos += 8;
    return v;
}

/* --- Proto reading (recursive) --- */

static LjProto *read_proto(Reader *r);

static LjProto *read_proto(Reader *r) {
    if (!reader_ok(r)) return NULL;

    LjProto *proto = (LjProto *)lj_alloc(sizeof(LjProto));
    memset(proto, 0, sizeof(LjProto));

    proto->num_params = read_u8(r);
    uint8_t flags = read_u8(r);
    proto->has_vararg = (flags & 1) != 0;
    proto->num_upvalues = read_u16(r);
    proto->op_count = read_u32(r);
    proto->num_constants = read_u32(r);

    if (!reader_ok(r)) return NULL;

    /* Read upvalue descriptors */
    if (proto->num_upvalues > 0) {
        proto->upvalue_descs = (int16_t *)lj_alloc(proto->num_upvalues * sizeof(int16_t));
        for (uint16_t i = 0; i < proto->num_upvalues; i++) {
            proto->upvalue_descs[i] = read_i16(r);
            if (!reader_ok(r)) return NULL;
        }
    } else {
        proto->upvalue_descs = NULL;
    }

    /* Read constants */
    if (proto->num_constants > 0) {
        proto->constants = (LjValue *)lj_alloc(proto->num_constants * sizeof(LjValue));
        for (uint32_t i = 0; i < proto->num_constants; i++) {
            uint8_t tag = read_u8(r);
            if (!reader_ok(r)) return NULL;

            switch (tag) {
            case 0: /* nil */
                proto->constants[i] = lj_nil();
                break;
            case 1: { /* boolean */
                uint8_t val = read_u8(r);
                proto->constants[i] = lj_bool(val != 0);
                break;
            }
            case 2: { /* number */
                double val = read_f64(r);
                proto->constants[i] = lj_number(val);
                break;
            }
            case 3: { /* string */
                uint32_t slen = read_u32(r);
                if (!reader_has(r, slen)) return NULL;
                LjString *s = lj_str_intern((const char *)&r->data[r->pos], slen);
                r->pos += slen;
                proto->constants[i] = lj_string(s);
                break;
            }
            case 4: { /* sub-proto */
                LjProto *sub = read_proto(r);
                if (!sub) return NULL;
                /* Store proto pointer as a tagged value.
                 * We use TAG_CLS with the proto pointer (not a real closure yet).
                 * The VM's OP_CLOSURE knows to extract this. */
                proto->constants[i] = TAG_CLS | ((uint64_t)(uintptr_t)sub & PTR_MASK);
                break;
            }
            default:
                r->err = "unknown constant tag";
                return NULL;
            }
        }
    } else {
        proto->constants = NULL;
    }

    /* Read instructions */
    if (proto->op_count > 0) {
        proto->ops = (LjInstruction *)lj_alloc(proto->op_count * sizeof(LjInstruction));
        for (uint32_t i = 0; i < proto->op_count; i++) {
            proto->ops[i].op = read_u8(r);
            proto->ops[i].a = read_i16(r);
            proto->ops[i].b = read_i16(r);
            proto->ops[i].c = read_i16(r);
            if (!reader_ok(r)) return NULL;
        }
    } else {
        proto->ops = NULL;
    }

    return proto;
}

/* --- Public API --- */

LjProto *lj_load(const uint8_t *data, size_t len, const char **err) {
    Reader r = { .data = data, .len = len, .pos = 0, .err = NULL };

    /* Verify magic header */
    if (len < 4) {
        if (err) *err = "bytecode too short";
        return NULL;
    }
    if (data[0] != 'L' || data[1] != 'J' || data[2] != 0x01 || data[3] != 0x00) {
        if (err) *err = "invalid bytecode magic";
        return NULL;
    }
    r.pos = 4;

    LjProto *proto = read_proto(&r);
    if (!proto || r.err) {
        if (err) *err = r.err ? r.err : "failed to load proto";
        return NULL;
    }

    if (err) *err = NULL;
    return proto;
}

LjProto *lj_load_file(const char *path, const char **err) {
    FILE *f = fopen(path, "rb");
    if (!f) {
        if (err) *err = "cannot open file";
        return NULL;
    }

    fseek(f, 0, SEEK_END);
    long size = ftell(f);
    fseek(f, 0, SEEK_SET);

    if (size <= 0) {
        fclose(f);
        if (err) *err = "empty file";
        return NULL;
    }

    uint8_t *buf = (uint8_t *)lj_alloc((size_t)size);
    size_t read = fread(buf, 1, (size_t)size, f);
    fclose(f);

    if (read != (size_t)size) {
        if (err) *err = "read error";
        return NULL;
    }

    return lj_load(buf, (size_t)size, err);
}
