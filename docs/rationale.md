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

## Known bug: table objects are not collected, so a repeated workload grows without bound

Found while checking that the benchmark harness still runs. It does not: the
full `lde -C ./benchmarks run` now fails with "not enough memory".

**The measurement.** A loop that allocates a table per iteration and drops it --
`for i = 1, 400000 do local t = { x = i, y = i } end` -- allocates 400k tables
and collects **5** of them:

    TABLES live=2550 dead=5 | 32B live=1188 dead=376105

The 32-byte class (strings, upvalues) recycles fine: 376k freed. The table
class does not. It is the same with `LJ_NOJIT=1`, so it is not the JIT keeping
them reachable.

**The consequence.** The arena is a set of 1 MB blocks that are never returned
to malloc, so unmet allocation demand is unmet *memory* demand. Running the
methods benchmark once grows the arena by 62 blocks (62 MB); running it six
times in one process peaks at 383 MB, one block per ~1.4k allocations, exactly
linear. The harness runs each benchmark `reps` times in one process, so the
suite reaches ~1 GB and the allocator fails.

**What is established.** The tables are not reaching the sweep's dead path at
all. Per collection the sweep frees ~62,915 objects and they are overwhelmingly
class 0; class 4 sees 502,748 allocations against 18 frees over a whole run. The
free lists themselves are populated (62k-70k entries across 5-6 classes at the
end of each collection), so this is not an empty-list problem -- the table
objects are staying marked, or are not on the heap list the sweep walks.

**What is not established.** Why they stay marked. Candidates not yet ruled out:
the conservative C-stack scan retaining a stale pointer into a freed frame; the
register file above the live top still holding references at collection time;
`gcRoot` slots; or an open-upvalue list. Each is testable and none has been.

This is the most valuable thing left to fix: it is a correctness bug that the
objective explicitly covers ("the collector must be able to free"), it caps what
any long-running program can do, and it currently blocks the benchmark harness,
which is the first deliverable. It wants a round of its own rather than the tail
of one.

## Rules for the garbage collector

- The garbage collector must stay in C. Lua cannot implement it.
- Today the collector is a stop-the-world mark-sweep. This is correct and
  sufficient for now. Do not replace it before it is necessary.
- Do not use reference counting. Cycles make reference counting unusable
  very quickly.
- In the future the collector must become much more advanced. Plan for an
  incremental or generational collector.
- The collector must be callable from Lua code. Lua code must be able to
  start a collection, change the parameters, and read the statistics.
- The GC interface (`gc.h`) is the boundary. Change the collector behind
  this interface. Do not let the rest of the VM see the internals.

### Every collection phase costs about the same per object, and the object order is why

Instrumenting each phase of `gcCollect` on the churn workload (30 collections,
600k objects, 0.18s wall) gives, in milliseconds over the whole run:

| phase | ms | share of the run |
|---|---|---|
| heap-set build (inserts) | 18.6 | 10% |
| mark from roots | 4.6 | 3% |
| conservative C-stack scan | 3.6 | 2% |
| sweep hooks (weak intern table) | 11.7 | 7% |
| dead-finalized-cdata pass | 17.9 | 10% |
| sweep | 19.4 | 11% |

Two things follow, and both close off an obvious-looking optimization.

**Do not gate the dead-finalized-cdata pass on "has a finalizer ever been
armed".** That was tried (a counter bumped in `ffi.gc`) and saved 0.6ms. The
count is nonzero in every program that uses the JIT at all, because the JIT
arms finalizers on its own mapped pages. A useful gate would have to track
live finalized cdata specifically, which is a list to maintain, not a flag.

**The phases are all ~20-30ns per object, and that number is a memory-latency
figure, not an algorithmic one.** The heap is a singly linked list built by
prepending each new object, and freed objects are recycled through per-class
free lists, so the list's order has almost nothing to do with address order.
Every one of these passes therefore walks a list of scattered addresses, and
each object it touches is a likely cache miss. Nothing about the loops is
wasteful — they do one or two predictable things per object.

Address ordering looked like the answer and is not. The list really is
unordered — measuring adjacent pairs, 60.7% are inversions — so relinking it
in address order after each sweep was implemented and measured. It does help
one pass and hurts another:

| phase (ms over 30 collections) | list order | address order |
|---|---|---|
| membership-set build | 18.6 | **17.0** |
| mark from roots | 4.6 | 4.7 |
| conservative C-stack scan | 3.6 | 4.9 |
| weak intern-table hook | 11.7 | 11.5 |
| finalized-cdata pass | 17.9 | 28.7 |
| sweep | 19.4 | **37.8** |
| sort | — | 9.1 |
| **total** | **75.8** | **113.7** |

The sweep roughly doubles. The reason is that the list's prepend order is
*allocation* order, and the arena bumps forward, so consecutive list entries
are usually consecutive arena memory: the sweep's per-object work — the
kind switch and the free-list push — already runs over mostly-sequential
memory. Sorting by address discards that to buy locality for a read-only pass
that needed it less. The passes are not independent either; they share the
same objects, so improving one pass's locality can destroy another's.

So the honest conclusion after three rounds of collector work: the per-pass
constant factors are done, address ordering is a measured loss, and the
remaining lever is reducing the *number* of objects a collection touches — a
generational collector. That is a real design, not a tuning change, and it
should be scoped as one.

### A weak table needs a dense index of what it still holds

Making the intern table weak fixed a 24x memory blowup, but left a cost that
only shows up under churn. The table's capacity is sized for the *peak* set of
distinct strings ever interned and does not grow back down (sizing it by the
live set instead would just re-double it on the next round), so a churn
workload sits at 131k slots while holding ~20k live strings. Every collection
then scanned all 131k slots to count the ~20k live ones — a full pass over the
table to learn almost nothing.

Keeping a dense `Str **` list of the occupied slots, parallel to the table,
makes that count O(occupied) instead of O(capacity). Entries removed from the
table become holes in the list and are compacted during a rehash. On the churn
workload this is 1,214M -> 1,198M instructions and 0.20s -> 0.18s wall, at
about 0.9 MB of extra residency for the list itself.

The same lesson as the heap-set entry above, in a different structure: when a
hash table is sized for a peak and swept often, do not let a per-collection
pass iterate its capacity. Iterate what it holds.

### Residency is governed by how much garbage is *held*, and holding less is also faster

The one dial on peak memory for a mostly-garbage heap is the collection
threshold: everything allocated and not yet collected is resident. It is
tempting to raise that threshold to collect less often, because a collection
walks the whole heap. That reasoning is wrong for this collector, and
measuring it backwards was worth 42 MB.

A collection costs a walk of every heap object, live or dead, so the total
cost of collecting over N allocations is `(N / threshold) * threshold` —
independent of the threshold. What the threshold actually changes is how well
the heap fits in cache. Measured on the string-churn workload:

| threshold multiplier | peak RSS | wall |
|---|---|---|
| 6 | 54 MB | 0.29 s |
| 1 | 11.7 MB | 0.20 s |

So the smaller heap is both smaller and faster. The curve was checked at 1, 2,
3, 4, 6, 8, 16 and 32; residency tracks the multiplier and time is flat below
3. LuaJIT sits at 6.1 MB on the same workload, so a multiplier of 1 is what
closes a 9x gap to 1.9x.

The one exception measured was `closures` (7.4 ms at 6, 11.0 ms at 1): it
allocates ~300k objects and keeps ~2.6k, so a low threshold makes it collect
three times instead of once and pay the per-collection fixed cost three times.
That is a real cost and it was accepted deliberately, because peak memory is
the stated goal and 11.0 ms is still only 1.2x LuaJIT on that benchmark.

The lesson generalizes: before tuning the threshold, measure whether a
collection's cost scales with the live set or with the heap. For this
collector it scales with the heap, which inverts the usual intuition.

### A constant operand never needs a second look

The same read-the-disassembly method found a much bigger redundancy than the
per-register guard. `ADDK`/`SUBK`/`MULK`/`MODK` load their constant operand from
the consts blob and then guard that it is a number, with the same five
instructions a register guard costs. **The consts blob is immutable for the life
of the compiled code**, so that check cannot change its answer between
iterations — and it sat inside the loop, re-running on every pass.

Hoisting it to the region entry validates each constant once per region
invocation instead of once per iteration. The loop head is a jump target and the
back edge re-enters it, so leaving the check at the use site is exactly the wrong
place for an invariant. A constant that is not a number bails at the entry,
before any iteration runs, which is the same observable behaviour.

       instructions        before          after
       loops            550,257,032     450,210,958   -18.2%
       tables           339,229,780     329,217,540    -2.9%
       fib              614,259,247     614,268,235    ~0%
       methods        1,164,811,560   1,154,711,442    -0.9%

`loops` wall time 39.7ms -> 32.4ms. Together with the register-tracking win above
that is 44.9ms -> 32.4ms on this benchmark, and its ratio against LuaJIT goes
from 3.99x to 2.90x.

The general rule this and the two sections above share: **when the generator
emits a check inside a loop for something that cannot change within the region,
that check belongs at the region entry.** The jump-target clearing rule that
makes the register tracking sound is also what identifies the loop head, which
is the only place an invariant check needs to run.

### The numeric-for state is numeric at the loop head on every arrival

The counter of a numeric for is the most-read value in the loop, and it was
being guarded once per use per iteration. It does not need guarding at all.

FPREP validates and coerces the counter, limit and step on entry to every
iteration. If the body never writes them -- which `opWrites` already proves,
because the FLOOP's own guards depend on the same fact -- then FLOOP's
`counter = counter + step` is a numeric operation on numerics, so all three are
numeric again at the loop head. They can be marked numeric there, right after
the jump-target clear, and the guards on every use in the body disappear.

This was attempted once before and measured as no change; the cause was scoping.
The analysis reads `opWrites`, which is defined partway down `compileProto`, and
placing the block above it made it a nil call -- the same "used before defined"
error that had already cost two rounds. Verified this time by dumping the
emitted code and watching the guard count fall.

       instructions        before          after
       loops            450,210,958     400,158,145   -11.1%

`loops` wall time 32.4ms -> 30.0ms. Cumulative for the three JIT changes in this
run of rounds: 600,321,383 -> 400,158,145 instructions (-33%), 44.9ms -> 30.0ms,
and the ratio against LuaJIT goes 3.99x -> 2.69x.

### Most compiled regions contain no C call at all, which is what makes register caching viable

Measured by dumping the emitted code and counting `call` instructions:

| compiled chunk | calls | size |
|---|---|---|
| a numeric for loop | **0** | 664 B |
| `fib` (recursive) | 2 | 661 B |
| `tables` (table build) | 1 | 1046 B |
| `methods` (method calls) | 4 | 923 B |

This matters for any optimisation that wants to hold a value in a register
across ops. Every XMM register and five of the GP registers are caller-saved
under SysV, so a C call destroys them; that constraint is what makes the
scratch budget four. But a numeric loop region — the shape that matters most for
the arithmetic benchmarks — issues no call at all, so its xmm0-xmm3 are stable
for the region's whole body.

A general implementation still has to clear any such tracking at a call, and the
generator emits calls from a dozen places (`jitRtCall`, `jitRtGettab`, the
runtime helpers, the inlined foreign calls, `CLOSURE`, `SETLIST`), so it cannot
simply assume the property. The honest scope is either to track calls centrally
(funnel `m:call` through the generator) or to restrict the optimisation to
regions the pre-scan proves call-free, which is cheap: the same pre-scan that
hoists the constant guards can walk the ops and answer it.

The prize, from the same dump: `% 7` compiles as store-to-slot then two
independent reloads of that slot, and the FLOOP's compare reloads the counter it
just wrote. Four of the fifteen XMM memory operations in that loop are reloads
of a value already in a register, about 20% of the loop body.

### A register cache in the generator is a two-way invariant, and two attempts got it wrong

Following the numeric-register and constant-guard wins, the next redundancy is
real and measured: `% 7` compiles as a store to its slot followed by a reload of
that slot, and four of the fifteen XMM memory operations in that loop are
reloads of a value already in a register.

Caching slot values in XMM registers was implemented twice and reverted twice.
Both versions stored a `slot -> register` map and got a wrong value out of it,
and the reason is the same in both: **the map is not the invariant**.  A
register holds one value at a time, so the property that actually matters is
ownership in both directions:

- a register gaining a value must release the slot it used to hold, because that
  slot's value is no longer anywhere;
- storing a register to a slot must release any *other* register that claimed
  that slot, because that register is now stale.

The first version kept only `slot -> register` and so handed back a register
that had since been given a different value. The second added `reg -> slot` but
dropped the reverse entry without releasing the slot, so a stale `slot -> reg`
survived and produced a wrong result in `a * 2 + b` (and an infinite loop in the
jit suite). Both passed a simple loop and failed on the second op.

The lesson is not "this is impossible" -- with one ownership helper that
releases both directions on every assignment it should work -- but that a cache
in a code generator is a global invariant that every emitted instruction
participates in. The blunt alternative used here (drop the whole cache on any op
that writes a slot) is sound but gives up the reuse the optimisation exists for.
Any future attempt should write the ownership helper first, prove it against
`a * 2 + b` specifically, and verify by dumping the emitted code before trusting
an instruction-count delta.

### ...and the general case is simpler than the special ones

The `want == 1` path above was written as a special case, with `want == 2` added
as a second one. Two branches is worse than none: the slots descend in memory,
so the range the caller reserved is simply `[&slotA[1-want], &slotA[0]]`, and
handing the callee that base covers every small `want` with one line:

    int got = callDispatch(fn, args, nargs, slotA + 1 - want, want);
    for (int j = got; j < want; j++) slotA[-j] = NIL;

That replaced both special cases, and is marginally faster than either
(206,654,343 vs 210,654,186 instructions on the two-result loop below).

**A methodology note, because it nearly cost this change.** None of the seven
benchmarks exercise a two-result call in a hot loop, so the `want == 2` branch
measured as *exactly zero* on every one of them — and the honest reading of that
is "unmeasured", not "worthless". An isolated loop (`local a, b = two()` a
million times) puts it at 226,653,199 -> 206,654,343 instructions, an 8.8% cut
on that shape. The benchmark suite is a filter, not an oracle: a change that is
flat across it may still be a win, and the way to tell is to construct the shape
the change targets. The same applies in reverse — `methods` has been in that
suite since the start and turned out to be measuring loop-invariant strength.

### The single-result call writes its result once

The commonest call shape in Lua is one result in a fixed slot (`s = s + f(x)`).
`jitRtCall` still marshalled it through a buffer and copied it out, because the
multi-result case needs a buffer (the callee may write more than the caller
asked for) and both cases shared one path.

`want == 1` now hands `callDispatch` the caller's slot directly, so the callee
writes the result once.  Removing a copy is the kind of change this file's
section on the JIT distinguishes from relocating work, and unlike the two
call-path shortcuts that were reverted, it does not add instructions anywhere:

| | before | after |
|---|---|---|
| fib | 613,850,837 | **595,003,583** (-3.1%) |
| closures | 131,326,721 | **128,530,343** (-2.1%) |
| trivial-call loop | 416,972,257 | **402,972,619** (-3.4%) |
| methods | 1,152,801,942 | 1,146,815,490 (-0.5%) |
| loops | 389,796,459 | unchanged (its calls are already `want` = 2) |

The padding rule is unchanged and still load-bearing: a callee returning fewer
results than `want` must leave nil in the remaining slots, which for `want == 1`
is the explicit `if (got < 1) *slotA = NIL`.

### The native-call path costs more per call than the JIT one

Isolating a native call the same way (`s = s + math.abs(-i)` against the same
loop without it, 2M iterations each) gives **~354 instructions per call** —
*higher* than the ~183 measured for a JIT-compiled callee above, even though a
native call sets up no frame and copies no registers.

That is the useful number: it isolates the C boundary itself. `jitRtCall`,
`callDispatch`, `call`'s kind ladder and the native dispatch together are the
dominant part of both figures, and the JIT callee's extra ~50-instruction
prologue and argument marshalling are a minority of its cost. So the calling
convention is worth attacking where the boundary is, not where the generated
code is.

A signature-specialised fast path for the common native shapes (one number in,
one number out) would shave a few instructions off the 354, but the ladder is
already only a handful of compares per call and the rest is the call itself.
Both call paths want the same structural change, and it is the one described in
the section above.

### What a call costs, and why the fix is not a shortcut

Isolating a trivial call (`s = s + leaf(i)` against the same loop without it,
2M iterations each) gives **~183 instructions per call**. The pieces:

- the generated prologue/epilogue: push rbp, five callee-saved pushes, frame
  reservation, five moves of the calling-convention registers (`rbx`, `r12`-
  `r15`), the QNAN tag materialisation, the 0.0 slot, and one load per
  register the function touches — about 50 instructions before any work;
- the C boundary: `jitRtCall` decides the callee is compiled, calls
  `callDispatch` -> `callJit` -> `jitRunCode`, which is an indirect call
  through a function pointer plus three C frames;
- argument marshalling: the generated frame's slots descend in memory
  (`slot(r) = -(SAVED + 8*(r+1))`) while C wants an ascending array, so every
  call copies its arguments into a scratch buffer and its results back.

Two attempts at shortcuts inside this path both measured *worse* (inlining the
table guards: +1.1%; marshalling dynamic calls in the frame instead of the
pool: +1.1%). They relocate work rather than remove it, which is the distinction
the JIT section above draws.

The structural obstacle is the third bullet. LuaJIT can call compiled code
directly because its frames are laid out so a caller's registers *are* a
callee's argument array; here they run the other way, so the copy is inherent to
the convention rather than to any one function. Removing it means changing the
slot layout and every hardcoded offset that depends on it — `slot()` itself, the
region OSR entry which copies the interpreter's register array in, and the
`_Static_assert`s in vm/value.h that pin the table layout. That is a round's
work with a real chance of a subtle break, and it should be started as one
rather than bolted onto the tail of another.

Not attempted here. `fib` sits at 6.99x LuaJIT with 47% of it in this path, so
it remains the largest measured gap.

### Instruction counts against LuaJIT, per benchmark

Wall time is too noisy to rank the work; instruction counts are not. Measured
with `perf stat -e instructions:u`:

| benchmark | lj | LuaJIT | ratio |
|---|---|---|---|
| closures | 131,323,623 | 126,873,643 | 1.04x |
| type | 523,816,835 | 249,925,069 | 2.10x |
| loops | 389,796,459 | 120,869,108 | 3.23x |
| strings | 60,275,140 | 11,060,750 | 5.45x |
| tables | 314,334,518 | 55,025,114 | 5.71x |
| fib | 613,850,886 | 87,784,824 | 6.99x |

This is the honest ranking, and it disagrees with the wall-clock table in one
important place.

**`methods` is not a useful target.** It reports ~230x, but for 500k iterations
LuaJIT retires only 3,152,436 instructions — about 6 per iteration, for a loop
that allocates a table, makes two method calls and does four field reads. `p`,
`q` and all their fields are loop-invariant, so LuaJIT hoists essentially the
whole iteration away; the result is still correct (both engines print 18000000),
which is why the harness's cross-check passes. Measuring against a number that
is mostly loop-invariant strength tells you nothing about which of our costs to
attack, and the 230x has been quoted in this file as a gap to close since round
11. It should not have been.

**`fib` is the real call-overhead target.** 47% of it is `jitRtCall` +
`callJit`, and it works out to about 227 instructions per recursive call against
LuaJIT's ~32. Every JIT-to-JIT call crosses into C, marshals arguments into
buffers, and comes back. Closing that needs a direct compiled-to-compiled
calling convention rather than shortcuts inside the existing one — and two
attempts at the latter (inlining the guards; marshalling dynamic calls in the
frame) both measured *worse*, because they relocate work instead of removing it.

### The helper traffic is not spread out; it is two benchmarks

Counting the runtime-helper invocations per benchmark settles where call overhead
comes from:

| benchmark | `jitRtGettab` | `jitRtSettab` | `jitRtCall` |
|---|---|---|---|
| fib | 0 | 0 | 2,692,456 |
| loops | 0 | 0 | 0 |
| closures | 0 | 0 | 399,772 |
| methods | **5,999,328** | 0 | 1,999,776 |
| strings | 20 | 0 | 4,954 |
| tables | 0 | 0 | 0 |
| type | **1,428,531** | 0 | 0 |

So the aggregate profile's "jitRtGettab 10.8%" is **entirely** `methods` plus
`type`, and its "jitRtCall 10.6%" is `fib`, `methods` and `closures`. The
table-heavy benchmark (`tables`) makes no helper call at all for its stores --
`emitFastSetTab` covers it -- and `loops` makes none for anything.

Two things follow. First, the interesting helper optimisation is narrower than
the aggregate profile suggests: it is the method-call lookup path, and nothing
else. Second, a change that helps `methods` is worth about ten times as much as
an equally-sized change anywhere else, which is worth knowing before spending a
round on a broad mechanism.

`methods` remains the outlier at ~230x LuaJIT while everything else is 1.2x to
2.7x. Its 6.0M GETTAB calls are the shape measured against in the sections
above, where inlining the guards made things *worse* by 1.1% -- so the remaining
idea there is to remove lookups rather than speed them up.

### Debugging the generator: the embedded copy has no io, os or print

A practical obstacle worth recording, because it cost a round. The generator is
compiled into the VM twice over: the version `require("lj.jit.codegen")` loads
on the host toolchain, and an embedded copy that `just build` bakes into
`vm/target/jit.s` for the VM to run. **The embedded copy has no `io`, no `os`,
and no `print`** — in fact `print` is nil, so writing to it raises a nil-call
error at compile time, and `io.stderr` raises "attempt to index a nil value".

The consequence is that a `print` used to trace code generation compiles and
runs perfectly on the host and then fails the `stdlib` build step with
`attempt to call a nil value`, several steps away from the edit. Do not
instrument the generator with stdio. Dump to a file from the assembler instead
(`asm`'s `resolve` is the right place, and it does have the VM's ffi), or run
the host copy directly through `luajit` with a `package.path` that maps `lj` to
`src`.

### A loop-invariant guard costs nothing to skip, but skipping it saved nothing

Following the guard-elimination win above, the next redundancy looked obvious in
the same disassembly: the back edge re-enters at the loop head, so a guard on a
register the body never writes re-executes on every iteration even though its
value cannot have changed. Hoisting such a guard to the loop head — emit it once
per entry, remember that it was emitted, and have the back edge jump past it —
is sound, and the analysis to find the registers already exists (`opWrites`,
which the FLOOP's own guards use).

Implemented and measured: **no change at all** (loops 550.30M vs 550.27M,
byte-identical emitted code, same guard count). The registers that analysis
proves invariant are not the ones being re-guarded on this path — the guards
that remain are on the loop state, which the FLOOP writes, and on the
temporaries of each op, which change every iteration. Reverted.

The honest reading is that on this generator, after the numeric-register
tracking landed, the guards that are left are all on values that genuinely can
change. Further guard work needs a different proof, not a different mechanism.

### Do not re-guard a value the run already proved numeric

The one place emitted code was genuinely redundant. `guardNum` emits seven
instructions — load the slot, copy it, mask the tag, compare, branch, and on
the failure path materialise the resume pc and jump.

The disassembly of a compiled numeric loop showed those seven instructions
repeated on *every* operand of *every* arithmetic op, once per iteration, even
for operands the loop prologue had already proved numeric. `sum = sum + (i*3)
% 7` guards `sum`, `i`, and the literals over and over, and each guard's
failure path is six more instructions that never execute but still occupy the
instruction cache.

Tracking which registers a straight-line run has already proved numeric, and
skipping a guard on one of them, removes the duplication. The property is
cleared at every jump target, which is enough to keep it sound with no dataflow
analysis: control can only arrive at a target from elsewhere, so nothing proven
before it survives. Writing to a register that was proven numeric is also safe
to leave alone, because every write site in the generator already guards its
own input — the tracking only ever suppresses a *second* check of the same
value.

       instructions        before          after
       loops            600,321,383     550,267,377   -8.3%
       fib              621,027,228     614,269,653   -1.1%
       methods        1,164,811,560   1,154,641,993   -0.9%
       tables           339,208,282     339,243,324   ~0%

and `loops` wall time 44.9ms -> 39.7ms with the emitted code for that loop
shrinking from 750 to 719 bytes.

This is the "removing work" shape the section below distinguishes from
relocating it, and it is the largest single win from the JIT side so far.
### The runtime helpers are not an obvious target: seven measured attempts, one gain

Recorded so the pattern is not rediscovered. Everything below was implemented,
passed all 1068 tests, and was reverted on measurement.

| attempt | result |
|---|---|
| inline hash probe for GETTAB/GETFIELD | **+1.1%** instructions |
| same, extended to a two-level `__index` path | **+21%** |
| size the heap membership set from the live set | 0% |
| generation stamp instead of clearing the membership set | **+0.5%** |
| gate the finalized-cdata pass on an "armed" counter | saved 0.6 ms of 490 |
| relink the heap in address order after each sweep | **+50%** collector time |
| marshal dynamic calls (`want < 0`) in the frame instead of the pool | **+1.1%** |
| dense index for the weak intern table | **-1.3%**, kept |

The common thread in the losses: they re-implement, in emitted code or in a
second copy, work that already exists once in optimizable C. The helper's
`gettabFast` is compiled C that the optimizer can schedule; the emitted
equivalent is a fixed instruction sequence that cannot be. Moving work from C
into generated code only wins when it removes a *cost* rather than a *call*,
and a call into a small, hot, non-virtual C function is nearly free.

That is why the last one works: the dense intern index does not move work, it
removes a scan that was O(table capacity) and turned it into O(entries). The
distinction to carry forward is **removing work** versus **relocating it**.
## Rules for the interpreter

### The per-op profiler check costs 11% of interpreted execution

Measured on a numeric for loop (20M iterations, `LJ_NOJIT=1`, `perf stat -e
instructions:u`):

| build | instructions |
|---|---|
| as shipped | 2,728,110,900 |
| `profExec` compiled out (`if (0)`) | 2,428,007,900 |
| `__builtin_expect(profEnabled, 0)` | 2,828,187,600 |

`NEXT()` calls `profExec(p, i[0], CURPC)` at every dispatch, and `profExec`
begins `if (profEnabled)`. `profEnabled` is a plain `int` in prof.c, so the
compiler cannot fold it away and emits a load plus a test-and-branch at **every
op of every handler**, inlined at 46 dispatch sites. That is about 2.1
instructions per executed op, or 11% of the loop.

Two things this rules out. Hinting the branch does not help — `expect(0)`
measured **worse** by 3.7%, because the branch is already perfectly predicted
and the hint only changes code layout. And the cost is not the branch but the
fact that it sits in an `if` at all: it is a load of a mutable global in the
hottest loop in the VM.

The fix is to not have the check on the hot path, which means two dispatch
paths: the handlers are wrapped in a macro and instantiated twice, once with a
`NEXT` that profiles and once with a `NEXT` that does not, and the entry chooses
between them on `profEnabled`. That is mechanical but it touches all 46 handlers
and their labels, and the labels collide unless the macro parameterises them or
the second instantiation renames them, so it wants a round of its own rather
than the tail of one.

### ...but the constant it compares against should not be built per iteration

The compare sequence has to stay, and the three-way reasoning above is why. The
*operand* is what was wasteful: `zero3()` built 0.0 from scratch (xor, cvtsi2sd)
on every FLOOP and FPREP, when a constant only has to be written once.

It now lives in a frame slot filled in the prologue, and `zero3` is a single
`loadsd`. The compare is byte-for-byte what it was, so the NaN arm and both
step arms are untouched — which is exactly the property the failed rewrite
lacked.

The slot costs a store in the prologue, so it is allocated only for a chunk that
actually contains a for op (`usesFor`, decided by scanning the range up front);
without that, `fib` — which has no for loop and calls the prologue 2.7M times —
paid for it:

| | before | after |
|---|---|---|
| loops | 399,770,014 | **389,796,415** (-2.5%) |
| tables | 318,286,622 | **314,334,254** (-1.2%) |
| fib | 613,836,392 | 613,850,770 (flat once conditional) |
| churn | 1,197,627,897 | 1,195,662,177 (-0.2%) |

### Rewriting the for-loop compare is not a drop-in: `jp`/`jb` is not a sign test

`zero3()` materialises 0.0 into xmm3 so the FLOOP and FPREP can compare the step
against zero — five instructions per loop iteration (xor, cvtsi2sd, ucomisd and
the two branches that consume it) for a constant. Replacing it with a sign-bit
test looked like a clean win: `movq r10, xmm1; test r10, r10; js negative` reads
the double's top bit directly, which is exactly what the sign is.

It is not equivalent, and the failure is subtle enough to be worth recording.
The original is:

    zero3(); ucomisd xmm1, xmm3; jp fpp; jb fpn

`ucomisd` on a *NaN* sets ZF=PF=CF=1, so `jp` takes the positive-step path. On a
negative step it sets CF=1 only, so `jp` falls through and `jb` takes the
negative path. A sign test gets the NaN case right (positive NaN has the sign
bit clear) but it is not a rewrite of that pair — the two paths then run
*different* comparisons (`ja` on the positive side, `jb` on the negative), and
getting the boundary case wrong does not crash or misreport: it makes an empty
range loop forever, or a negative-step loop never run at all.

Measured before the rewrite: `for i = 10, 1, -2` returned 0 instead of 30, and
`for i = 1, 3, -1` (an empty range) hung. Both were caught by
`tests/jit.test.lua`, which is why that test exists in the shape it does.

The `movq` instruction added to the assembler for this is correct — verified
against gcc's encoding (`movq rax, xmm0` is `f3 48 0f 7e c0`) and against the
disassembler — and is worth keeping available. The loop rewrite is what failed.

Reverted. The lesson generalises to any rewrite of these compares: `jp`/`jb` is
a three-way classification (NaN, negative, otherwise), not a boolean, and a
replacement has to reproduce all three arms rather than the two that look
obvious.

### The traceback position is a pointer, not an index

The same pass over `NEXT()` found a second per-op cost. The traceback frame
stores where the interpreter currently is, and the handlers wrote
`ef.pc = CURPC` — 22 sites — where `CURPC` is `(i - code) / 4`, an index into
the line and column tables.

That conversion is arithmetic at every op, and it is only needed when an
uncaught error actually prints. Storing the code pointer the interpreter already
has, `ef.ip = i`, is a plain store, and the index is derived once per frame
inside the traceback report. Measured:

| (`LJ_NOJIT=1`) | after the profiler gate | after this |
|---|---|---|
| numeric loop, 20M iters | 2,428,007,900 | 2,387,914,900 |
| loops | 1,418,158,901 | 1,398,060,204 |
| fib | 1,008,103,757 | 981,052,099 |
| tables | 515,336,427 | 497,157,095 |

Together with the profiler gate that is **fib -8.4%, tables -11.1%** of
interpreted execution. Nothing observable changed: `throwValue` still prints the
same source positions, and the 1068 tests pass.

The general shape, third instance now: **work done per op that is only needed
when something exceptional happens belongs on the exceptional path.** The
profiler gate and this store were both in the dispatch loop for a report that is
printed at most once, if ever.

### The fix: compile the gate out, and keep the report working

`profExec` is now a no-op unless the translation unit defines
`LJ_PROFILE_BUILD`, so every `NEXT()` in the interpreter folds the call away.
That recovers the 11% measured above, and it holds across the suite:

| benchmark (`LJ_NOJIT=1`) | before | after |
|---|---|---|
| loops | 1,578,269,174 | 1,418,158,901 (-10.1%) |
| fib | 1,071,520,514 | 1,008,103,757 (-5.9%) |
| tables | 559,542,038 | 515,336,427 (-7.9%) |
| churn | 1,350,313,588 | 1,330,887,495 (-1.4%) |

What made this safe to do is that the profiler does not depend on the per-op
counts for the thing it is actually used for. `profRegion` — called once when a
JIT region retires, not per op — attributes every op in the region across all
its iterations itself, so the report's op breakdown and hot-path map are
complete for JIT-compiled code without the per-op gate. Only interpretation is
attributed by the gate, and that is the part a rebuild with
`-DLJ_PROFILE_BUILD` recovers.

`__builtin_expect(profEnabled, 0)` was measured as an alternative and is
**3.7% worse** than leaving the check alone: the branch is already predicted
perfectly, so the hint only disturbs the layout.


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
