/*
** Decoder for compressed bytecode images. See next/image/pack.lua.
** Copyright (C) 2005-2026 Mike Pall. See Copyright Notice in luajit.h
**
** An image is a stripped LuaJIT bytecode dump, coded byte by byte with an
** adaptive binary range coder. The size of the dump is known to the caller.
**
**   image = byte 5 of the dump (its flags), then the range coder data
**
** Every byte is first guessed, and one binary decision tells if the guess is
** right. If not, the byte follows with 8 decisions, highest bit first (7 for an
** opcode). The guess is one of these:
**   - if the last 3 bytes or more were as after an earlier occurrence of the
**     same 2 bytes: the next byte from there
**   - otherwise the sum of a base and the difference to the base that was right
**     the last time in the same context. The base is, for the operand
**       A: the A of the previous instruction
**       C (low byte of D), if it is the index of a constant or upvalue: the
**         lowest index not used yet in this prototype. This one is also
**         subtracted from the byte before it is coded.
**       C, if not: the A of the same instruction
**     and 0 for all other bytes.
**
** The probability of a decision is the logistic function of the sum of three
** weights. Each is picked by the hash of a context, and moves by the error of
** the prediction, faster while it is new. A context is the kind of the byte and
** up to two of the bytes before. The kinds come from a rough parse of the dump.
**
** Any input is safe: at most outlen bytes are written, missing input reads as
** zeros, table indexes are masked, and all other offsets are behind the current
** byte. Nothing depends on the byte order or on the size of a pointer.
*/

#define lj_unpack_c
#define LUA_CORE

#include "lj_unpack.h"

/* Work memory: LJ_UNPACK_WORK bytes, aligned to 2 bytes. */
typedef struct UnpackWork {
  uint16_t weight[3][8192];	/* 13 bits, 1/256 units, and a 3 bit age. */
  uint16_t prob[2048];		/* Logistic function, 1/64 units, from -16. */
  uint16_t pos[2048];		/* Position behind 2 bytes, by their hash. */
  uint8_t last[8192];		/* Last difference to the base, by context. */
} UnpackWork;

/* Range decoder. */
typedef struct UnpackCoder {
  UnpackWork *w;
  const uint8_t *in;
  uint32_t at, inlen;		/* Read position, may go past inlen. */
  uint32_t range, code;
  uint32_t h[4];		/* Hashes of the contexts. */
} UnpackCoder;

/* Kind of a byte. */
enum { UP_OP, UP_A, UP_C, UP_B, UP_UPVAL, UP_CONST, UP_HEAD };

/* Contexts by kind: distances of two bytes, 0 for none. The 4th is for last. */
static const uint8_t unpack_ctx[7*4] = {
  0x00,0x44,0x18,0x14,  /* OP */
  0x00,0x88,0x01,0x51,  /* A */
  0x62,0x22,0x00,0x20,  /* C */
  0x00,0x22,0x30,0x33,  /* B */
  0x00,0x20,0x00,0x10,  /* UPVAL */
  0x02,0x00,0x01,0x12,  /* CONST */
  0x10,0x00,0x00,0x00,  /* HEAD */
};

/* What C of opcodes 0-63 is: 1 GC constant, 2 number, 3 upvalue, 0 other. */
static const uint8_t unpack_opclass[16] = {
  0x00,0x50,0x0a,0x00,0x00,0xa0,0xaa,0xaa,0x00,0x40,0x21,0x4c,0x42,0x54,0x04,0x04
};

#define UP_K1	0x9e3779b1u
#define UP_K2	0x2f0b4c47u
#define UP_K3	0x62ce9675u

/* Move a weight by the error, faster while it is new. */
static void unpack_adapt(uint16_t *s, uint32_t err)
{
  uint32_t age = (*s & 7)*2 + 1;  /* Goes 0, 1, 3, 7. */
  *s = (uint16_t)((*s + ((err * (24-age) >> 6) & ~7u)) | age);
}

/* Decode one binary decision. */
static uint32_t unpack_decide(UnpackCoder *d, uint32_t add)
{
  uint16_t *s0 = &d->w->weight[0][(d->h[0]+add)>>19];
  uint16_t *s1 = &d->w->weight[1][(d->h[1]+add)>>19];
  uint16_t *s2 = &d->w->weight[2][(d->h[2]+add)>>19];
  uint32_t err = d->w->prob[(((uint32_t)*s0 + *s1 + *s2 + 0x8000) >> 5) & 2047];
  uint32_t range = d->range, code = d->code, bound, one;
  while (range < 0x800000u) {  /* Can take 2 steps. */
    range <<= 8;
    code <<= 8;
    if (d->at < d->inlen) code |= d->in[d->at];
    d->at++;
  }
  bound = (range>>12) * err;
  code -= bound;
  range -= bound;
  one = 0u - (code>>31);  /* All ones for a 1. */
  code += bound & one;
  range += (bound-range) & one;
  err = (one & 4096) - err;
  unpack_adapt(s0, err);
  unpack_adapt(s1, err);
  unpack_adapt(s2, err);
  d->range = range;
  d->code = code;
  return one & 1;
}

/* Unpack an image of inlen bytes to exactly outlen bytes. Returns 0 if ok. */
int lj_unpack(uint8_t *out, uint32_t outlen, const uint8_t *in, uint32_t inlen,
	      void *work)
{
  UnpackCoder d;
  UnpackWork *w = (UnpackWork *)work;
  const uint8_t *from = out;  /* Continues the earlier occurrence, if run. */
  uint32_t run = 0;  /* Number of right bytes from there plus 1. */
  uint32_t kind = UP_HEAD, step = 0, val = 0, shift = 0;  /* Header field. */
  uint32_t field[8];  /* The ones that count something are counted down. */
  uint32_t i, j;
  uint8_t next[4];  /* Lowest unused index by class. */

  if (outlen < 5 || inlen < 1) return 1;
  for (i = 0; i < sizeof(UnpackWork)/2; i++) ((uint16_t *)w)[i] = 0;
  for (i = 0, j = 0x80000000u; i < 1024; i++) {
    uint32_t p = j >> 20;
    w->prob[1024+i] = (uint16_t)p;
    w->prob[1024-i] = (uint16_t)(4096-p);
    j += ((j>>16) * ((0u-j)>>16)) >> 6;
  }
  memcpy(out, "\033LJ\2", 4);
  out[4] = in[0];
  d.w = w;
  d.in = in;
  d.at = 1;
  d.inlen = inlen;
  d.code = 0;
  d.range = 1;  /* The first decision reads 3 bytes. */

  for (i = 5; i < outlen; i++) {
    uint8_t *o = out+i;
    const uint8_t *ctx = &unpack_ctx[kind*4];
    uint32_t c, h0, src, cls = 0, base = 0;
    uint16_t *pos;
    uint8_t *last;

    *o = 0;  /* For distance 0. */
    for (j = 0; j < 4; j++)
      d.h[j] = ((kind*8+step)<<16 | (uint32_t)*(o-(ctx[j]>>4))<<8 |
		*(o-(ctx[j]&15))) * UP_K1;
    last = &w->last[d.h[3]>>19];
    if (kind == UP_A) base = *(o-4);
    if (kind == UP_C) {
      uint32_t op = *(o-2);
      if (op < 64) cls = unpack_opclass[op>>2] >> (op&3)*2 & 3;
      base = cls ? next[cls] : *(o-1);
    }
    c = base + *last;
    src = cls;
    if (run >= 3) { c = *from; src = run; }
    c &= 255;
    h0 = d.h[0];
    d.h[0] = (src*8+kind) * UP_K2;
    if (!unpack_decide(&d, c*UP_K3)) {
      d.h[0] = h0;
      c = kind == UP_OP ? 2 : 1;
      do c = c*2 + unpack_decide(&d, c<<19); while (c < 256);
      if (cls) c += base;
      c &= 255;
    }
    *o = (uint8_t)c;
    *last = (uint8_t)(c-base);

    if (*from != c) run = 0;
    if (run) { from++; if (run < 4) run++; }
    pos = &w->pos[((uint32_t)*(o-1)<<8 | c)*UP_K1 >> 21];
    if (!run && *pos) { from = out + *pos; run = 1; }
    *pos = (uint16_t)(i+1);

    if (step && !--field[0]) {  /* End of the prototype. */
      step = 0;
      kind = UP_HEAD;
    } else if (kind == UP_HEAD) {  /* Its size, 4 bytes, 3 counts. */
      val += (c&127) << (shift&31);
      shift += 7;
      if (c < 128 || step-1 < 4) {
	field[step++] = val;
	if (step == 1) for (j = 0; j < 4; j++) next[j] = 0;
	if (step == 8) { kind = UP_OP; field[4] *= 2; }
	val = shift = 0;
      }
    } else {
      if (cls && c >= next[cls]) next[cls] = (uint8_t)(c+1);
      if (kind <= UP_B && ++kind > UP_B && --field[7]) kind = UP_OP;
      if (kind == UP_UPVAL && !field[4]--) kind = UP_CONST;
    }
  }
  return d.at != inlen+1;  /* The encoder omits a 0. */
}
