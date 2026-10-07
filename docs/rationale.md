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

### The inline hash probe is a measured dead end, not just a hard one

It was built, made correct, and then reverted on the numbers. Do not rebuild
it without new evidence.

Three separate bugs had to be fixed to make it stop crashing, and all three
are traps worth knowing:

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

## The call boundary is the next thing to fix (measured, not landed)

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

### The JIT-to-JIT call: designed, and not landed

This is the fix that actually removes the cost, so here is what was built,
what it measured, and the one thing that stopped it — rather than leaving the
next attempt to rediscover all three.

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

**What stopped it: reading the callee's `code` at run time.** The generated
code has to get the entry point from the callee's jit struct, and that struct
is cdata whose `code` and `consts` are *Lua-side ptr cdata* — a boxed Value
holding a cdata object whose payload at +32 is the pointer. Three steps and a
mask in hand-written machine code, and every attempt to walk it misread an
offset. The Lua-side equivalent is worse than it looks, and worth writing
down for anyone who tries it:

- `peekPtr(base, off)` goes through a **Lua number**, so a word whose low bits
  matter above 2^53 comes back truncated — `0x7ffc...` loses its 15-bit tag to
  rounding rather than dropping it, which looks exactly like a wrong offset.
- The VM's own conversion leaves the QNAN tag set (`0xfffc7f...`), so masking
  with `% 2^48` on a value that has already been rounded is not the C mask.
- Masking has to happen on the *pointer*, with a byte store, not on a number.

The way out is not to fix the walk: bake the callee struct's address as an
immediate and read `code` and `consts` from that struct with two plain loads,
using the proto compare to prove the struct is the one the immediate names.
That was the last design tried and it is the one to start from — the guard and
the entry sequence above need no changes.

Until that lands, the honest ranking of the remaining gaps is: `methods` 243x
(the loop never compiles at all — a `t:add(q)` is a GETFIELD with a string key
and has no inline path), `strings` 2.60x, `loops` 2.43x, `tables` 2.23x, `fib`
1.87x (call overhead, above), `closures` 1.40x, `type` 1.28x.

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
