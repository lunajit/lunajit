// inflate — a raw DEFLATE decoder (RFC 1951), used once per compressed
// embedded image when that bundle is loaded.  See inflate.h for the input
// layout.  The stdlib and compiler are raw in the default build; the JIT is
// inflated lazily on first hot use or jit.compile.
//
// This is the reference design, not a fast one: codes are read one bit at a
// time and the Huffman tables are walked by length counts.  That is a few
// hundred microseconds per large image, and the alternative (first-level
// lookup tables) is several times the code for a startup cost nobody can
// measure.

#include <stdlib.h>
#include <string.h>

#include "inflate.h"

#define MAX_BITS 15
#define MAX_SYMS 288
// Codes this length or shorter are answered by one table lookup.  9 covers
// the short codes that deflate gives the common symbols; longer ones fall
// back to the bit-at-a-time walk, which is always correct.
#define FAST_BITS 9
#define FAST_SIZE (1 << FAST_BITS)

typedef struct {
    const uint8_t *in, *inEnd;
    uint32_t buf;
    int have;
} Bits;

// A canonical Huffman code: how many codes of each length, the symbols in code
// order, and a lookup table for the short ones.  A fast entry packs the code
// length above the symbol, so 0 (an impossible length) marks a code too long
// for the table.
typedef struct {
    int16_t count[MAX_BITS + 1];
    int16_t symbol[MAX_SYMS];
    uint16_t fast[FAST_SIZE];
} Huff;

// Tops the bit buffer up to more than the longest code (15 bits) in one
// branch.  `have <= 24` keeps `have + 8` inside the 32-bit buffer, so no shift
// is ever undefined, and a symbol decode then needs no further refill.
static inline void refill(Bits *b) {
    while (b->have <= 24 && b->in < b->inEnd) {
        b->buf |= (uint32_t)*b->in++ << b->have;
        b->have += 8;
    }
}

static inline int bits(Bits *b, int need) {
    if (b->have < need) {
        while (b->have < need) {
            if (b->in >= b->inEnd) return -1;
            b->buf |= (uint32_t)*b->in++ << b->have;
            b->have += 8;
        }
    }
    int v = (int)(b->buf & ((1u << need) - 1));
    b->buf >>= need;
    b->have -= need;
    return v;
}

// Table entries are indexed by the next FAST_BITS bits read least-significant
// first, so a canonical code -- which is assigned most-significant first --
// has to be bit-reversed to find every slot it covers.
static uint16_t reverseBits(uint16_t v, int n) {
    uint16_t r = 0;
    for (int i = 0; i < n; i++) { r = (uint16_t)((r << 1) | (v & 1)); v >>= 1; }
    return r;
}

// Reads one symbol, by table when the code is short enough and by walking the
// code lengths when it is not.
static inline int huffDecode(Bits *b, const Huff *h) {
    refill(b);
    if (b->have >= FAST_BITS) {
        uint16_t e = h->fast[b->buf & (FAST_SIZE - 1)];
        if (e) {
            int len = e >> 12;
            b->buf >>= len;
            b->have -= len;
            return e & 0xFFF;
        }
    }

    // `code` accumulates bits from the top down; at each length, a code that
    // has fallen below `first` is in the range that length covers.
    int code = 0, first = 0, index = 0;
    for (int len = 1; len <= MAX_BITS; len++) {
        int bit = bits(b, 1);
        if (bit < 0) return -1;
        code |= bit;
        int count = h->count[len];
        if (code - count < first) return h->symbol[index + code - first];
        index += count;
        first += count;
        first <<= 1;
        code <<= 1;
    }
    return -1;
}

// Builds a decode table.  Returns 0 when it can decode, -1 when the code
// lengths cannot describe a prefix code at all.
//
// A code does not have to use every codeword, and two legal cases of that are
// routine here.  The fixed distance alphabet is 30 codes of length five, so
// two of the 32 codewords are unused -- and gzip ends an image with a
// fixed-Huffman block whenever that comes out shorter than a dynamic one, so
// rejecting unused codewords rejects valid input.  A block with no matches
// gives its distance alphabet one code of length zero, which is the same
// shape.  zlib accepts both (it never validates the fixed distance table).
//
// Which block shapes an image compresses into depends on the bytecode being
// compressed rather than on anything to do with compression, so this has to
// hold for any image: a valid stream must never be refused.
//
// Accepting an unused codeword cannot invent a symbol.  huffDecode looks a
// codeword up, finds no entry, and runs off the end of the length walk
// returning -1 -- which fails the block, exactly as a corrupt stream should.
static int huffBuild(Huff *h, const int16_t *lengths, int n) {
    for (int len = 0; len <= MAX_BITS; len++) h->count[len] = 0;
    for (int sym = 0; sym < n; sym++) {
        if (lengths[sym] < 0 || lengths[sym] > MAX_BITS) return -1;
        h->count[lengths[sym]]++;
    }
    int left = 1;
    for (int len = 1; len <= MAX_BITS; len++) {
        left <<= 1;
        left -= h->count[len];
        if (left < 0) return -1;    // over-subscribed: not a prefix code
    }
    int16_t offs[MAX_BITS + 1];
    offs[1] = 0;
    for (int len = 1; len < MAX_BITS; len++) offs[len + 1] = (int16_t)(offs[len] + h->count[len]);
    for (int sym = 0; sym < n; sym++)
        if (lengths[sym]) h->symbol[offs[lengths[sym]]++] = (int16_t)sym;

    // Fill the short-code table from the canonical codes just assigned.  A
    // code of length `len` covers every table slot whose low `len` bits are it.
    memset(h->fast, 0, sizeof(h->fast));
    int code = 0, index = 0;
    for (int len = 1; len <= MAX_BITS; len++) {
        if (len <= FAST_BITS) {
            for (int i = 0; i < h->count[len]; i++) {
                int sym = h->symbol[index + i];
                uint16_t entry = (uint16_t)((len << 12) | sym);
                for (int j = reverseBits((uint16_t)(code + i), len); j < FAST_SIZE; j += (1 << len))
                    h->fast[j] = entry;
            }
        }
        index += h->count[len];
        code = (code + h->count[len]) << 1;
    }
    return 0;
}

static const int16_t LEN_BASE[29] = {
    3, 4, 5, 6, 7, 8, 9, 10, 11, 13, 15, 17, 19, 23, 27, 31, 35, 43, 51, 59,
    67, 83, 99, 115, 131, 163, 195, 227, 258};
static const int16_t LEN_EXTRA[29] = {
    0, 0, 0, 0, 0, 0, 0, 0, 1, 1, 1, 1, 2, 2, 2, 2, 3, 3, 3, 3, 4, 4, 4, 4, 5, 5, 5, 5, 0};
static const int16_t DIST_BASE[30] = {
    1, 2, 3, 4, 5, 7, 9, 13, 17, 25, 33, 49, 65, 97, 129, 193, 257, 385, 513, 769,
    1025, 1537, 2049, 3073, 4097, 6145, 8193, 12289, 16385, 24577};
static const int16_t DIST_EXTRA[30] = {
    0, 0, 0, 0, 1, 1, 2, 2, 3, 3, 4, 4, 5, 5, 6, 6, 7, 7, 8, 8, 9, 9, 10, 10, 11, 11, 12, 12, 13, 13};

// Decodes one block's symbol stream into out[*at], stopping when the
// end-of-block symbol (256) appears or the output fills.
static int decodeBlock(Bits *b, uint8_t *out, size_t want, size_t *at, const Huff *lit, const Huff *dist) {
    for (;;) {
        int sym = huffDecode(b, lit);
        if (sym < 0) return -1;
        if (sym < 256) {
            if (*at >= want) return -1;
            out[(*at)++] = (uint8_t)sym;
        } else if (sym == 256) {
            return 0;
        } else {
            sym -= 257;
            if (sym >= 29) return -1;
            int extra = bits(b, LEN_EXTRA[sym]);
            if (extra < 0) return -1;
            size_t len = (size_t)(LEN_BASE[sym] + extra);

            int dsym = huffDecode(b, dist);
            if (dsym < 0 || dsym >= 30) return -1;
            extra = bits(b, DIST_EXTRA[dsym]);
            if (extra < 0) return -1;
            size_t back = (size_t)(DIST_BASE[dsym] + extra);
            if (back > *at) return -1;          // before the start of the output
            if (len > want - *at) return -1;    // past the stated length
            // A match may overlap its own output, so the copy is done in
            // chunks of `back`: at that size the source range of each step
            // ends where the destination begins, which makes every step a
            // plain non-overlapping memcpy.  A distance of one is a byte
            // repeated, and a match no longer than its distance is one copy.
            // Most of an image's bytes arrive this way, so a byte-at-a-time
            // loop here was the decoder's second-largest cost.
            const uint8_t *from = out + *at - back;
            uint8_t *dst = out + *at;
            *at += len;
            if (back >= len) {
                memcpy(dst, from, len);
            } else if (back == 1) {
                memset(dst, *from, len);
            } else {
                size_t i = 0;
                while (i < len) {
                    size_t n = len - i < back ? len - i : back;
                    memcpy(dst + i, from + i, n);
                    i += n;
                }
            }
        }
    }
}

// The fixed alphabets never change, so their decode tables are built once for
// the life of the process rather than once per fixed block.
static Huff fixedLit, fixedDist;
static int fixedReady;

static int buildFixed(void) {
    if (fixedReady) return 0;
    int16_t lengths[288];
    for (int i = 0; i < 144; i++) lengths[i] = 8;
    for (int i = 144; i < 256; i++) lengths[i] = 9;
    for (int i = 256; i < 280; i++) lengths[i] = 7;
    for (int i = 280; i < 288; i++) lengths[i] = 8;
    if (huffBuild(&fixedLit, lengths, 288) != 0) return -1;

    int16_t dlengths[30];
    for (int i = 0; i < 30; i++) dlengths[i] = 5;
    if (huffBuild(&fixedDist, dlengths, 30) != 0) return -1;
    fixedReady = 1;
    return 0;
}

static int fixedBlock(Bits *b, uint8_t *out, size_t want, size_t *at) {
    if (buildFixed() != 0) return -1;
    return decodeBlock(b, out, want, at, &fixedLit, &fixedDist);
}

static int dynamicBlock(Bits *b, uint8_t *out, size_t want, size_t *at) {
    static const int16_t ORDER[19] = {
        16, 17, 18, 0, 8, 7, 9, 6, 10, 5, 11, 4, 12, 3, 13, 2, 14, 1, 15};

    int hlit = bits(b, 5);
    int hdist = bits(b, 5);
    int hclen = bits(b, 4);
    if (hlit < 0 || hdist < 0 || hclen < 0) return -1;
    hlit += 257;
    hdist += 1;
    hclen += 4;
    if (hlit > 286 || hdist > 30) return -1;

    int16_t clen[19];
    memset(clen, 0, sizeof(clen));
    for (int i = 0; i < hclen; i++) {
        int v = bits(b, 3);
        if (v < 0) return -1;
        clen[ORDER[i]] = (int16_t)v;
    }
    Huff codeLen;
    if (huffBuild(&codeLen, clen, 19) != 0) return -1;

    // The literal/length and distance code lengths share one repeat-coded
    // stream, so they are read into one array and split afterwards.
    int16_t lengths[286 + 30];
    int n = 0;
    while (n < hlit + hdist) {
        int sym = huffDecode(b, &codeLen);
        if (sym < 0) return -1;
        if (sym < 16) {
            lengths[n++] = (int16_t)sym;
        } else {
            int16_t value = 0;
            int repeat;
            if (sym == 16) {
                if (n == 0) return -1;      // nothing to repeat
                value = lengths[n - 1];
                repeat = bits(b, 2);
                if (repeat < 0) return -1;
                repeat += 3;
            } else if (sym == 17) {
                repeat = bits(b, 3);
                if (repeat < 0) return -1;
                repeat += 3;
            } else {
                repeat = bits(b, 7);
                if (repeat < 0) return -1;
                repeat += 11;
            }
            if (n + repeat > hlit + hdist) return -1;
            while (repeat-- > 0) lengths[n++] = value;
        }
    }
    if (lengths[256] == 0) return -1;   // no end-of-block code

    Huff lit, dist;
    if (huffBuild(&lit, lengths, hlit) != 0) return -1;
    if (huffBuild(&dist, lengths + hlit, hdist) != 0) return -1;
    return decodeBlock(b, out, want, at, &lit, &dist);
}

static int storedBlock(Bits *b, uint8_t *out, size_t want, size_t *at) {
    b->buf >>= b->have & 7;             // stored blocks start on a byte boundary
    b->have -= b->have & 7;
    int len = bits(b, 16);
    int nlen = bits(b, 16);
    if (len < 0 || nlen < 0) return -1;
    if ((len ^ 0xFFFF) != nlen) return -1;
    if ((size_t)len > want - *at) return -1;
    // Any whole bytes left in the bit buffer precede the stored data; at most
    // three can remain after the length pair.  The rest is a straight copy.
    size_t left = (size_t)len;
    while (left && b->have >= 8) {
        out[(*at)++] = (uint8_t)b->buf;
        b->buf >>= 8;
        b->have -= 8;
        left--;
    }
    if (left > (size_t)(b->inEnd - b->in)) return -1;
    memcpy(out + *at, b->in, left);
    b->in += left;
    *at += left;
    return 0;
}

uint8_t *inflate(const uint8_t *src, size_t srcLen, size_t *outLen) {
    if (srcLen < 4) return NULL;
    size_t want = (size_t)src[0] | ((size_t)src[1] << 8) | ((size_t)src[2] << 16)
                  | ((size_t)src[3] << 24);

    // One byte of slack so a zero-length image still gets a valid pointer that
    // free() accepts without a special case.
    uint8_t *out = malloc(want + 1);
    if (!out) return NULL;

    Bits b = {src + 4, src + srcLen, 0, 0};
    size_t at = 0;
    int last;
    do {
        last = bits(&b, 1);
        if (last < 0) goto bad;
        int type = bits(&b, 2);
        if (type < 0) goto bad;
        int err;
        if (type == 0) err = storedBlock(&b, out, want, &at);
        else if (type == 1) err = fixedBlock(&b, out, want, &at);
        else if (type == 2) err = dynamicBlock(&b, out, want, &at);
        else goto bad;
        if (err != 0) goto bad;
    } while (!last);

    // A short or long result means the stream and the stored length disagree,
    // and the caller would read past the end of the buffer.
    if (at != want) goto bad;
    *outLen = want;
    return out;

bad:
    free(out);
    return NULL;
}
