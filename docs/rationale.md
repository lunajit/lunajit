# lj — Rationale

This document tells you the goal of lj and the rules for its design.
Read this document before you change the code.
This document is for persons and for language models that have no other context.

## The goal

lj is a new implementation of LuaJIT.
The goal is a system that is safe, simple, modern, and easy to maintain.
Users must be able to read the code and send changes.
LuaJIT is fast, but its code is large and hard to change.
lj gets the same result with a different structure: write almost all of the system in Lua.

## The structure

The system has three layers:

1. **The VM, in C.** This is the bottom layer. It is only a bytecode
   interpreter. Keep it as small as possible.
2. **The toolchain, in Lua.** The compiler (source to bytecode), the future
   JIT compiler, and most of the standard library are Lua code.
3. **The FFI, in C.** It calls C functions from Lua. It must stay in C
   because Lua code runs under the garbage collector. Foreign calls need
   memory that the collector does not move or free. A "no-GC" mode could
   make a Lua FFI possible, but this is not planned.

When you add a feature, ask this question first: can Lua do this?
If the answer is yes, write it in Lua.
Add C code only when Lua cannot do the work.

## The size budget

An executable that embeds lj should be smaller than one that embeds LuaJIT
(588 KB on this machine). The whole `lj` binary was 518,768 bytes and is now
147,152, against 588,016 for LuaJIT — 4.0x. Here is what it is made of, so the
next change that moves it can be judged against something:

| part | bytes |
|---|---|
| `.rodata`, of which the three embedded images | 82,178 (71,938) |
| `.text` (all the C, including vm/inflate.c) | 43,182 |
| dynamic linking, notes, section headers, alignment | ~23,000 |

Two things dominate, and neither is the C code.

**The embedded images are the payload.** `stdlib` 14,694, `compiler` 27,121,
`jit` 30,123 — all compressed. Every byte of that is Lua source compiled to
bytecode at build time, so anything written in Lua costs image bytes,
including the JIT compiler itself, which is the largest single item. This is
the tension to keep in mind when choosing where a feature goes: the rule above
says to write new things in Lua, and each one enlarges the payload.

**Most of what is left of the opcode stream is the calling convention.** `MOVE`
was 18% of all instructions and is now 13.3%, and the reduction is worth
knowing about because it says where the rest is:

- `MOVE Rx, Rx` — a copy onto the register it already came from — was 1,149
  instructions, and `Proto:move` now drops it. It came from `emitCallOn`
  computing a method's receiver into a scratch and then moving it to the
  argument slot the scratch already occupied.
- The unary operators, table-constructor values, and `if`/`while`/`repeat`
  conditions used to copy a local into a fresh register for one instruction to
  read; `operandValue` reads the local where it lives instead. 622 fewer.
- **The rest is not waste.** `local r = add(x, y)` compiles to three `MOVE`s
  and a `CALL` because a call needs its callee and arguments in consecutive
  registers starting at the call's base, and the base is the result's
  register, which is above every live local. PUC Lua 5.4 emits the identical
  three `MOVE`s for the same source. Making the allocator "smarter" here means
  either liveness analysis to prove the callee and arguments are dead, or
  changing the calling convention — not a better heuristic.
- The one opcode that would help is Lua 5.4's `SELF`, which sets the receiver
  argument *and* fetches the method in one instruction where lj needs `MOVE`
  plus `GETFIELD`. Measured: 642 of lj's 28,305 instructions are that pair,
  so it is worth 2.3% of the opcode stream and one interpreter case.

**Debug info used to be 59% of the images.** The format wrote a fixed
`u32 line, u32 col` pair per op, 8 bytes for data the compiler produces one
position per *statement*; 238,216 of the 401,699 image bytes were that pair.
Encoding it as runs — one per stretch of ops sharing a position, each a count
and the position as a zigzag LEB128 delta from the previous run's — costs
16,778 and is the single largest size change in the project's history. It is
lossless: a round trip over every Lua file here (46 files, 1,569 protos,
53,907 ops) reproduces every position exactly, and tracebacks still print
`file:line:col`.

**The images are compressed, and that is worth more than any format change.**
Raw DEFLATE takes them to 40% of their size, 180,261 -> 72,980. The encoder is
`gzip -9 -n` run at build time (see `writeImage` in src/init.lua): the 10-byte
gzip header and 8-byte trailer are stripped, so what is linked in is a bare
DEFLATE stream with the uncompressed length prefixed, and `vm/inflate.c`
decodes it at startup.

This reorders every other size idea, and the numbers should be kept in mind
before proposing one. Reshaping the bytecode — dropping the operand fields an
op does not use, packing small registers as nibbles — takes the opcode stream
from 119,508 bytes to 85,710, which is 19% of the images and **4% of the
compressed images**. Compression already harvests that redundancy, because the
unused operand bytes are mostly zeros. Measured, not assumed:

| | raw images | zlib |
|---|---|---|
| today's encoding | 180,261 | 73,702 |
| operand-trimmed, nibble-packed | 146,883 | 70,999 (96%) |

**Compression costs startup time, and that is the trade.** The first version of
the decoder walked Huffman codes a bit at a time and cost 2.4 ms on its own; a
9-bit lookup table for the short codes halved it. A process that starts once and
runs for a while does not care; a small tool invoked in a loop does.

Startup is now measured rather than estimated. `LJ_STARTUP=1` prints every
phase, and a fair comparison needs the process floor subtracted: measured with
a C `fork`/`exec`/`wait` harness, `/bin/true` costs 396 us on this machine, so
that is the part no interpreter can avoid.

| | binary | bytecode input | source input |
|---|---|---|---|
| `/bin/true` (floor) | — | 396 us | 396 us |
| luajit | — | 584 us | 584 us |
| lj, images compressed | 200 KB | 863 us | 1571 us |
| lj, stdlib raw (`LJ_EMBED_RAW=stdlib`) | 221 KB | **665 us** | 1394 us |
| lj, all raw (`LJ_EMBED_RAW=all`) | 307 KB | 673 us | **1029 us** |

**Loading a bundle on first use was worth 1.6 ms, and it is what the previous
version of this file suggested.** The `jit` image is 828 us of inflate and run
and is not needed until something is first hot; the compiler image is 668 us and
is not needed at all when the input is already bytecode — which is what an
embedding program has. Both now load on demand (`loadJitBundle`,
`loadCompilerBundle` in vm/vm.c): the hot counter pulls the jit bundle in the
first time it wants `_hot`, `toBytecode` pulls the compiler in the first time it
is handed source, and `jit.iscompiled` and friends reach the bundle through a
metatable `__index` so the API is complete on a program that has nothing hot.
That is 2037 us -> 429 us of startup for a bytecode program, and it costs
nothing: no size, no steady-state behaviour, and every benchmark still hits the
same compiled path.

One rule those loaders have to respect: a bundle may not load *while another
bundle is running*. They publish globals in order — stdlib, then compiler, then
jit — and with a low `LJ_JIT_HOT` the standard library's own loops ask for the
jit bundle before it has finished assigning `io`. `bundleDepth` in vm/vm.c
refuses the load for the duration; the caller resets its counter and asks again
later.

**What is left is `readProto`, and it is not inflate.** After the lazy load, a
bytecode-input startup is 269 us of work (665 - 396). Of that, `readProto` is
the largest single piece by a wide margin — it allocates the proto tree (~200
protos, five `malloc`/`calloc` calls each, including two arrays of source
positions) and interns every string constant. A first guess was that expanding
the run-length-coded debug info into `numOps` entries of line and column was
worth cutting; measured, the whole of it is 30,097 instructions, about 1% of
the process. It stays as it is.

**Inflate itself is 171-220 MB/s**, warm and in-process, on the three images
(`vm/target/*.deflate`, with `target/w/inflbench.c` as the harness). The
match copy was a byte-at-a-time loop and is now chunked `memcpy`/`memset`; that
and a single-refill symbol decode together took the stdlib image from 233 us to
224 us cold — real, and small. Decompression is not where the remaining time
is: the raw row of the table above shows what dropping it entirely buys
(198 us for the stdlib, 20 KB).

**Reaching LuaJIT's startup exactly would need something else.** lj at 665 us
against luajit at 584 us is 1.14x, and lj's *own* work is 269 us against
LuaJIT's 188 us. LuaJIT registers its standard library from C; lj interprets
31,814 bytes of bytecode to build the same globals, and that plus loading the
proto tree is most of the difference. Closing it means either shrinking what
the standard library has to *run* at startup or moving its registration into C,
which is the one thing the self-hosted rule is there to prevent.

**A 50 KB embed is not reachable for a build that has a JIT.** `.text` alone
is 43,182 — 86% of that budget before one byte of Lua. It *is* reachable for
a runtime-only profile: linking just the stdlib image, with no compiler and no
JIT, gives well under 100 KB and no `load(string)` and no JIT. That is a
build-profile question for later, not something to reach by shrinking the
interpreter further.

**`-Os` is not free, and an earlier version of this file said it was.** The
build is `-O2`. `-Os` saves about 40 KB of `.text`, and it costs 14-26% on the
benchmarks where the JIT's C helpers dominate, because it stops gcc inlining
the call chain every compiled Lua call goes through
(`jitRtCall` -> `callDispatch` -> `callJit` -> `jitRunCode`). Instructions
executed, `-Os` -> `-O2`:

| benchmark | instructions | wall clock |
|---|---|---|
| `methods` | -26.4% | -25.8% |
| `strings` | -23.3% | -21.9% |
| `closures` | -13.2% | -19.7% |
| `fib` | -15.9% | -14.4% |
| `tables` | -5.2% | -2.3% |
| `type` | -2.6% | -2.8% |
| `loops` | -0.9% | -2.0% |

The first measurement of this was a short benchmark run that read the
differences as noise, and the number is a trap worth naming: **the C helper
path is a larger share of runtime once the JIT inlines more.** Rounds that
added the inline hash probe, the fused `type` compare and the `EQ` bail fix all
moved work out of the interpreter and into compiled code that still calls these
helpers, so a slower helper costs more now than it did then. Re-measure this
after any round that changes what the JIT does.

`-O3` still loses for the reason it always did -- the dispatch loop's I-cache.

## Rules for the C code

- The C code must be only the bytecode interpreter and the FFI.
- Keep the C code small. Remove code that is not necessary.
- Use names that tell you what the thing does. Do not use comments to
  explain bad names.
- Use simple algorithms. Speed in the interpreter is not important.
  Speed will come from the JIT.
- Do not add comments that repeat the code. Add comments only for
  decisions and limits that the code cannot show.
- One module does one thing. Each module has one header.

## Fixed: table objects were not collected

Two independent bugs, both found from the benchmark harness failing with "not
enough memory".

### 1. The class byte and `Table.flags` were the same byte

`GcLink.gcClass` recorded an object's size class so the sweep could recycle it
without knowing its type, and it was placed at offset 2 — the header padding
`OBJ_HEADER` leaves between `gcMark@1` and `gcNext@8`. But `Table` spells its
header out rather than using the macro, precisely so `flags` can sit in that
same padding: `kind@0, gcMark@1, flags@2`. So `newTable`'s `t->flags = 0`
zeroed the allocator's class byte.

The sweep then read class 0 for a 128-byte table, pushed it onto the 32-byte
free list, and every subsequent table allocation missed and extended the arena
instead of recycling. Measured: a loop allocating a table per iteration and
dropping it, 400k times, collected **5** of them, and the arena grew linearly —
383 MB for six runs of the methods benchmark in one process.

`gcClass` now sits at offset 3, which is `Table`'s `pad` (never written) and
unused by every other object. That alone took the six-run methods figure from
383 MB to 17 MB.

### 2. The collection threshold counted objects, not memory

`gcReserve` collects when `heapCount >= gcThreshold`, and `heapCount` counts
objects. A table's array and its hash slots are separate `malloc`s the collector
never counted, so a workload with few objects and large buffers never collected
while its RSS grew: the `tables` benchmark allocates 20 tables per run, each with
an 800 KB array, so 16 MB per run against a threshold that saw 20 objects. That
is why the suite still died after fix 1, and why `tables` alone grew 20 MB per
repetition without bound.

Side buffers now have their own byte budget, checked in `gcReserve` alongside
the object threshold. Two design points were learned the hard way:

- **Do not fold buffers into `heapCount`.** Weighting a buffer by size and adding
  it to the object count made a single large array outweigh thousands of
  objects, and collections then ran on every allocation: the harness went from
  fast to a 50-second hang.
- **Do not collect where the bytes are counted.** A side buffer is allocated
  inside its object's constructor, before the field that owns it is set, so
  collecting there walks an object whose pointers are still NULL — a segfault.
  The budget is checked in `gcReserve`, which runs before a new object exists.

Measured on the tables workload over 12 repetitions: 255 MB and growing without
bound, to 40 MB and flat. The budget is a floor plus the bytes already held, so
one large buffer raises it rather than re-triggering.

### The harness runs each benchmark in its own process

Even fixed, one process cannot run the whole suite: each VM holds what a
benchmark allocated until its own collector runs, `tables` allocates 100k-entry
arrays, and across `reps` repetitions of every benchmark the process reached the
VM's memory limit. The harness now spawns the platform once per benchmark
(`BENCH_ONLY`), so memory is released between benchmarks while the timed runs
stay in-process, which is what the numbers are for. Peak for the whole suite:
1 GB (failing) -> 27 MB.

## Fixed: the embedded images could fail to inflate

Adding the direct self-call changed the jit bundle's bytecode, which changed
what `gzip -9` produced for it, and the next build started with

```
lj: corrupt embedded image
```

The image was fine — `zlib` decoded it, and `inflate()` (vm/inflate.c) decoded
the stdlib and compiler bundles from the same build.  Only the jit bundle
failed, and only on its last block:

```
block type=2 last=0 at=0            (five dynamic blocks, 0 .. 86912 bytes)
block type=1 last=1 at=86912        a fixed-Huffman block
  huffBuild n=30 left=2048 max=5    the fixed *distance* alphabet
```

The fixed distance alphabet is 30 codes of length five, which leaves two of
the 32 codewords unused, and `huffBuild` rejected any code with an unused
codeword — so the decoder refused a valid stream whose tail happened to be a
fixed-Huffman block.  gzip chooses that block type for the tail of an image
when it comes out shorter than a dynamic one, and which is shorter depends on
the bytes being compressed: any edit to the bytecode can flip it.  That made
this a build failure waiting for an unrelated change, which is exactly how it
arrived.  zlib never validates the fixed distance table, for the same reason.

The fix is to accept a code with unused codewords; an over-subscribed one is
still an error, because that is not a prefix code.  Accepting cannot invent a
symbol: `huffDecode` looks a codeword up, finds nothing where the table is
empty, runs off the end of the length walk and returns -1, which fails the
block exactly as a corrupt stream should.  A block with no matches — a
distance alphabet of one code of length zero — is the same shape and is
equally legal.

What found it was a throwaway harness: 20 lines of C that link `vm/inflate.c`
directly and inflate each `vm/target/*.deflate`, printing whether the result
matches its `.ljbc`.  Nothing else distinguishes "the image is corrupt" from
"the decoder is wrong", and the error message at startup says neither.  The
three bundles every build embeds are what keep this honest: a decoder that
refuses a valid stream fails the build, not a benchmark.

## Rules for the JIT

- The JIT compiler will be written in Lua.
- The interpreter and the bytecode must be designed to help the JIT.
- The interpreter stays simple. Do not make the interpreter complex to
  gain speed. That is the job of the JIT.

### The scratch-register budget is four, and that is a hard ceiling

A fast path emitted mid-region may only write registers the generator
documented as dead. Six values are live across every op — `rbp` (frame),
`rbx` (result slot), `r12` (constants), `r13` (arguments), `r14` (nargs),
`r15` (the QNAN tag) — and four more are live into the runtime helpers the
fast paths fall back to: `rdi` (the boxed table), `rsi` (the boxed key),
`r8` (the closure, for upvalue ops) and `r9` (nres, for dynamic returns).

`rdi` and `rsi` must survive the fall-through, because the helper takes
exactly those two operands; writing them means rebuilding the boxed
operands on the way out, which is where the two-exit hash paths get their
fragility. `rcx` is a SysV integer-argument register, so it is not scratch
either. That leaves **`rax`, `rdx`, `r10` and `r11`** as the whole budget.

Writing any of `rdi`/`r8`/`r9`/`rbp`/`r15` from a fast path is a silent
miscompile, not a crash: it surfaces later as an unrelated Lua type error.
That was verified directly — emitting a single `shl <reg>, 4` at the GETTAB
site and running the region-compiler test fails for exactly `rdi`, `r8`,
`r9`, `r15` and `rbp`, and passes for every other register.

The practical consequence: an inline hash probe for GETTAB/GETFIELD wants a
table pointer, a slots base, a Slot address, a slot key and a mask at once.
Four registers do not cover a walk that also needs a boxed-nil termination
test, which is why that fast path was attempted twice and abandoned twice.
A correct version has to spill through a frame slot (the generator already
has `extraSlot()` for this) instead of reaching for another register.
`emitFastGetTab`, `emitFastGetByte` and `emitFastSetTab` fit because each
keeps its live set to four.

### The inline hash probe was a dead end, and then it was not

**It is in the tree now, and it is a 22% win where it applies. Read this whole
entry before touching it: the earlier verdict was right about the probe that
was built, and wrong about probes in general.**

It was built, made correct, and then reverted on the numbers. That version
re-derived *every* guard on every access — object test, kind, metatable, key
kind, capacity — about 24 instructions before the walk even started, and
measured +1.1%.

What made it win is not the walk. It is that a `GETFIELD` key is a
compile-time constant and almost nothing about it has to be derived at run
time:

- **The hash is baked.** `newStr` is FNV-1a over the key text, so the compiler
  computes the same number and emits it as an immediate. No runtime hashing,
  and no key-kind test — the key is known to be a string.
- **Exactly one slot is probed.** A collision or a miss falls through to
  `jitRtGettab`, which walks the rest of the chain correctly and handles
  `__index`. The probe never has to be complete, only fast and never wrong.
- **A nil-valued slot routes to the helper**, because `__index` may be what
  answers it and only the helper knows.

What is left is the object test, the kind byte, a non-zero capacity and the
slot compare. Measured on the `methods` workload, interleaved against the same
build with the probe disabled (4 runs x 3 rounds, best of each), helper ->
probe:

| benchmark | helper | probe | change |
|---|---|---|---|
| `methods` | 185.1 ms | 143.6 ms | **-22.4%** |
| `type` | 222.2 | 216.6 | -2.5% |
| `tables` | 32.7 | 31.2 | -4.5% |
| `strings` | 12.0 | 12.7 | +6.3% |

The last three are controls: the probe only fires on `GETFIELD`, and those
three have almost none, so their spread is the noise floor. `methods` is
seven times outside it. `jitRt gettab` calls on that benchmark fall from
5,999,328 to 1,499,830 — the remaining third is the `__index` chain, which
only the helper answers.

Two things this entry is *not* saying. It is not saying the old numbers were
wrong: a probe that re-derives its guards really does lose, and the traps
below are still real. And it is not saying the walk is complete — the same
argument applies to `GETTAB` with a *dynamic* key, where the hash cannot be
baked, and that case is still a helper call. `type` is unchanged for exactly
that reason.

Three separate bugs had to be fixed to make the first attempt stop crashing,
and all three are traps worth knowing:

1. A probe's miss must jump *forward* to the one junction the caller owns. If
   it names a label at or behind its own head, the miss re-runs the probe and
   loops forever. The array path's miss target is not free for this.
2. Two probes in one op cannot share a miss label with a *done* label -- the
   GETFIELD wiring had `gfd` emitted twice, so every jump to it landed past
   the store it was supposed to reach.
3. A register holding a value computed in the setup is not safe to read again
   inside the walk; the walk reuses the same four registers. The byte mask had
   to be re-derived at each step.

Once correct, it was measurably worse: **+21% instructions** on a
string-key hot loop (820M -> 993M), and slightly worse on `tables` and
`methods`. The reason is that the probe never hits. By the time a GETTAB or
GETFIELD reaches the hash probe, the array fast path has already answered
every access that could hit a single slot -- and `gettabFast` in the
interpreter already handles the rest in C. The probe therefore pays its
guards (roughly 24 instructions) on every access and saves nothing.

So the cost is not the register budget and not the walk.

A later round disproved the guess that it never hits, and did so precisely.
Counting the runtime helper's outcomes on the method-call workload: of 6.0M
calls, **5.0M are a direct hit on a table with no metatable**, 1.0M go through
`__index`, and none take the slow path. So the case the probe covers *is* 83%
of the traffic, and the probe should have been a large win.

It still measured worse, and the reason is the guards. Every access pays the
whole detection chain -- object test, kind, metatable, key kind, capacity --
before it can walk, and only then does it read the slot. Measured against the
unmodified VM:

| build | methods instructions |
|---|---|
| HEAD | 1,165.06M |
| GETTAB probe only | 1,177.49M |

+1.1%, with no reduction anywhere else. The guards cost more than the helper
call they avoid, because the helper's own fast path is already inline-friendly
C that the compiler optimizes well, while the emitted guards are ~24
instructions that no optimizer can remove.

The lesson worth keeping: "this avoids a call" is not a reason to inline. The
call being avoided has to cost more than the inlined guards, and here it does
not. A version worth building would have to hoist the guards out of the loop --
resolving the slot once and guarding only that the layout has not changed --
rather than re-deriving everything on every access.

## The call boundary was the next thing to fix (the self-call part has landed)

`fib(30)` costs lj 594.7M instructions against LuaJIT's 91.3M — 6.5x, and the
largest single gap in the suite. Profiling it (`perf record -e cycles:u` on a
one-call `fib(30)`) says the gap is not the generated arithmetic:

| symbol | cycles |
|---|---|
| `callJit` | 19.7% |
| `callDispatch` | 16.5% |
| `jitRtCall` | 13.2% |
| JIT-generated code | ~49% |

So ~49% of the cycles go to three C functions that exist only to move a call
from generated code to another compiled function. A trivial call is measurable
on its own: `for i = 1, 3000000 do s = s + f(i) end` with `f` trivial costs
598.7M instructions, and the same loop with the call removed costs 72.6M — about
175 instructions per call, almost all of it the boundary.

### Why the obvious fix was attempted and reverted

The structural fix is a JIT-to-JIT calling convention: generated code checks
that the callee is a compiled closure and calls its machine code directly,
skipping the C frame, `call()`'s dispatch and the argument copy.

The obstacle is that the two sides index arguments in opposite directions.
Generated code's frame slots descend as the register number rises
(`slot(r) = -(SAVED + 8*(r+1))`), so a callee's argument *i* sits at
`argA[-(i-1)]` — the same as the interpreter's `args[i-1]`. Read that way, a
compiled callee can consume a compiled caller's frame with no copy at all. But
the C runtime that sits in the middle (`jitRtCall` → `callDispatch` → `callJit`
→ `run`) passes plain ascending arrays, so today every call crosses the
boundary in both directions.

Making `args` mean "one past the last argument, argument *i* at `args[1-i]`"
throughout is the way to do it, and it did compile — but it is a convention
change across every caller in the VM at once: `run`'s parameter copy, the
inline frame push in the `CALL` handler, the vararg descriptor `va` (which must
stay ascending for `jitRtVararg`), the native and foreign-call marshalling, the
`__call` path, `call1`, the finalizer queue, `natPcall`, `natUnpack`, and the
JIT's own inlined foreign-call emitter. Two of those (the parameter offsets
*and* the inline frame push) have to be right for anything at all to run, and
each one that was missed showed up as an unrelated-looking failure much later —
`os.getenv` reading `nil` for its argument, then an infinite traceback loop.
The attempt was abandoned rather than landed half-verified.

Two things a future attempt needs, in this order:

1. **A convention test first.** A script that exercises two/three-argument
   Lua calls, a vararg function, a native call, a foreign call, a `__call`
   metamethod and a multiret call — under the *interpreter* and under the
   *JIT* separately, because `LJ_NOJIT=1` isolates them. Every failure above
   would have been caught in seconds by that and nothing else caught it.
   That test now exists: `tests/callconv.test.lua`. It runs each case under
   both, and it is what caught the three bugs the change below introduced.
2. **One rule, written down beside both implementations:** `values` is
   ascending, and `args` points at the first argument, so argument *i* is
   `args[i-1]` in C. `run`, `call`, `callJit`, the generated prologue,
   `callForeign` and every native read it that way. (The first attempt
   instead made `args` point one past the *last* argument, which is the same
   block read backwards; that is a second way to write the same convention,
   and having two is exactly how the pieces drift apart.)

### The convention change on its own was made, and it is a measured dead end

The change was made: every caller passes `&R[a+1]` (the slot after the
callable), the generated prologue reads its parameters at `8*(p-1)` instead
of copying them, the vararg base moves with it, and `jitRtCall` stops
copying arguments into a scratch buffer. It compiles, all 1088 tests pass,
and the cross-checks agree — including on the pieces that made the first
attempt fail (`os.getenv` reads its argument; `pcall`, `unpack` and the
`__call` path all forward correctly).

It is slower everywhere. Instructions, `perf stat -e instructions:u`, same
workload, same machine:

| workload | HEAD | convention change |
|---|---|---|
| `fib(30)`, one call, not in a loop | 594.70M | 4033.66M |
| recursion loop calling `fib(30)` twice | 1181.49M | 1448.22M |
| `fib(24)`, one call | 42.98M | 58.80M |
| 3M calls in a hot loop, `s = s + f(i)` | 989.26M | 1002.48M |
| the same loop with the call removed | 368.66M | 378.25M |

The last row is the one that matters: **a loop with no calls in it gets 2.6%
slower.** It is not paying for itself where it acts and it costs everywhere
else, which is code layout in `run()` — the single hottest function in the
system — not the argument convention.

Two conclusions, and they are the reason this is written down rather than
retried:

- The removed copy was never the cost. `jitRtCall`'s copy is a handful of
  instructions; the three C functions around it (`jitRtCall`, `callDispatch`,
  `callJit`) are ~49% of a call's cycles, and a convention change does not
  remove one of them. It also does not remove the interpreted path's copy of
  the parameters into its own frame — it only changes where that copy reads
  from — so what it "saves" is the compiled-callee case alone.
- The fix has to delete the C frame, not reshape its arguments. Until
  compiled code can call compiled code without going through `callJit`, the
  boundary costs what it costs, and the honest reading of the table above is
  that touching it by convention alone makes things worse. The next attempt
  should leave this convention alone and go straight to the JIT-to-JIT call
  below, which is what the ~53% is actually about.

`tests/callconv.test.lua` stays: it is the one artifact of *this* change
worth keeping, and every future attempt at this boundary should start from
it — it runs each call shape under the interpreter and under the JIT and
compares them, which is the only thing that caught the bugs here.

### The JIT-to-JIT call: the general case lost, the self-call won

This is the fix that actually removes the cost, so here is what was built,
what it measured, and what survived — rather than leaving the next attempt to
rediscover all three. `docs/jit.md`, "A call to itself is one compare, and
general call inlining is not", has the emitted code and the full tables; this
is the summary.

**The target is real.** `perf record -F 2000 -e cycles:u` on one warmed
`fib(30)` call, HEAD, counts the cycles spent inside the three C functions
that only move a call from one compiled function to another:

| symbol | cycles |
|---|---|
| `jitRtCall` | 20.5% |
| `callJit` | 20.0% |
| `callDispatch` | 12.4% |
| JIT-generated code | ~47% |

**52.8%** — a compiled-to-compiled call spends more cycles crossing C than
running. That is the prize, and it is much larger than the argument copy the
convention change was chasing.

**The design works, and the two sides already agree on it.** A callee reads
parameter p at `r13 + 8*(p-1)` with r13 its own frame base, and a caller's
slot for a call at register a is `slot(a+p)` where
`slot(r) = -(SAVED + 8*(r+1))`. Handing the callee `slot(a+1) + 8` therefore
makes its slot p land exactly on the caller's slot(a+p): one pointer move,
no copy, no buffer. Everything else the callee's entry needs is either
derived from the caller's frame (nargs, the result slot, the closure for its
upvalues) or is a register the callee's own prologue already saves and
restores — `rbx` and `r12` come back untouched, which is how the caller's own
result slot and constants survive. The result slot and the caller's `rbx`
swap through one frame slot; the result copy and its nil padding are unrolled,
because `want` is a compile-time constant and the assembler's add/sub take an
immediate rather than a register.

**The guard is four cheap checks, and it is sound.** The callee is an object
of kind `O_CLO`; its `proto` equals the one the call site was compiled
against (an immediate); its `proto->jit` is an object (NIL when never
compiled, FALSE when blacklisted); and `code` is non-NULL. A miss falls
through to the existing C path, which handles every callee kind — so the fast
path never needs to know what the callee is. Baked addresses stay valid
because `proto->jit` and the code page have the same lifetime, and a
recompile, a blacklist, or a different closure all fail the proto compare.

**That guard was built, and it lost: +23% on `fib`.** This is the part worth
reading before trying again. The recognition chain works — the counter proved
the fast path ran, the disassembly had every offset and address right — but
re-implementing `jitRtCall`'s checks in the caller costs *more* than the
helper does. In C the mask is one register the function keeps for its whole
body, `isKind` is a compare of the top 16 bits, and the flag addresses load
once; in generated code every check materialises its own `movabs` and the
payload has to be untagged before any dereference. The helper also skips
`callDispatch`, `callJit` and `jitRunCode` already (an earlier round removed
those three frames deliberately), so what is left to beat is a leaf that does
the same six checks in fewer instructions. There is no version of the general
case that wins, and the working version was reverted rather than tuned further.

**What landed is the case that needs no recognition at all.** When the
callee's proto is the proto of the closure the frame is running as, the callee
*is* this machine code: the call becomes `call rel32` to the function's own
entry point, with this frame's constants and the callee's own closure. One
12-instruction guard, and `fib` — a benchmark that is nothing but
compiled-to-compiled calls — drops **41.4%** in instructions and goes from
1.70x LuaJIT to **1.00x**: the fastest implementation in the run, 7% ahead of
LuaJIT and 2.6x ahead of Lua 5.4 (`just bench`; 18.76 ms against 20.13 ms).
The guard
has three traps, all three hit during development and all three written down in
`docs/jit.md`: `r8` is a *raw* `Closure *` while `R[a]` is a boxed Value (so
comparing them directly silently never matches — that cost 3 instructions per
call and took a disassembly to see), `r8` is caller-saved scratch between ops
so the proto must come from the prologue's frame slot, and the compare has to
be on the *proto* rather than the closure because the code is shared by every
closure of the proto — which is also why the callee gets its own closure in
`r8`, not the caller's.

Two checks were deliberately left out, because neither can change a result: the
`jitEnabled`/bail-limit test (`jitRunCode` gates *entering* code; a frame
already running compiled code does not become wrong because a nested call
turned the JIT off) and the profile counter (the profiler flag *disables* this
path, so a profile run measures the generic path rather than hiding work from
its own counters).

The old obstacle — reading the callee's `code` at run time — is still worth
recording, because it is what stopped the earlier attempt and it is why the
self-call is built the way it is. The generated code has to get an entry point
out of the callee's jit struct, and that struct is cdata whose `code` and
`consts` are *Lua-side ptr cdata* — a boxed Value holding a cdata object whose
payload at +32 is the pointer. Three steps and a mask in hand-written machine
code, and every attempt to walk it misread an offset. The Lua-side equivalent
is worse than it looks, and worth writing down for anyone who tries it:

- `peekPtr(base, off)` goes through a **Lua number**, so a word whose low bits
  matter above 2^53 comes back truncated — `0x7ffc...` loses its 15-bit tag to
  rounding rather than dropping it, which looks exactly like a wrong offset.
- The VM's own conversion leaves the QNAN tag set (`0xfffc7f...`), so masking
  with `% 2^48` on a value that has already been rounded is not the C mask.
- Masking has to happen on the *pointer*, with a byte store, not on a number.

The way out is not to fix the walk: bake the callee struct's address as an
immediate and read `code` and `consts` from that struct with two plain loads,
using the proto compare to prove the struct is the one the immediate names.
That works, and it is what the general path did before it was measured and
reverted (above).  The self-call needs none of it: the entry point is a
`rel32` to the code already running, and the constants are already in `r12`.

The ranking of the remaining gaps, after the self-call: `methods` 183x (the
loop never compiles at all — a `t:add(q)` is a GETFIELD with a string key and
has no inline path), `strings` 2.63x, `loops` 2.26x, `tables` 2.20x,
`closures` 1.20x, `fib` 1.00x, `type` 1.00x.

A compiled *foreign* call is no longer on that list.  It cost 109x LuaJIT
because the callee shapes `traceCall` knew were not the shape the language
produces for `local floor = math.floor; floor(x)`; with those traced, and the
number-guard work that followed, it is 2.6x — see `docs/jit.md`, "Where that
leaves the call".  What remains there is register traffic, not glue: the call
is `movsd` / `movabs` / `call`, and everything around it is bytecode-level
operand loads and result stores that a trace compiler would keep in registers.

## What lj will not do

lj does not keep compatibility with Lua or LuaJIT. These things will not
be implemented:

- The Lua C API. C libraries bind through the FFI instead.
- The `debug` library. It makes the VM internals complex.
- The `jit` library in its LuaJIT form.

A C API can be added later if it is necessary. It is not a goal.

### The standard library broke its own string-building rule

`docs/rationale.md` says, under "Rules for Lua code":

> **Build strings with `string.buffer`, not with `..`.** The `..` operator
> allocates a new string for each step. In a loop this cost grows with the
> square of the length.

Three functions in the standard library did exactly that -- `string.rep`,
`string.reverse`, and the `shiftCase` behind `string.upper`/`string.lower` --
and the cost was not theoretical. `string.rep("x", n)`:

| n | before | after |
|---|---|---|
| 10,000 | 0.06 s | 0.00 s |
| 20,000 | 0.22 s | 0.01 s |
| 40,000 | 0.86 s | 0.01 s |
| 80,000 | 3.54 s | 0.03 s |
| 160,000 | -- | 0.05 s |

Four times the time for twice the input, and the intermediate strings it
allocated at n=80000 came to 3.2 GB. All three now build through a
`string.buffer` and allocate once. The suite does not exercise them, so no
benchmark moved -- this is found by reading the rule and then looking for code
that breaks it, not by profiling.

The general lesson: a documented rule is only worth what the code's adherence
to it is worth, and a standard library is the first place to check. A quadratic
`string.rep` is invisible in a benchmark that never calls it and ruinous in
programs that do.

### The prologue may only prove what Lua cannot change

Item 1 of the JIT plan was to inline table access in compiled code with a
hoisted shape guard.  It was attempted twice before and reverted both times
(`docs/jit.md`, "Hoisting a store's table-shape checks"): the narrow version
hoisted only for a body that makes no call, which excluded the loops it was
for (-2.6% on `tables`), and the wide version hoisted everything it could prove
about the table, which made a guard that *fails* on an object-oriented `self`
-- and a failing guard bails the region, so the loop ran one iteration per
entry until the blacklist dropped it to the interpreter. `tables` was 2x
slower.  The lesson written down at the time was that the meta-free property
had to come from the compiler's knowledge of the table rather than from a
runtime guard that can fail.

The version that works asks a different question.  Not "can the region run Lua
and change this table" -- it can, and the answer is what killed both attempts
-- but "what about this table cannot change at all".  A table's kind is fixed
when it is allocated.  Its flags and its metatable are not, so those checks
stay in the access.  The guard that remains is one every table passes, so it
has no failure mode over a table: no bail, no blacklist, no interpreter.

That also removes the disqualification pass the wide version needed, and with
it the question of which ops can run Lua.  `type` benefits for the same reason
`tables` does -- its region contains a call, which is irrelevant to whether a
table can change kind.

| benchmark | guard per access | guarded once | |
|---|---|---|---|
| tables | 4,659,039,989 | 4,211,278,766 | **-9.62%** |
| type | 3,787,686,507 | 3,563,920,303 | **-5.91%** |
| strings | 453,010,470 | 452,205,674 | -0.18% |
| fib / loops / closures / methods | -- | -- | within 0.01% |
| **suite** | 33,069,556,729 | 32,398,454,939 | **-2.03%** |

Instructions, best of 3, 16 repetitions, one binary (`LJ_NOSHAPE=1` disables
it).  Wall clock, best of 9: `tables` 22.11 -> 20.06 ms, which takes it from
2.17x LuaJIT to 1.93x.

Two tests in `tests/jit.test.lua` pin the boundary, and both fail against the
wide version -- as `jit.iscompiled` going false, not as a wrong answer, since a
bail lets the interpreter produce the right one.  That is the failure mode
worth testing for: an optimisation that is only ever wrong *and slow* will not
be caught by a test that checks results.

### A fold that keeps the value is worth more than one that proves it away

The JF behind a comparison folds into the comparison's flags, and the version
that was landed proved the boolean could not be observed -- written once in the
whole proto, read once by the JF -- so it could drop the store as well.  That
proof is sound and mostly inapplicable: the compiler reuses temporaries hard, so
the destination of a comparison in a real loop is written by a GETUPV, an ADD
and the comparison, and the fold never fired where it was wanted.  The gmatch
scan loop, which is 73% of `strings`, was getting nothing.

Keeping the store costs 4 instructions and removes the need for any proof: the
register file ends up exactly as the interpreter would have left it, so the
only thing that changed is which instruction decides the branch.  The unfolded
pair is 18 instructions, the folding-with-store form is 12, and the
folding-without-store form is 5 -- but the last one is the only one that needs
a property the compiler's register reuse keeps taking away.

| | instructions | |
|---|---|---|
| fib | 4,629,822,075 -> 4,371,040,674 | **-5.59%** |
| strings | 452,389,174 -> 440,669,036 | **-2.59%** |
| methods | 14,250,687,102 -> 14,261,879,096 | +0.08% |
| **suite** | 32,398,878,871 -> 32,138,396,753 | **-0.80%** |

Instructions, best of 3, 16 repetitions, one binary (`LJ_NOLAXBRANCH=1`); the
numbers this section quotes for `strings` are from before the frame-reload
peephole below, which took another 1.4% off it.  The
`methods` cost is code layout, not a path: identical region and helper counts,
zero bails either way.  In one run of the suite, best of 11: `strings` 1.347 ms
against PUC Lua's 1.394 ms -- ahead of it, where it used to lose -- and `fib`
18.35 ms against LuaJIT's 20.25 ms, 1.10x ahead.  `strings` is still 2.31x
behind LuaJIT, and the gmatch scan is where the rest of that lives: 222
instructions for eleven Lua ops, 51 of them frame accesses.

Both folds are kept: the proven one still fires where it can, and it is the
cheaper of the two.  The lesson is the one this file keeps relearning -- a
soundness proof that the code shape usually defeats is worth less than a
transformation that needs no proof.

### An instruction is not a cycle, and a guard can read the register

The plan's third item is keeping values in registers instead of round-tripping
them through the frame.  The cheapest half of it is the reload: an op stores its
result to its frame slot in the register it was produced in, and the guard that
consumes it -- usually the very next thing emitted -- loaded it straight back
out of the frame.  The guard now reads the register.

That needs to be safe without any dataflow analysis, and it is: the store
records the emitted-code length right after itself, and the guard uses the
register only while that length is unchanged, which means nothing has been
emitted since and nothing can have overwritten it.  Labels emit no bytes, so a
store followed by a branch target still counts.  It is a property of the
emitter's output rather than of the program, so there is nothing to prove.

The same cache covers the xmm side, and that is where the win is: an
arithmetic loop stores and reloads every result, so a `movsd` of a slot stored
one instruction earlier becomes a register-to-register move -- or nothing at
all when the destination is already the register holding it.

Instructions say the win is small: -4.48% on `loops`, -1.44% on `strings`,
-0.78% on `tables`, -0.68% over the suite (best of 3, 16 repetitions,
`LJ_NOPEND=1`).  Wall clock says it is not: `loops` 26.10 -> 23.72 ms,
`tables` 19.95 -> 18.24 ms, `strings` 1.347 -> 1.302 ms.  One instruction per
op, but that instruction was a load of a slot stored one instruction earlier --
a store-to-load forward -- and these loops are chains of exactly those.

Two lessons, both already in this file and both easy to forget:
`perf stat -e instructions:u` is the load-independent measure and the one to
trust for *whether* a change helps, but it does not price latency, so a
peephole that removes a dependent load has to be judged on both.  And a change
that shows up as 1% in one metric and 8% in the other is not a disagreement to
be resolved by preferring one -- it is the change telling you what it did.

### An unreachable branch costs the same as a reachable one

The compiled numeric for-loop's back-edge tested the step for NaN before
deciding which way the loop goes, and tested the counter against the limit for
NaN before deciding whether to continue -- two `jp`s per iteration, in six
instructions of `loops`' twenty-one.

They cannot be taken.  A loop whose step, limit or init is NaN runs at most one
iteration, and a region is only entered after fifty-six, so a NaN state never
arrives at the back-edge at all.  No proof about the code was needed, only
about which states are reachable, which is a cheaper and more robust kind.

| benchmark | branches kept | branches removed | |
|---|---|---|---|
| loops | 3,418,255,230 | 3,098,046,842 | **-9.37%** |
| tables | 4,178,906,165 | 4,050,670,502 | **-3.07%** |
| type | 3,563,659,621 | 3,499,409,259 | **-1.80%** |
| **suite** | 31,924,427,255 | 31,391,803,905 | **-1.67%** |

Instructions, best of 3, 16 repetitions, one binary (`LJ_NONAAN=1`).  Wall
clock, best of 11: 23.72 -> 23.18 ms on `loops`, 17.98 -> 17.87 ms on `tables`,
inside the run-to-run spread elsewhere -- a normal instruction-to-time ratio,
and worth noting after the counter experiment, where the two metrics disagreed
by a factor of four in opposite directions.

The direction test that remains is the harder half and is written up in
`docs/jit.md`: which comparison the back-edge makes follows from the step's
sign, which is loop-invariant but not known at compile time.

### Two instructions the hardware was already doing

The table fast paths zero-extended three 32-bit fields by hand -- a 64-bit load
and then `shl $32` / `shr $32` -- at four sites.  A 32-bit load does the same
thing in one instruction, because writing a 32-bit register zeroes the upper
half of the 64-bit register on x86-64, and the assembler's `loadl` was already
there for the string-length path.

-6.32% on `tables`, -1.83% on `type`, -0.40% on `strings`, -1.03% over the
suite, and within 0.01% on every benchmark whose hot loop touches no table --
which is the part worth checking, because it says the change did what it
claims.  Wall clock, best of 11: `tables` 17.87 -> 16.97 ms, `type` 17.21 ->
16.69 ms.

The general lesson is small and worth having: after a fast path is written, the
instruction sequence it emits is worth reading once against what the machine
does natively.  This was invisible in a profile -- 6 of 45 instructions, spread
across three fields -- and it is the kind of thing `perf record` will never
point at.

### The fast path nobody wired up

The JIT's call helper had two entrances and only one of them recognised compiled
code.  The small path -- few arguments, small fixed result count -- calls a
compiled closure with one indirect jump; the pool path, for everything else,
went to `callDispatch` and crossed `callJit` and `jitRunCode` to reach the same
jump.  The pool path is not rare: it is what every call written as an operand
takes (`s + f(i)`, `f():g()`, `return f()`), which is most of what `methods`
does.

Wiring the same recognition into it is -1.29% on `methods` and -0.59% over the
suite, with the other six benchmarks flat to 0.005%.  It is a fifteen-line
change that mirrors the existing block, and it had been sitting there since the
small path was written -- the earlier work measured the small path's win, made
it, and did not ask what the *other* path was doing.

The general lesson, and the reason this file keeps re-learning it: when a fix is
measured on one path, the paths beside it are where the same fix is still
missing.  The 168-instruction cost of a compiled call, and the 43% of a
call-heavy loop that sits in `jitRtCall`, were visible in a two-minute
measurement after five rounds of looking somewhere else.

### When the C helper is the optimisation

Item 2 of the JIT plan is "add JIT-to-JIT calls so compiled code does not cross C
for calls".  The self-call landed early and is spectacular: 41% of `fib`'s
instructions, and `fib` went from 1.70x behind LuaJIT to ahead of it.  The
general case has now been attempted twice and lost twice.

Round 13 emitted the callee recognition inline at every call site: +23.5% on
`fib`.  This time the recognition was moved off the hot path entirely -- a cache
per call site holding the callee's proto and its compiled record, a compare on
the way in, a cold recognising path that fills it, and one direct `call` on a
hit.  Correct, and +3.48% over the suite, worse on all seven benchmarks.

The reason is not subtle once measured: what the cache saves is the
*recognition*, and what remains per call is the *validation* -- object tag,
closure kind, pointer extraction, the liveness flags -- plus the cache compare
itself.  The C helper does exactly that work with the 48-bit mask and the flag
addresses already in registers, and generated code has to materialise each one
with a `movabs`.  `fib`'s self-call wins because it needs none of it: one
compare against a pointer the prologue already holds.

A useful shape for the next idea in this area: the plane where generated code
beats C is *not* "do the same checks cheaper", it is "need fewer checks at all".
The self-call is the extreme case of that, and the frame-reload peephole is a
smaller one.

## Rules for Lua code

- **Use named varargs when you must index the arguments.** Write
  `function f(...xs)` and use `xs[i]` and `xs.n`. This packs the arguments
  into a table one time. `select(i, ...)` in a loop is slow.
- **Use plain `...` when you only pass the arguments through.** Write
  `function f(...) return g(...) end`. Do not pack the arguments into a
  table only to unpack them again. That is waste.
- **Build strings with `string.buffer`, not with `..`.** The `..`
  operator allocates a new string for each step. In a loop this cost grows
  with the square of the length. `string.buffer` keeps the bytes in a C
  buffer and allocates one string at the end. It is pure Lua on top of the
  FFI.

## Benchmarks

The directory `benchmarks/` has small programs that compare lj with
LuaJIT and PUC Lua. It is an lde package: run `lde -C ./benchmarks run`
(or `just bench` from the lj tree) to see the times. `benchmarks/README.md`
explains the harness and how to add a benchmark.
Keep these benchmarks small enough for lj to run today.
Do not make the interpreter complex only to win a benchmark.
