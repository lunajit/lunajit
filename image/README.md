# Compressed bytecode images

`luajit pack.lua in.bc out.img` packs a stripped bytecode dump. `lj_unpack()`
in `src/compile/unpack.c` unpacks it; the format is described there. The caller stores the
size of the dump and supplies 65536 bytes of work memory (aligned to 2). The
model in `pack.lua` and `src/compile/unpack.c` must stay identical. `fuzz.c` is the safety test.

## Alternatives

Bytes for compiler.bc (45772) + cparse.bc (25472). Decoder: `-Os`, .text and
.rodata, x86-64, gcc / clang. Time: compiler.bc, gcc / clang, shortest run, on a
machine busy with other jobs.

| | Packed | Decoder | Total | Time, ms |
| --- | --- | --- | --- | --- |
| a. LZMA, lc=lp=pb=0 (packed by xz) | 20592 + 11413 = 32005 | 1627 / 1789 | 33632 / 33794 | 1.8 / 1.6 |
| b. LZ with layout contexts | 19057 + 10790 = 29847, cost model only | not built | | |
| c. Mixing of 3 predictions, layout contexts, prototype | 17251 + 9684 = 26935 | 1788 / 2052 | 28723 / 28987 | 9.0 / 7.6 |
| **Chosen**: sum of 3 weights, guessed byte first | 15531 + 8881 = 24412 | 1468 / 1563 | 25880 / 25975 | 3.3 / 2.9 |

The chosen one is a variant of c with the contexts of b. wasm32, clang `-Os`: 1709
bytes of code and 44 of tables.

- One stream for both files saved about 440 bytes in an earlier version of the
  model, but then both have to be unpacked at the first use of either.
- Check against overfitting: the 542 files of the compiler corpus take 1140264
  bytes, with xz (raw, lc=lp=pb=0) 1374240. All unpack to the same bytes.
- Safety, ASan and UBSan: 1.2 million mutated or random images without a report;
  all 8881 truncations of the cparse image return an error.

## Open points

- The limit of 3 ms is not confirmed for gcc. It takes 287 cycles per byte, which
  is 2.9 ms at 4.6 GHz, but 3.3 ms and more were measured on the busy machine.
  Measure again on an idle one. The limit for cparse.bc (2 ms) has the same doubt.
- The gain from reordering constants or prototypes was not measured.
- Alternative b has no decoder. Its size comes from a simple parser, so a better
  one could be a little smaller.
- Not run on a big-endian machine. The contexts were tuned on these two files:
  tune again if they change much.
