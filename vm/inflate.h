#ifndef LJ_INFLATE_H
#define LJ_INFLATE_H

#include <stddef.h>
#include <stdint.h>

// Decodes a raw DEFLATE stream (RFC 1951) into freshly malloc'd memory.
//
// The embedded images are compressed because they are most of the binary and
// the format is highly redundant; the build does the compressing (see
// writeImage in src/init.lua), so this side only has to read.
//
// `src` is a little-endian u32 uncompressed length followed by the deflate
// stream, with no zlib or gzip wrapper. The length is stored rather than
// discovered so the output is one exact allocation.
//
// Returns the buffer and stores its length in *outLen, or NULL if the stream
// is truncated, malformed, or does not produce exactly the stated length.
uint8_t *inflate(const uint8_t *src, size_t srcLen, size_t *outLen);

#endif
