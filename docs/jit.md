# lj — JIT plan

This document is the plan for the JIT compiler of lj.
Read `docs/rationale.md` first.
The JIT is written in Lua. Only the parts that Lua cannot do are in C.

## Status

- **Done: the assembler.** `src/asm/init.lua` emits x86-64 machine code.
  It is standalone and has no dependencies. `tests/asm.test.lua` checks
  every encoding against known bytes and executes generated code.
- **Done: calling machine code.** `ffi.fn(args, ret)` makes a
  function-pointer type. Calling the type with a code pointer (a ptr
  cdata or a raw address) returns a callable function. With `mmap`,
  `mprotect`, and `ffi.copy`, machine code becomes callable with no new
  C for the copying. See the test "a function type called with a code
  pointer calls machine code" in `tests/ffi.test.lua`.
- **Done: the compiler from bytecode to machine code, for leaf
  arithmetic.** Stage 2 below is implemented: `jit.compile(src)`
  compiles a chunk to machine code.
- **Done: loops.** JMP, JF, NOT, EQ (lj's bit equality), LT, and the
  FPREP/FLOOP numeric-for pair compile, including boolean and nil
  constants. Number guards bail out to the interpreter, which re-runs
  the whole call; the subset has no side effects, so that is always
  exact — including the NaN cases of the for-loop step test.
- **Done: foreign calls.** A call to a bound foreign function whose
  arguments and result are all f64 compiles to a bare SysV call to its
  address: `math.floor(x)` is a guard, one `movsd`, and one `call` to
  libc. The callee chain (`math.floor`) is resolved through the current
  globals at compile time; a shadowed global resolves to a non-FFun and
  is a compile error, never a wrong call. `ffi.addr(x)` (new) lets the
  Lua-side compiler read the FFun's signature and entry point.
  The three shapes a callee actually arrives in are traced — `_G[K]`,
  `upvalue(k)[K]`, and a bare `upvalue(k)`, plus the `MOVE` the compiler
  inserts when the callee is a local — and a bare-upvalue callee is
  *checked* against the resolved FFun rather than trusted, because the
  region is shared by every closure of its proto. When the region is
  sealed (nothing in it can run Lua) that check moves to the prologue.
  See "Where that leaves the call" below for what this costs now.
- **Done: the compilation counter.** `jit.watch(src, n)` interprets a
  chunk for n calls, then compiles it. A chunk that fails to compile
  stays interpreted.
- **Done: calls to Lua closures.** A static call wanting one result whose
  callee turns out to be the closure this frame is running as goes straight
  to this function's own entry point (`call rel32`) with no C involved; every
  other callee goes through `jitRtCall`, which does the recognition itself.
  `fib` — nothing but compiled-to-compiled calls — is 41.4% fewer
  instructions for it, and at parity with LuaJIT. See "A call to itself is
  one compare, and general call inlining is not" for why inlining the
  general case lost by 23%.
- **Done: automatic hot compilation.** Every proto carries a hot counter
  (`calls`) and the compiled values (`jit`, `region`) shared by all its
  closures (the generated code reads upvalues through the calling closure,
  so the machine code is closure-independent). `call()` counts calls; a
  numeric for-loop's back-edge counts loop iterations. When the counter
  crosses the threshold (`LJ_JIT_HOT`, default 56), the VM hands the
  closure to the Lua-side jit (`jit._hot` for the whole chunk,
  `jit._hotloop` for a hot loop), which compiles it or blacklists it.
  `jit.on()`/`jit.off()` turn the counters and machine-code dispatch on
  and off (`LJ_NOJIT` starts it off); with the jit off, compiled functions
  run their interpreted fallback.
- **Done: hot loops (on-stack replacement).** A hot for-loop compiles
  into a *region*: machine code for just the FPREP..FLOOP range, entered
  from the interpreter on the back-edge. The region loads the registers
  it touches from the interpreter's frame, runs the loop to completion,
  writes them back, and returns the continuation pc — so ops outside the
  loop need no jit support. A guard failure writes the registers back and
  returns the op to resume at, and the interpreter continues exactly
  there; the failing op itself is pure (guards sit on arithmetic), so
  nothing is re-run and side effects are never duplicated. When the loop
  body provably never writes the for-loop state, the FLOOP's per-iteration
  number guards are dropped (the FPREP validated them at entry).
- **Done: runtime calls.** The ops that need VM services — GETTAB,
  SETTAB, NEWTAB, CONCAT, LEN, string constants, and static-arity CALL —
  compile to bare SysV calls into the interpreter's own C helpers (the
  `jitRt*` functions in `vm/interp.c`, which the interpreter's op cases
  also call, so the two never drift apart). The VM publishes the helper
  addresses through the `jit.rt()` native as pointer cdata; the Lua-side
  codegen bakes them in as immediates. The helpers allocate, intern
  strings, set globals (slot 0 is initialized from the VM's globals table
  at entry), and run metamethods; a collection triggered under a helper
  stays safe because the GC scans the C stack conservatively and the
  generated code's register slots live in an ordinary stack frame on it.
  Regions allow all of these (the exact-bail resume keeps their side
  effects), except dynamic-arity CALL/VARARG (the frame top a region
  cannot observe), CLOSURE, and SETUPV. GETTAB/SETTAB on dense array keys
  additionally compile to inline fast paths: the isObj/kind/array-key
  checks and the store or load run directly, falling back to the helper
  on any miss (a metatable, a sparse key, a missing slot, array growth).
  In a region, the tag and kind checks of a table the loop only reads move
  to the prologue -- once per entry, not once per access -- because a
  table's kind cannot change while the loop runs.  Its flags and its
  metatable can (Lua sets them), so those checks stay where they are.
- **Not done: everything else.** Keeping values in registers across ops
  instead of loading and storing the frame, general (not just
  self-) call inlining, and deoptimization are stage 4.  See "Where the
  frame traffic actually is" for the measurement that ranks them.

## The shape of the JIT

The JIT is a method JIT, not a tracing JIT. A tracing JIT is faster but
much larger. The plan has four stages. Each stage is useful on its own.

### Stage 1: call machine code from Lua (done)

`ffi.fn(args, ret)` is a function-pointer type. Calling the type with a
code pointer returns a callable function; the call goes through the FFI
trampoline. Executable memory comes from libc (`mmap` + `mprotect`) and
the code is copied with `ffi.copy`. The JIT module wraps these steps in
one place, including a finalizer that `munmap`s when the function dies.

### Stage 2: leaf functions on doubles (done, preliminary)

`src/jit/` compiles the smallest useful subset: chunks that only
do arithmetic on numbers and return. No calls, no loops, no tables, no
strings. The supported ops are MOVE, LOADK of number constants, VARARG
with a fixed count, ADD/SUB/MUL/DIV, UNM, and RET with a fixed count;
anything else is a compile error until a later stage covers it.

`jit.compile(src)` takes chunk source (or an ljbc image, which `loadbc`
produces) and returns a callable value: a struct cdata with the layout

```
code      ptr    machine code entry
fallback  ptr    the interpreted closure, as a raw Value (GC-traced)
consts    ptr    the constant Values the code loads
calls     i64    how often the machine code ran (written by the VM)
bails     i64    how often it bailed out (written by the VM)
```

The first `ffi.jitbind(fn, closure)` call registers the struct type with
the VM and stores the fallback closure. From then on `call()` dispatches
this type straight to the machine code — no ffi trampoline, no Value
marshalling — and the GC traces the fallback slot.

Calling convention between the VM and generated code (SysV):

- In: `rdi` = pointer to the argument Values, `esi` = the argument
  count, `rdx` = pointer to the result Value slot, `rcx` = the constant
  Values (8 bytes each, indexed like LOADK). The prologue moves these
  into callee-saved registers (r13, r14, rbx, r12) so inlined foreign
  calls may clobber the argument registers freely; r15 holds the QNAN
  tag.
- Each argument Value that the code loads is checked for the number tag
  (`(v & QNAN) == QNAN` is not a number). A non-number argument exits
  to the interpreter (see below). Too few arguments bail too; the
  interpreter pads with nil and raises the proper error.
- A number's Value bits are the double itself, so slots and constants
  load straight into xmm registers and results need no tagging. The
  current codegen keeps every register in a stack slot; keeping values
  in xmm across ops is a later refinement.
- Out: `rax` = the number of results written, or -1 on bailout.

Bailout: when a guard fails, the generated code returns -1. The VM then
calls the fallback closure, so results — including errors — always match
the interpreter. A function whose bail count passes 16 is blacklisted:
the VM stops entering the machine code and the function stays in the
interpreter. One bailout mechanism serves every later stage.

The code and its constants live on one mmap'd page (RW, then mprotect
RX). A finalizer on the struct cdata munmaps the page when the function
dies; the finalizer closure is also what keeps the page alive.

### Stage 3: loops and native calls (mostly done)

- Compile `for` loops and `while` loops: labels and conditional jumps on
  number compares (`ucomisd`). **Done.**
- Foreign calls compile to bare machine-code calls. **Done** for
  all-f64 signatures, which covers lj's whole math library (the stdlib's
  `math.floor` & co. are `ffi.fn`-bound libc functions). Remaining:
  integer/pointer signatures (needs marshalling beyond xmm registers),
  and the hot C natives `string.byte`, `string.char`, `type` — these
  need VM services (string results, allocation), so they land with
  stage 4's runtime calls. A further refinement: recognize specific
  functions (`floor` → one `roundsd`, `sqrt` → `sqrtsd`) instead of
  calling libc.

### The inlined foreign call has no glue, and that is confirmed

A compiled call to a bound C function is a bare `call` to its address.  The
emitted code marshals straight into the SysV argument registers and boxes the
result as a plain move, so there is no trampoline, no `Value` marshalling
buffer and no C helper frame anywhere on the path — `ffiCall`, `callForeign`
and `ffiMarshal` are all bypassed.  Verified on the emitted bytes, not
inferred: a loop calling `libc.floor(i * 1.5)` and `libc.strlen("hello,
world")` compiles to a `movsd` into `xmm0`, a `movabs r11, <address>` and
`call r11`, with the f64 result left in `xmm0` for the next op.

`perf record` on that loop shows both callees inside `libc.so.6`
(`__floor_sse41`, `__strlen_avx2`) and no `ffiCall` frame at all, which is
what "no glue" means in a profile: the samples that are not in generated code
are in the callee.

What that paragraph did **not** say is that the call below it went through the
generic runtime helper — it did not inline at all.  The shapes `traceCall`
recognised were not the shape the language produces for a module-local C
function, so `acc = acc + floor(i * 1.5)` and `acc = acc + M.f(i * 1.5)` were
compiling to `jitRtCall` once per iteration while the disassembly above was
taken from a case the tracer did match.  Two earlier attempts at hoisting the
marshalling checks measured flat and were reverted rather than kept as dead
weight:

1. **Interning each string constant once at entry** rather than per use
   (188.06M instructions either way).  The operand is an upvalue value, not a
   `LOADK`, so nothing was being interned per iteration.
2. **Hoisting the object/kind walk for a loop-invariant operand** — the
   register is one the loop body never writes, so its type cannot change and
   the walk could run once at region entry.  It never fired, because the
   property was only computed for regions and the workload compiled as a whole
   function.  A whole-function compile has no entry point inside the loop to
   hoist to.

Both were fixing the wrong thing.  The marshalling checks were not what the
loop was paying for; the missing trace shape was.  It and the guard work that
follows are measured below.

### What a compiled call actually costs, instruction by instruction

Disassembling what the JIT emits for `acc = acc + libc.floor(i * 1.5)` inside a
loop makes the target concrete.  One iteration, from the loop head:

```
mov    rax,[rbp-0x40]        ; i
mov    r10,rax
and    r10,r15               ; guard: is i a number?      (4 instructions)
cmp    r10,r15
je     bail
mov    rax,[r12+0x10]        ; the 1.5 constant
mov    r10,rax
and    r10,r15               ; guard: is 1.5 a number?    (4 instructions)
cmp    r10,r15
je     bail
movsd  xmm1,[r12+0x10]
movsd  xmm0,[rbp-0x40]
mulsd  xmm0,xmm1
movsd  [rbp-0x60],xmm0
mov    rax,[rbp-0x60]
mov    r10,rax
and    r10,r15               ; guard: is the product a number?  (4)
cmp    r10,r15
je     bail
movsd  xmm0,[rbp-0x60]
mov    rax,0x1               ; al: live vector registers
movabs r11,<floor address>
call   r11                   ; <- the call itself.  Two instructions.
movsd  [rbp-0x58],xmm0       ; box the result: one move
```

The call is already seamless — `movabs` + `call`, straight into libc with the
argument in `xmm0` and the result left there.  What is not seamless is the five
surrounding `mov`/`and`/`cmp`/`je` groups: **thirteen instructions of number
guards for a two-instruction call**, and the third guard is on a product the
`mulsd` one instruction earlier had already made a number.  (This listing is
from a case that did inline — see the correction above.)

All three were removed, and the acceptance test above was met — but not before
finding out that the guards were not the main cost.

**The call was not being inlined at all.**  `traceCall` knew two shapes for a
callee reached through a table — `R[a] = _G[K]` and `R[a] = upvalue(k)[K]` — and
a bare `R[a] = upvalue(k)`, which is what `local floor = math.floor` followed by
`floor(x)` compiles to, matched neither.  Nor did the `MOVE` the compiler inserts
when the callee is a *local*: at a chunk's top level the same code is

```
GETFIELD R1, R2, K   ; R1 = _G.math.floor
MOVE     R7, R1      ; the call's base register
CALL     R7, ...
```

Every such call compiled to the generic `jitRtCall` helper — a full Lua call per
iteration, ~1460 instructions, fifty times what the inlined path needs.  The
emitted code was glue-free for the shapes it recognised; the shape the language
actually produces for a module-local C function was not among them.  Both
missing shapes are traced now, and the `MOVE` hops are followed.

**The proof set was never invalidated by a write.**  `numericReg` marked a
register numeric when an operand guard proved it, and nothing removed the mark,
so reusing a register for a non-number and then doing arithmetic on it skipped
the guard outright:

```lua
local s = 5
local q = s + 1     -- proves s numeric
s = "hi"            -- same register, not a number
local r = s + 1     -- guard skipped; the compiled chunk returned "hi"
```

An interpreted run raises `attempt to perform arithmetic on a non-number`; the
compiled chunk returned the string.  Proofs are now killed by whatever wrote the
register, at the end of the op, when the store has happened.

With the proofs sound, two things that were pure waste became visible:

- **Ops that cannot produce anything but a number now establish a proof** rather
  than only consuming one.  A compiled add, multiply, bitwise op or foreign call
  returning a double leaves a plain number in its target — reaching the next op
  proves it.  The guard on the product in `f(i * 1.5)` was checking a value
  `mulsd` had made one instruction earlier.
- **A region's loop-invariant registers are checked once, in its prologue.** The
  loop head is a jump target and jump targets clear the proof set, so the
  accumulator was re-proved every iteration — and it holds the loop's own
  previous result.  A register whose every write in the body is numeric-producing
  is a number everywhere in the body as soon as it is one on entry, so one check
  per region run settles it.  A failed check bails to the FPREP, which re-coerces
  the current loop state in place and falls through rather than restarting the
  loop (`vm/interp.c`).

And the callee check itself is latched in the prologue when the region is
*sealed* — no `SETUPV`, no `CLOSURE`, no op that can reach a metamethod, no
generic `CALL`, and no inlined call taking an `F_PTR` or `F_STR`.  The seal is
exact rather than hopeful: a C function can only call back into Lua through a
function pointer, and one can only arrive as an argument.  This is not merely an
optimisation — the region hangs off the `Proto`, not the closure, so a second
closure of the same proto reaches the same machine code with a different upvalue
value, and the check is what makes that correct.

### A region bail that does not report a resume pc

While verifying that every signature class inlines, one loop came back with
300015193 where the interpreter gives 300010000 — 34 extra iterations' worth of
accumulation.  The EQ emitter jumped straight to the bail label for its three
interpreter cases (a cdata operand compared by value, two tables where `__eq`
decides) instead of going through `bailAt`.  A region bail *must* leave the op
to resume at in `rax`, because the VM reads `rax` to decide where the
interpreter continues; skipping that left it holding whatever the last call had
returned.  A non-positive value made the VM assume the region had run the loop
to completion, so it resumed at the loop head and re-ran the iteration —
committing that iteration's side effects again.  When the stale value happened
to look positive it jumped to a garbage address and dumped core instead.

Both symptoms were in the tree before this work: at `2f5321e`, four commits
back, a hot loop containing `p ~= nil` on a ptr cdata crashes outright.  The
suite had no EQ-in-a-region case, which is why it survived; it has three now.

The lesson is worth stating plainly, because it applies to everything above: a
region's contract with the VM is a *return value*, and every exit from generated
code has to honour it.  Guards, hoists and inlining changes all add exits.

### A comparison followed by an unconditional bail, and the accounting that hid it

The `EQ` emitter tests three things before it will answer: are the operands
bit-equal, is either one a cdata (compare by value in the interpreter), are
both tables (the interpreter checks `__eq`).  The two cdata tests were written
as

    m:cmp(r11, 7)             -- kind == O_CD
    bailTo()                  -- cdata: compare by value in the interpreter

and `bailTo` is *unconditional* -- `mov rax, curOp` then `jmp bail`.  There was
no branch on the comparison at all, so **every object operand that was not
bit-equal bailed**, which is every string comparison in compiled code that is
false.  `flags`, the C enum, has `O_STR` at 0 and `O_CD` at 7, so the flags
never even had to be wrong for this to fire; the `cmp` result was simply
discarded.

The fix is a conditional form, `bailIf(cc)`, where the label is the
guard-passed target and so the jump is the one taken when the bail should
*not* happen -- `jne`, not `je`.  Getting that polarity backwards replays the
same bug with the opposite test.

Measured on the suite, interleaved against the same build with the bail
restored (best of 4 runs x 3 rounds):

| benchmark | bailing | fixed | change |
|---|---|---|---|
| `type` | 213.0 ms | 34.3 ms | **-83.9%** |
| `methods` | 154.9 | 135.8 | -12.3% |
| `closures` | 19.6 | 18.7 | -4.2% |
| `tables` | 32.2 | 30.9 | -4.0% |
| `strings` | 12.8 | 12.7 | -0.9% |
| `fib` | 54.1 | 53.8 | -0.5% |
| `loops` | 32.5 | 33.0 | +1.5% |

`type` goes from 7.7x LuaJIT to **1.02x** -- its whole loop now stays in
machine code instead of leaving on the first comparison.

**What made this invisible for so long is the bail accounting, and that is the
part worth keeping.**  A completing region and a bailing region both return a
*positive* pc, and the VM only counted a bail when the return was
non-positive.  So `profBail` and `j->bails` never fired for this, the region
was never blacklisted, and it ran exactly one iteration per entry -- forever.
The profiler reported `bails: 0` throughout.

The two cases are distinguishable: completion returns the pc *after* the
FLOOP, which is `thisPc + 2`, and nothing else returns that.  `interp.c` now
counts anything else as a bail, so a region that fails every iteration
blacklists itself within 16 entries instead of silently degrading.  Verified
by restoring the bug: `bails: 34` and `regions compiled: 2`, both slots
blacklisted, and the loop falls back to the interpreter.

A region that bails on every entry is worse than no region at all.  This is
the second time this file has had to say so, and it is the first time the VM
could actually tell.

### `type(v) == "name"` is one tag test

`type()` compiled to a bit test that *materialises* one of seven interned
strings, and the `==` that almost always follows compared two pointers.  So
`type(v) == "string"` paid for a ten-instruction string selection and then
asked whether the two were the same value.

The call exists only to be compared against a name, the name is a compile-time
constant, and the tag test is already there -- so the pair is recognised as
`CALL, LOADK of the name, EQ` and emitted as a direct test of the operand's
own tag, producing the boolean.  The `~=` form is the same plus the NOT the
compiler already emits, and the constant may be on either side.

Interleaved against the same build with the fusion disabled (both produce
5714287, checked), best of 4 runs x 3 rounds:

| | unfused | fused | change |
|---|---|---|---|
| the `type` benchmark | 32.9 ms | 24.1 ms | **-26.6%** |
| a `type()`-comparison loop | 34.4 ms | 24.5 ms | **-28.9%** |

`type` ends at **1.00x LuaJIT** -- 108.6 ms against 142.3 ms, which is the one
benchmark in the suite that lj now wins.

Two traps worth recording.  The operand is the call's destination **plus one**:
`emitType` reads `slot(a + 1)`, and reading `slot(a)` type-tests whatever
happened to be in the result register.  The whole test suite caught that in one
run, but a hand-written check did not -- the check compared against
`names[j]`, a table index rather than a string constant, so the peephole never
fired and the "verification" verified nothing.  When a change is guarded by a
shape, the test has to have that exact shape.

### A region body that calls nothing holds its loop state in registers

A numeric `for` costs the interpreter nothing to set up and the JIT a lot per
iteration.  `FFLOOP` reloaded the counter, the limit and the step from the
frame, stored the counter back, reloaded 0.0 for the step-sign test, and ran
two compare/branch chains -- about 13 instructions, against roughly 3 for
LuaJIT's, which keeps the state in registers.

A region whose body makes no call can do the same: nothing in the body can
change the limit or the step, and no C call can clobber a register, so both
load once at the `FPREP` and live in xmm6/xmm7 for the whole loop, along with
the zero the sign test needs.  `loopRegs` proves that precondition by scanning
the body for anything that calls out.

**xmm6 and xmm7 alias rsi and rdi**, which the runtime helpers take their
operands in.  That is exactly why they are available here and nowhere else, and
why `loopRegs` has to be right: using them in a body that calls would hand the
helper its own argument registers.  The first version of this also invented
`local xmm6, xmm7` at the top of the emitter, where only xmm0..xmm3 are
defined -- so the names were nil, every region compile threw, and the loop fell
back to the interpreter.  Tests passed, because falling back is correct; the
benchmark got 6.6x slower and nothing said so.  Measured on `s = s + i` over
10M iterations:

| | before | after | LuaJIT |
|---|---|---|---|
| `s = s + i` | 17.6 | **14.6** | 6.1 |
| `s = s + (i * 3) % 7` | 29.7 | **26.7** | 12.1 |

instructions per iteration, `perf stat -e instructions:u`.

`compileProto` is also at Lua's 60-upvalue ceiling: the two new locals pushed
it over and the whole module failed to load with "function at line 228 has more
than 60 upvalues".  The fix was to use the `XMM` table that was already
captured.  **The next local added to that function will hit the same wall** --
fold what you need into a table that is already there.

### What a region still refuses, and what each refusal actually costs

Sweeping every benchmark for refused region compiles (`LJ_JITDEBUG=1`) finds
exactly one, in the standard library's pattern matcher:

    jit: hotloop lo=1 hi=60 params=0 upvals=8 ops=61
    jit: SETUPV inside a hot loop is not supported

That ban was too broad.  A write through an upvalue escapes the frame, which is
exactly what a table write and a call do, and regions allow both: a bail names
the op to resume at, so a committed write is never re-run.  What a region
genuinely cannot survive is an upvalue aliasing its **own** private slots --
then a nested closure writes them behind the region's back and its cached
values go stale.  Only a `CLOSURE` op can point an upvalue at these slots, so
its absence anywhere in the proto is the whole test, and the ban is now scoped
to that.

**It is a real capability and a measured zero.** The iterator now clears
`SETUPV` and stops on the next limitation instead:

    jit: dynamic CALL inside a hot loop is not supported

A CALL whose argument count or result count runs to the frame top cannot be a
region, because a region has no way to observe the top.  That is the actual
blocker for the pattern matcher, and the one worth attacking -- `strings` is
42% inside `run`, and the stdlib's own iterators are what it is running.

The general lesson from this sweep: the JIT's coverage is nearly complete, so
adding coverage is worth less than it looks.  One refusal out of seven
benchmarks, and clearing it moved nothing on its own.

### The operand that is already in memory should stay there

Every arithmetic op loaded both operands into xmm registers before the
operation.  Two of the operands the emitters reach for are already in memory: a
double in the consts blob (`r12`) and a value in the frame (`rbp`).  The
assembler gained memory-source forms (`addsdm`, `subsdm`, `mulsdm`, `divsdm`)
that fold the load into the operation, and the emitters use them for the
constant-operand ops and for the right operand of a binary op.

That is one instruction fewer per op, and -- more importantly for a generator
this close to its register budget -- **one fewer live register**, which is the
constraint `docs/rationale.md` calls a hard ceiling.

Instructions executed, against the same build without the change:

| benchmark | change |
|---|---|
| `loops` | **-11.3%** |
| `type` | -2.3% |
| `tables` | -1.3% |
| `fib` | -0.7% |
| `closures` | -0.4% |
| `methods` | -0.3% |
| `strings` | -0.2% |

The loop body goes from 26.7 to 23.4 instructions per iteration for
`s = s + (i * 3) % 7`, and 14.6 to 13.4 for `s = s + i`.

A warning about reading the suite instead of these numbers: the same change
showed up there as `fib` 1.88x -> 1.76x, which the instruction counts say is
not real (`fib` moved 0.7%).  Run-to-run spread on the suite is 5-10%, so a
timing that moves inside that band is not evidence.  `perf stat -e
instructions:u` is the measurement to trust for a codegen change; use the suite
to confirm nothing regressed.

### The compiled-call path crossed three C frames to reach one jump

A call from compiled code to compiled code went
`jitRtCall` -> `callDispatch` -> `callJit` -> `jitRunCode`, and each of those
exists for a reason that does not apply to this case.  `callDispatch` is the
generic path's front door and cannot move.  `callJit` only wraps `jitRunCode`
plus the bail accounting.  `jitRunCode` loads `code` and `consts` and makes the
indirect call.

Profiled on `fib(30)`, those three functions were **52% of cycles**, against
10% in the generated code they exist to reach.  `-O2` inlines `jitRunCode` but
not the other two, so the frames were really there -- `perf report` listed all
three by name.

`jitRtCall` now recognises a compiled closure itself and enters it directly.
It is the only caller that can afford to: the test and the entry are in its
fast path, and `callDispatch` stays for every other callee.

Instructions executed, against the same build without the change:

| benchmark | change |
|---|---|
| `fib` | **-14.3%** |
| `closures` | **-8.7%** |
| `methods` | -2.4% |
| `loops`, `tables`, `type`, `strings` | 0.0% |

The four that did not move are the four whose loops are not call-bound, which
is the check that this changed only what it was meant to.

This is **not** the JIT-to-JIT call the section above designs.  Generated code
still crosses C to reach generated code; there is just one frame now instead of
three.  The remaining cost is the pointer chase the entry needs -- `fn` ->
`proto` -> `jit` -> `CData` -> `code` -- which is four dependent loads per
call, and that is what deleting the frame would remove.

### Hoisting a store's table-shape checks: tried, and not sound and profitable together

A store's fast path spends most of its instructions on checks that cannot
change inside a loop: the table's kind, its flags, its metatable.  In
`for i = 1, 100000 do t[i] = i * 2 end` the table is loop-invariant and
nothing in the body can reshape it, so those belong in the prologue.

It does not work out, and the two ways it fails are worth keeping.

**Narrow condition** -- hoist only when the body makes no call at all.  That
is sound, and it measured **-2.6% on `tables` and 0.0% everywhere else**,
because `loopRegs` counts a runtime op as a call and `SETTAB` is one: the
optimisation was excluded from exactly the loops it exists for.

**Wide condition** -- hoist when nothing in the body can run a line of Lua,
and prove every table an op touches is meta-free.  That is the condition that
actually describes the hazard, and it made `tables` **2x slower**.  The reason
is that a guard on a register that is not a table fails, and a failing
prologue guard bails the region: the loop then runs one iteration per entry
until the blacklist catches it and it falls back to the interpreter.  A guard
that cannot be *proved* to hold is worse than no optimisation, because the
failure mode is the interpreter and the accounting has to notice.

It was reverted, with the note that a version worth building would have to
establish the meta-free property from the compiler's own knowledge of the
table -- a literal's fields, a `table.new` result -- rather than from a runtime
guard that can fail.

**The version that works does not need the meta-free property at all.**  Both
failures above come from asking one guard to prove too much.  A table's *kind*
is fixed for the whole life of the table; its flags and its metatable are not,
and they are also not needed for the guard to be safe -- they are simply not
hoistable.  Prove the tag and the kind, which every table passes, metatable or
not, and the guard has no failure mode over a table at all.  That is `-9.6%` on
`tables` and `-5.9%` on `type`, suite `-2.0%`.  See "The prologue proves what
cannot change, and only that" below.
### The pool path never got the direct entry (landed)

`jitRtCall` had two ways in.  The small path -- a handful of arguments and a
fixed small result count -- recognises a compiled closure itself and calls its
code with one indirect jump; that was the round-8 work that took `fib(30)` from
52% of cycles in three C frames to 10% in the generated code.  The pool path,
taken when `nargs > SMALL_ARGS || want <= 0 || want > SMALL_OUT`, called
`callDispatch` directly and **never got the same recognition**, so it re-crossed
`callDispatch` -> `callJit` -> `jitRunCode` to reach the same one indirect jump.

That is not a rare path.  `want < 0` means "keep every result", and that is what
a call written as an operand compiles to: `s + f(i)`, `f():g()`, `return f()`.
`methods` is made of those -- `acc + p:add(q):dot(q)` and `Point.new(...)` inside
`add` -- which is why this lands there and nowhere else.

Measured on two binaries that differ only in `vm/interp.c`:

| benchmark | pool path | direct entry | |
|---|---|---|---|
| methods | 14,234,836,191 | 14,050,814,426 | **-1.29%** |
| fib / strings / loops / closures / tables / type | -- | -- | within 0.005% |
| **suite** | 31,069,526,477 | 30,885,484,639 | **-0.59%** |

`fib` is unchanged and must be: its calls are self-calls and take their own fast
path already.  Nothing bails differently and no result changes -- `want` goes
through to the callee unchanged, which is the whole trick and the reason this is
not simply "use the small path": the pool buffer is `REGS`-sized, so asking a
compiled callee for however many results it has is as safe here as it has always
been for the interpreter path below it.  The small path cannot do that -- its
buffer holds four -- and clamping its request to `maxout` measured 1.8% *slower*
on `methods`, because a positive `want` makes the callee pad the result slots
with nils.

**The full solution was built, and it loses.**  The rest of the call path is the
C helper itself, so the obvious move is to stop crossing C at all: a two-slot
cache per call site -- the callee's proto and its compiled record -- a hit test
that also matches a fresh closure of a known proto, and one direct `call` to the
callee's entry.  The recognising version runs once per site per frame, cold, and
fills the cache; a value that is not a compiled closure is remembered as itself
so the next call recognises that answer with the compare at the top.

It is correct -- 1146/1146 with it enabled -- and it is **slower**: +16.9% on the
call probe, **+3.48% over the suite**, and every one of the seven benchmarks
worse (`fib` +6.0%, `closures` +13.1%, `methods` +3.8%, `strings` +7.1%).  The
wall clock agreed where it was measurable (`closures` +22%) and was inconclusive
elsewhere.

That is the same result round 13 got from emitting the recognition inline, and
for the same reason, which the self-call path's own comment had already
predicted: *"the general case ... That is what the C helper already does, and it
does it in fewer instructions: the 48-bit mask and the flag addresses stay in
registers there, while generated code has to materialise each with a movabs."*
Remembering the answer removes the *recognition*, but not the validation --
object tag, closure kind, pointer extraction, the liveness flags -- and the
cache compare and the profiling step-aside are added on top of it.  Generated
code cannot win that trade against a C function that already has the masks in
registers.

So item 2 is as done as it can profitably be.  A self-call crosses no C at all
(41% of `fib`'s instructions, and `fib` is ahead of LuaJIT).  Every other
compiled-to-compiled call crosses exactly one C frame -- the pool path's direct
entry above took it from three to one -- and the remaining work inside that
frame is cheaper than any generated equivalent, measured twice in two different
shapes.

**What is left in the call path, measured.** A compiled call of a small compiled
function costs **168 instructions** beyond the loop body that does the same
arithmetic without it (86,648,764 against 19,322,070 for 400,000 iterations, one
argument, `want = 1`).  Nine of those are the call site's own setup; the rest are
the helper and the callee's prologue and epilogue.  Profiling that loop puts
**43% of its cycles in `jitRtCall`**, which is the small path doing everything it
can already -- the remaining cost is the C frame and the indirect call, and the
way to remove those was tried once (emit the checks inline; +23.5% on `fib`,
reverted) when it re-did all six checks at every site.  A per-call-site cache
would compare one Value and skip the checks on a hit, which is a different
experiment from the one that lost, and it is the next thing to try here.

### `methods` costs the collector and the call path, and both profiles say so

It has been called allocation-bound here for a long time, and a first profile
said otherwise; a second, longer one says both are true and the collector is
larger.  Two `perf record -F 3000 -e cycles:u` runs on `methods` (`BI_N=8`),
listed by the largest symbol in each:

| symbol | first run | second run |
|---|---|---|
| `gcCollect` | 15.5% | **25.0%** |
| `jitRtCall` | 11.9% | 9.0% |
| `jitRtSettab` | 6.7% | 5.2% |
| `jitRtCallBig` | 6.2% | 4.5% |
| `gcAlloc` + `gcMarkObj` + `newTableSized` + `newTable` | 6.8% | 6.0% |
| `natSetmetatable` | 2.5% | 2.4% |
| `call` + `callDispatch` + `callJit` | 4.9% | 3.5% |

The earlier reading of this ("a call benchmark, not an allocation one") was
taken from one run and overstates it: the collector is the largest single cost
in both, and the call machinery second.  Together they are about 40% of a
benchmark that is 46% of the suite's instruction total.

**The call machinery is 23%, the collector 22%.**  `methods` is 46% of the
suite's instruction total, so those 23% are about a tenth of everything the
suite measures -- the single largest block of non-generated code left, and
exactly what plan item 2 is about.

`jitRtCallBig` is the interesting half: it is the *pool* path, taken when
`nargs > SMALL_ARGS || want <= 0 || want > SMALL_OUT`, and it marshals arguments
and results through the scratch pool instead of small stack arrays.  The
comment above the small path already says what to do about it:

> The result buffer only has to hold as many results as the generated frame has
> slots, which is what maxout is, so that case fits the small buffers too;
> requiring want >= 0 pushed it through the pool's slower path for nothing.

The code still says `want > 0`, so the fix the comment describes was never
made.  **It was tried, and the comment is wrong.**  Round 33 gave the small path
a bounded request -- ask the callee for exactly `maxout` results, the most the
generated frame can use, and take the small path when `maxout` itself fits the
small buffer -- and measured it against the pool path on two binaries that
differ only in that one C function:

| | pool path | small path |
|---|---|---|
| methods | 14,234,871,403 | 14,490,582,222 (+1.80%) |
| strings | 432,547,744 | 434,719,115 (+0.50%) |
| fib / tables | -- | identical |

It is **slower**, and the reason is the ABI rather than the marshalling:
`want < 0` asks the callee for however many results it has, while a positive
`want` asks for that many *and pads the rest with nil*.  Clamping the request to
`maxout` therefore buys the callee extra stores, and the pool path was not
paying enough for the marshalling to make that a trade.  Asking for "all
results" with a small buffer is not available either: with `want < 0` the callee
decides how many to write and does not know the caller's buffer size, which is
exactly why the pool buffer is `REGS`-sized.

The first attempt also showed that the bound is not a detail.  Clamping the
*request* to `SMALL_OUT` while `maxout` was larger let the copy loop read past
the four-element buffer whenever the callee returned more than that -- a
segfault, caught by the suite in "a bailed self-call falls back with the
interpreter's error".

So `jitRtCallBig`'s 6.2% is not free money, and the 23% the call machinery costs
in `methods` has to come out of somewhere else: the call *recognition* and the
dispatch frames, not the buffers.

### The numeric proof set is not a general-purpose fact table

The inline table paths (SETTAB, GETTAB) each begin by testing that a
register-key is a number.  `numericReg` already tracks exactly that -- it is
what lets `guardNum` skip its check -- so the obvious thing is to consult it
for the key too and save four instructions in the loops these paths serve
most.

**It is wrong, and it fails loudly.** Two tests break (`an outer loop with
nested loops compiles as one region` dies with `attempt to call a non-function
value`; `a hot function with a table loop compiles itself` returns a wrong
sum), and three benchmarks regress hard -- `type` +728%, `tables` +53%,
`strings` +88%.  Reverted.

The reason it is wrong is **not yet established**, and that matters more than
the change did.  `numericReg` is sound for `guardNum`'s use as far as the
suite and the benchmarks show, and the invalidation looks conservative (a
write clears the register, an op with no known write set clears everything, a
jump target clears everything).  Something about consulting it for a *second*
value at the same point -- or the order in which the emitter establishes and
consumes it -- is not.  Until that is understood, **treat `numericReg` as
private to `guardNum`** and do not read it from anywhere else.

The general shape of this, twice now in two rounds: a runtime guard that can
fail is worse than no optimisation (the prologue hoist), and a compile-time
fact that is only *nearly* a fact is worse still.  Both were reverted with the
numbers recorded rather than debugged under time pressure.

### Where that leaves the call

An equivalent C loop, 2M iterations, `perf stat -e instructions:u`:

| | instructions | vs C |
|---|---|---|
| C (`acc += floor(i * 1.5)`) | 26.2M | 1.00x |
| LuaJIT, JIT on | 26.8M | 1.02x |
| **lj, JIT on** | **69.4M** | **2.65x** |
| LuaJIT, `-joff` | 1.50G | 57x |
| lj, `LJ_NOJIT=1` | 3.18G | 122x |

The call is a `movsd` into `xmm0`, a `movabs r11, <address>`, `call r11`, and a
`movsd` to box the result.  What is left between lj and LuaJIT is not the call
and not glue: it is bytecode-level register traffic, because every op still
loads its operands from the frame and stores its result back.  LuaJIT's trace
compiler keeps them in registers; this generator does not, and that is the next
honest piece of work rather than a guard to delete.

plus its argument move, not thirteen instructions of guard around it.

### More math opcodes would not close the interpreter gap

The question worth answering before adding bytecodes: is lj's interpreter behind
because it executes *more* ops, or because each op costs more?  Measured, both
interpreters on the same 20M-iteration arithmetic loop with their JITs off:

    lj, interpreter       2429.2M instructions   (121 per iteration)
    LuaJIT, interpreter   1340.6M instructions   ( 67 per iteration)

That is 1.8x, and the loop has the same shape in both (FPREP, ADD/ADDK,
FLOAD, plus the compare).  So the gap is per-op cost, not op count.

**The dispatch is already lean**, which is the part that decides the answer.
The dispatch tail the interpreter emits for every op is six instructions:

    movzbl (%r12),%edx          ; the opcode byte
    movzbl 0x1(%r12),%r8d       ; operand a
    movzbl 0x2(%r12),%eax       ; operand b
    mov    0x4152a0(,%rdx,8),%rdx ; the computed-goto target
    movzbl 0x3(%r12),%ecx       ; operand c
    jmp    *%rdx

That is as cheap as a register interpreter gets, and it is not where 1.8x
hides.  What is left is the per-op body: roughly 10 machine instructions each
once dispatch is subtracted, against LuaJIT's ~8 for the same work.  The
differences are the ones a C interpreter pays and a hand-written one does not —
GCC materialises the boxed operands into stack temporaries around the
arithmetic fast path (visible as two `mov %rXX,0xNN(%rsp)` right before
`addsd`), and LuaJIT's bytecode is built around a single fused loop opcode where
lj dispatches FPREP, the compare and FLOOP separately.

**So: more opcodes are not the lever.**  lj's compiler already emits
`ADDK`/`SUBK`/`MULK`/`MODK` for constant operands and `EQ`/`LT`/`LE` that write
a register instead of branching, which is the same design LuaJIT uses to avoid
extra ops.  Adding a second family of arithmetic bytecodes would not remove a
dispatch, because there is nothing left to fuse: the ops in the loop are
already one per operation.

What would move the number is cheaper per-op *code*, not fewer ops — and that
work has a firm ceiling, because one interpreter op is already near the floor
of what a register machine can do.  The place the suite actually loses is
elsewhere and much larger: the call boundary (52.8% of `fib`'s cycles in
`jitRtCall`/`callJit`/`callDispatch`) and `methods`, which never compiles at
all.  Optimizing the interpreter's per-op body is the long tail; those two are
the head.

### A table's length stops at the array part, and `type` pays 57x for it

`benchmarks/src/benchmarks/type.lua` builds `{ 1, "s", nil, true, 2.5, {}, false }`
and indexes it in the loop.  `#t` on a table whose array part ends on a nil
reports the array border and never looks in the hash part — so this table
reports 2 where Lua 5.4 and LuaJIT both report 7 — but the length itself is not
the cost.  The cost is that `tabSet` parks an appended nil at `alen + 1` in the
hash part, the next non-nil value then misses the `ai == alen + 1` append test
and goes there too, and every later element lives in the hash part.  The JIT's
inline array access then misses for all of them, calls `jitRtGettab`, and —
because the loop also reads a length the region cannot compile — the whole loop
stays interpreted: 22% of the benchmark's cycles in `jitRtGettab`.

Making `tabLen` search above the array part was tried and gave a **57x**
speedup on that benchmark (523.8M instructions to 9.2M) — and broke 27 tests.
A number that large is a red flag, not a win: the length the change reported let
the region compile and take an inline path that then produced wrong results, so
the benchmark's own printed value stopped matching Lua 5.4.  It was reverted
with no part kept.

The lesson is the one this document keeps relearning: the *eligible* change is
to the length rule, not to how fast anything runs.  Any fix here has to make
`#t` **agree with Lua 5.4 on the sparse cases first** — `{1, 2, nil, 4}` is 4,
not 2 — and only then can the JIT's array fast path be trusted with the
elements that were landing in the hash part.

### `methods` used to not compile at all (fixed, kept for the lesson)

This was the suite's largest single gap for a long time, and it was not a slow
path but no path: `acc = acc + p:add(q):dot(q)` ran every op in the
interpreter, 5,499,374 of them for half a million iterations, with the profile
reading `run` instead of generated code.  The method lookup `p.add` is a
`GETFIELD` on a table whose `__index` is the class table, the inline probe
failed on it, the region bailed, the bail limit blacklisted it, and the loop
stayed interpreted forever -- which is why the benchmark read 222x LuaJIT
rather than the 2-3x every other row showed.

It is fixed, and the interesting part is what fixed it: an inline `__index`
walk one level deep (`emitSelfLookup`), spilling through a frame slot rather
than reaching for a fifth scratch register -- the register budget above is the
reason it had taken so long.  `tests/jit.test.lua` covers it under "a method
lookup in a hot loop keeps its identity" and the `__index` shapes it has to
hand back to the helper.

**The current reading of `methods` is the two profiles in "`methods` costs the
collector and the call path" below**: the loop compiles, and what is left is
`gcCollect` at 25% and the call machinery at about 18%.  The section that
followed this one, on what a foreign call in a loop costs, is still current.

### The JIT barely helps a call, and that is the whole gap

Two workloads, both 2M iterations, `perf stat -e instructions:u`, every VM
printing the same result.  The first is arithmetic (`s = s + i * 2 - 1`); the
second makes one Lua call per iteration (`s = s + f(i)` with `f` a local, so
neither frontend can fold or cache it):

| | arithmetic | one call per iteration |
|---|---|---|
| lj, interpreter | 2428.8M | 866.3M |
| lj, JIT | 790.7M (**3.07x**) | 692.9M (**1.25x**) |
| LuaJIT, `-joff` | 1340.6M | 338.6M |
| LuaJIT, JIT | 160.6M (8.35x) | **22.6M** (15.0x) |
| Lua 5.4 | 2621.5M | 739.5M |

Three readings, and the third is the one that matters:

- **The interpreter is not the problem.** On the same call workload lj's
  interpreter is 2.6x LuaJIT's (866M against 339M) and *faster than PUC Lua
  5.4* (739M).  On arithmetic it is 1.8x LuaJIT's and again faster than 5.4.
  A "10x slower interpreter" does not survive being measured on work both
  interpreters actually do.
- **The JIT is the problem, and only for calls.** lj's JIT buys 3.07x on
  arithmetic and **1.25x on calls** — it is almost worth nothing where the
  work is a call.  LuaJIT's buys 8.35x and 15.0x.
- So `fib` at 6.99x and the `methods`-class gaps are not an interpreter
  deficit and not a glue deficit.  They are lj's JIT **not removing the call
  boundary**: the trace compiler inlines the callee into the loop, so
  LuaJIT's call-heavy row is 22.6M where lj's is 692.9M.

That is the target: a compiled call must stop costing what an interpreted one
does.  It is the same conclusion the JIT-to-JIT section above reaches from the
cycle profile, arrived at independently — and it is what the fast path there
was for.

### What a foreign call in a loop costs, against the other VMs

`acc = acc + math.floor(f(i))` over 2,000,000 iterations, `perf stat -e
instructions:u`, every VM printing the same result.  `math.floor` is a bound
libc function in lj and a builtin in the others, but the shape being measured
is the same one either way: a call in a loop that leaves and re-enters the
compiled code.

Those numbers were the acceptance test for the work above; here is the same
table after it, plus the row that turned out to matter most.  The first two
columns are the literal `math.floor(x)` spelling — the shape `traceCall` did
recognise, which is why this table looked as good as it did.  The third is
`local floor = math.floor` then `floor(x)`, which is how the call is normally
written and which used to miss the tracer entirely:

| | constant `floor(3.7)` | `math.floor(i * 1.5)` | `local floor` |
|---|---|---|---|
| lj (JIT), before | 96.2M | 100.3M | 2910.6M |
| **lj (JIT), now** | **65.0M** | **69.2M** | **69.4M** |
| lj (`LJ_NOJIT`) | 3393.6M | — | 3182.6M |
| LuaJIT | 22.8M | 26.8M | 26.8M |
| LuaJIT (`-joff`) | 2134.7M | 2158.7M | 1498.7M |
| C (`acc += floor(i * 1.5)`) | — | 26.2M | — |

Three things to read out of this:

- **The gap was not the call, and it was not the guards.** It was a callee
  shape the tracer did not know, costing a full Lua call per iteration.  The
  row that was missing from this table is the one where the deficit actually
  lived — 2910.6M against 26.8M, 109x — and the other two rows were within
  3.8x the whole time.
- **What is left is register traffic, not glue.** lj's loop is 2.6x LuaJIT and
  2.65x the equivalent C.  The call itself is `movsd` / `movabs` / `call`; the
  rest is that every bytecode op loads its operands from the frame and stores
  its result back.  LuaJIT's trace compiler keeps them in registers.
- **A method JIT can still reach the constant case.** On literal `floor(3.7)`
  LuaJIT does 22.8M against lj's 65.0M because the trace folds a call whose
  argument never changes.  That is loop-invariant code motion of a known-pure
  foreign call, which the generator here could do too — the prologue hoist
  above is already the mechanism, it just does not yet know that a call with
  all-constant arguments is itself invariant.

- Counters decide what to compile. **Done**: the VM counts calls and
  loop back-edges per closure and compiles what crosses the threshold
  (`jit._hot`, `jit._hotloop`); `jit.watch(src, n)` remains as the
  explicit form. n is a tunable constant (`LJ_JIT_HOT`).
- The end goal stays: the stdlib itself gets JIT-compiled automatically
  as it exists — the stdlib is Lua and ffi code, so every stage of the
  JIT makes it faster without changing it.

### Stage 4: the rest

- Table access with a shape check (hash slot computed inline, bail out
  on a miss) — the runtime-call versions of GETTAB/SETTAB are the
  correct-but-unoptimized baseline this replaces.
- `table.seal` / `table.freeze` feed the shape work: a sealed table's
  key set never changes, and a frozen table's values never change either,
  so the JIT can promote a hot table to a statically-sized object (an ffi
  struct with one field per key) and read/write it with no probing or
  growth checks.  A frozen table whose contents are all known at compile
  time can have its allocation elided entirely — read it as an SSA value
  and materialize it only when it escapes.  The flags are enforced in
  `tabSet`, and the inline SETTAB fast path bails to the runtime helper
  for flagged tables, so compiled and interpreted code always agree.
- `table.clone` is a single native call (one dispatch from compiled
  code), which is the hook the same machinery uses: a clone of a known
  shape becomes a sized copy, or a pure no-op when the clone is dead.
- Closures and upvalues.
- Calls between two compiled functions stay in machine code.
- Deoptimization with on-stack replacement, if it is ever necessary.

Each stage must keep the test suite green before the next one starts.

### A compiled caller wrote its results backwards

The `strings` benchmark reported `n/a` in every run of this suite, and the
cause was not in the benchmark.  `jitRtCall`'s fast path
handed the callee **the caller's own register slots** as its result buffer:

```
Value *out = slotA + 1 - want;
```

A callee writes result `j` to `out[j]`, ascending — that is the convention
the interpreter's `L_CALL` uses (`dst[j] = R[a + j]`) and the one the RET
emitter implements (`m:store(rbx, 8 * j, rax)`).  But a generated frame
stores register `r` at a *lower* address the higher `r` is
(`slot(r) = -(40 + 8*(r+1))`), so the caller's own slots run backwards:
`slotA[-j]` is register `a+j`, and **no ascending pointer walks that**.  For
one result there is nothing to reverse, which is why every benchmark and
every test that made a single-result call passed.

With two results the order flipped; with three it rotated.  The
generic-for's `f, s, v = iter(...)` is a three-result call, so the iterator
landed in `v` instead of `f`, and the loop then called the *wrong function*
— which for `string.gmatch` meant calling `gmatch` itself, getting a fresh
closure back every iteration, never seeing `nil`, and looping forever while
allocating.  That is the hang: `perf` sampled the process entirely inside
`gcAlloc`/`gcCollect`, and the loop counter `k` grew without bound while the
outer counter sat frozen at 71.

The fix distinguishes the two cases, because only one of them can hand over
its slots:

```c
Value results[SMALL_OUT];
Value *out = want == 1 ? slotA : results;
```

Measured, `strings` at `-n 4`: **`n/a` → 6.107 ms**, and every platform now
agrees on the benchmark's printed result again.

### The padding the fix dropped, and the tests that did not exist

The first version of that fix returned early for the single-result case:

```c
if (want == 1) return want;          /* wrong: skips the nil fill */
```

That skipped the padding a short result list needs.  A generic-for iterator
that has run out returns **no** values, so the slot kept the previous
match's contents — the iterator's own closure — and `#w` read a closure.
The loop never terminated.  This is the same failure as above wearing a
different hat, and it was introduced and removed inside one session:

```c
if (want == 1) {
    if (got < 1) slotA[0] = NIL;
    return want;
}
```

Neither bug was caught by the suite, and the reason is worth recording: an
1101-test suite passed with compiled code returning reversed results.  Every
test called its helper a handful of times; none crossed the 56-back-edge hot
threshold *inside* the function making the multi-result call.  Four tests
now do (`tests/jit.test.lua`, "Call results: order and padding"), and each
one was confirmed to fail with the bug restored before being kept.

`LJ_NOREGION=1` refuses every region and is how the failing side was
identified: the benchmark passed with it set, which put the bug in the
region JIT rather than in the whole-function compiler.

### What a cdata byte comparison costs the pattern engine

`strings` is now the one benchmark still behind PUC Lua (6.107 ms against
5.955 ms, 2.6%), and the split says where:

| part | lj | lua 5.4 | luajit |
|---|---|---|---|
| `"item" .. i` + table fill | 0.194 | 0.624 | 0.139 |
| `table.concat` | 0.195 | 0.123 | 0.035 |
| `string.gmatch` scan | 1.116 | 0.563 | 0.419 |

`gmatch` is 74% of the work and twice Lua 5.4's.  Its scan compares **cdata
bytes** (`sbp[i] >= lo`), and the JIT's `LT`/`LE` opens with
`guardNum(slot(b))`/`guardNum(slot(c))`, so a cdata operand bails
immediately.  The interpreter then runs the comparison — which is the 15.8%
of cycles `perf` attributes to `run` inside an otherwise compiled workload.

Three replacements were measured and all three lost:

| scan | time for 5000 matches |
|---|---|
| cdata per-byte (current) | **0.249 ms** |
| `string.find(s, sep, pos, true)` | 1.694 ms |
| `string.byte` in batches of four | 0.372 ms |
| a prebuilt table of numbers | 0.227 ms, plus 0.325 ms to build it |

The table scan is 11% faster and the table costs more than the whole
saving, so the cdata loop stands.  Closing the remaining 2.6% needs the JIT
to compare an integer cdata against a number inline instead of bailing —
a real feature, not a tuning change, and the one that also pays for every
ffi-heavy loop in the stdlib.

The `gmatch` iterator's loops were also restructured while tracking this
down: `return sub(...)` is a multret CALL (`c == 0`) and a `return` inside
the loop body both keep a region from compiling, so the scan ran
interpreted.  Binding the result first and returning once after the loop
removed the last two region refusals in the whole benchmark suite — worth
only ~1% on `strings`, because the scan is the cost, not the loop structure.

### A constructor call deletes the table it was given

`X { foo = 5 }` used to cost a table: the literal built one, the ctype's
`__call` walked it field by field, and the table was garbage before the next
statement.  `NEWREC` removes it.  The opcode takes the callee in `R[a]`, the
field values in `R[a+2..a+1+b]` and the field *names* as `b` consecutive string
constants starting at `K[c]`, and writes `R[a+1]`:

```
9 NEWREC 6 2 3     ; R7 = record(R6, {R8, R9}, {"x", "y"})
10 CALL  6 2 2     ; want(R7)
```

The record lands exactly where the call's single argument belongs, so an
ordinary CALL follows and nothing else about the call changes.  The callee
decides: a struct ctype is filled in place by `cdataSet` -- the same lookup a
table initializer uses, so the two can never disagree about which fields exist
-- and anything else gets the table it would have built anyway.  That last part
is what makes the rewrite safe without knowing what the name resolves to.

Two details were forced by measurement, and both are the kind that is invisible
until it is timed:

- The names are **already-interned constants**, not one NUL-separated string
  that the runtime splits.  The first version split and called `newStr` per
  field per construction, which is a hash and an intern-table probe each time,
  and the "optimised" path measured *slower* than building the table (0.90x).
  Emptying the cache the table path never had cost more than the table did.
- The field values are read with **stride -1**.  A generated frame stores
  register `r` at a lower address the higher `r` is, so `vals[i]` ascending
  walks *backwards* through the registers -- the same asymmetry that made a
  compiled caller write its call results in reverse (`jitRtCall` above).  The
  interpreter passes stride +1; compiled code passes its own frame and -1.

Measured on a loop building 200k records, against the identical loop building
the table by hand:

| struct | table | record | |
|---|---|---|---|
| 2 f64 fields | 23.9 ms | 22.6 ms | 1.06x |
| 12 f64 fields | 53.6 ms | 35.4 ms | **1.51x** |

The win grows with the field count, which is the shape of the thing: what
disappears is proportional to the number of fields.  A two-field struct was
never going to pay much.

This is not escape analysis, and it does not pretend to be.  It recognises one
*syntactic* shape -- a call whose only argument is a literal record, all fields
named -- and gives the callee the values instead of a container.  The general
case, a table that escapes into a constructor after being built somewhere else,
still allocates.

### A field read probed one slot and called C on every collision

`emitFastGetField` inlined a hash probe for GETFIELD's constant string key, but
only the *first* slot of the chain: `findSlot` (vm/tables.h) walks until the key
or a free slot, and anything past slot zero went to `jitRtGettab`.  For the
`methods` benchmark that was most of the reads.  It builds two-entry tables
(`setmetatable({ x = x, y = y }, Point)`) with `cap = 8`, so the key is in the
first probed slot about half the time, and the other half crossed into C --
`jitRtGettab` alone was 13% of that benchmark.

The emitter now walks the whole chain, step for step with `findSlot`:

```
   ; &slots[(hash << 4) & mask16]
   mov  (%rdx),%r8            ; slots[i].key
   cmp  %rsi,%r8              ; the interned key
   je   hit
   mov  %r15,%rcx  /  add $1  ; boxed nil
loop:
   cmp  %rcx,%r8
   je   hit                   ; the first free slot is findSlot's answer too
   add  $0x10,%rax
   and  %r11,%rax             ; mask16: cap is a power of two
   ... next slot ...
```

Two things are load-bearing and were each found the hard way:

- **The walk indexes by byte offset, and the wrap mask is the slot mask scaled
  by 16.** Keeping the *address* in the register and masking it looks
  equivalent and is not: the mask is a slot mask, so applying it to an address
  clears the pointer and the next load faults. `(hash << 4) & ((cap-1) << 4)`
  is `(hash & (cap-1)) * 16`, which is what the offset form needs.
- **Nil is built after the first probe, not before it.** A hit in the first
  slot is the common case and must not pay for the walk it did not take.

Measured, instructions, best of 3, 16 repetitions in-process:

| benchmark | before | after | |
|---|---|---|---|
| **methods** | 15,553,490,361 | 15,283,161,971 | **-1.74%** |
| strings | 450,246,267 | 453,261,717 | +0.67% |
| fib, loops, closures, tables, type | | | +0.00% to +0.03% |

The cost is real and known: a hit in the first slot pays two instructions for
the mask and the base, and a GETFIELD-bound loop measures +2 per access
(352,305,252 -> 368,812,725 over 8M accesses, +4.7%).  It is a trade -- two
instructions per access for removing a C call per collision -- and on the
benchmark that is worst for this VM it is worth 1.74%.

`strings` is the one regression, at +0.67%, and it is not the per-access cost:
a 200,000-call `string.buffer:put` loop measures +3 instructions, while every
process that calls `string.rep` or `table.concat` pays a fixed ~2.4M.  That
fixed cost appears only once the JIT actually compiles a region (with
`LJ_NOJIT=1` the two builds measure the same to within 200 instructions), so it
is the JIT compiler's own work, not the generated code.  It is unexplained;
what is clear is that it is bounded, that it does not grow with the workload,
and that `methods` pays for it many times over.

### A method lookup crossed into C to walk one metatable

The chain walk above fixed GETFIELD, and it did nothing for `methods`, because
the reads that mattered there were not GETFIELD at all.  The profiler says it
plainly: that benchmark executes 999,888 SELF ops and makes **exactly 999,888
`jitRtGettab` calls**.  Every one is a method lookup.  `p:add(q)` probes `p`'s
own slots, misses -- the method is on the metatable -- and `jitRtGettab` walks
`getmeta` plus two `tabGet`s in C.  It was 13% of the benchmark's cycles, the
single largest JIT-related item in the suite.

`emitSelfLookup` now inlines the shape that lookups almost always take: the
receiver is a table, the key is missing from it, the metatable's `__index` is
itself a table, and the key is there.  Three probe chains, no call.  Everything
else -- no metatable, a *function* `__index`, a longer chain, a non-table
receiver, a non-table `__index` -- falls through to the helper, which is still
the only thing that decides those.  A receiver with no metatable and no such
key is nil, and that is answered inline.

Reaching `__index` from generated code needed the interned name, so
`jit.rt().mmname` now publishes `mmName` (vm/meta.c) and the emitter loads
`mmName[MM_INDEX]`; `.` the hash is baked like every other constant key.

| | instructions | wall clock (`methods`, best of 7) |
|---|---|---|
| before | 15,283,252,841 | 84.30 / 84.44 / 83.59 ms |
| after | 14,245,698,430 | 78.29 / 78.61 / 79.10 ms |
| | **-6.79%** | **-6.5% to -7.2%** |

Measured across the suite, instructions, best of 3, 16 repetitions:

| benchmark | before | after | |
|---|---|---|---|
| **methods** | 15,283,252,841 | 14,245,698,430 | **-6.79%** |
| fib, loops, strings, type | | | +0.00% |
| closures, tables | | | +0.03% |

The three tests in `tests/jit.test.lua` under "Method lookup through `__index`"
walk the whole shape space and compare it against the interpreter, including a
receiver whose metatable is replaced mid-loop -- the inlined lookup reads the
metatable every time rather than caching it, and that test is what says so.

### The inline store did not pay

`jitRtSettab` is 5% of `methods`, and SETFIELD has no inline path at all, so
the obvious next move was to give it one: probe the chain, store to the slot
holding the key or insert into the first free one.  It was written, it mirrored
`tabSet`'s order exactly -- the growth check *before* the lookup, because
`tabSet` grows before it probes and `pairs` order follows the slots, so getting
that backwards would have changed the capacity a program ends up with -- and it
passed every shape in a 40-key growth test against the interpreter.

It measured **+2.15% on `methods`** and was reverted.  `settabFast` is already
the cheap case; the emitted probe, which needs every scratch register and has
to reload the value it clobbers, was more work than the call it replaced.  The
conclusion is narrow and worth keeping: on this VM an inline *read* probe wins
and an inline *write* probe loses, because the read helper was doing a
metatable walk and the write helper was not.

### A call to itself is one compare, and general call inlining is not

`fib` was the call-overhead benchmark: 594.7M instructions against LuaJIT's
91.3M, with `jitRtCall` alone at 39% of them.  So a CALL in generated code now
gets an inline fast path.

The first version recognised *any* compiled callee, the way `jitRtCall` does:
the value is an object, its kind is `O_CLO`, `proto->jit` is an object, that
object's kind is `O_CD`, `CData.data` holds the jit struct, and then the three
liveness flags the helper checks (`profEnabled`, `jitEnabled`, `jit->bails`
against `jitMaxBails`).  It worked -- `jit->calls` proved the fast path was
reached, the disassembly showed every address and offset correct -- and it was
**23% slower on `fib`**, with the helper still 25% of the profile.

The reason is not the emulation, it is where the constants live.  In C the
48-bit payload mask is one register the function keeps, `isKind` is a compare
of the top 16 bits, and the three flag addresses are loaded once; in generated
code each check has to materialise its own `movabs`, and the payload has to be
untagged before it can be dereferenced.  The helper's fast path (interp.c,
`jitRtCall`) is also only reached for `nargs <= 8` with `want <= 4`, and it
already skips `callDispatch`, `callJit` and `jitRunCode` -- an earlier round
removed those three frames on purpose.  What is left is a leaf that does the
same six checks in fewer instructions than the caller can, so re-implementing
it in the caller can only lose.  Reverted.

What does win is the case where the callee needs no recognition at all:

```lua
local function fib(n)                        -- R[a] holds the closure of the
    if n < 2 then return n end               -- proto this frame is running
    return fib(n - 1) + fib(n - 2)           -- as, so the callee *is* this
end                                          -- machine code
```

If the callee's proto is the proto of the closure the frame is running as,
then the callee is this very code, with this frame's constants, and the call
is a `call rel32` to the function's own entry point -- no C, no address
materialisation, no recognition chain.  That is a 12-instruction guard
(`LJ_NOSELFCALL=1` restores the helper path for A/B):

```
mov  -0x40(%rbp),%rax      R[a], the callee as a Value
mov  -0x58(%rbp),%r11      the closure this frame runs as (see below)
mov  0x10(%r11),%r11       -> its proto
mov  %rax,%r10; sar $0x30,%r10; cmp $-4,%r10; jne slow   an object?
movabs $0xffffffffffff,%r10; and %r10,%rax               untag it
mov  0x10(%rax),%r10; cmp %r11,%r10; jne slow            same proto?
mov  %rax,%r8              the callee's own closure, raw, as the ABI wants
```

Three things about that sequence were each a measurement or a crash, and they
are the whole cost of getting this right:

- **`r8` is a raw `Closure *`, `R[a]` is a boxed Value.**  The ABI passes the
  compiled-from closure as a raw pointer (`jitRunCode` passes `Closure *cl`),
  so comparing the two directly never matches.  That was the first version:
  it cost exactly 3 instructions per call -- the compare and the jump -- and
  measured **+1.64%** with the fast path never taken.
- **`r8` is caller-saved scratch between ops.**  Generated code clobbers it
  freely (the generic call path itself sets `r8` to `want`), and the only copy
  that survives a nested call is the frame slot the prologue writes
  (`clsOff`).  The guard reads the proto from there.
- **The proto, not the closure.**  The compiled code is wired per *proto*, so
  every closure of that proto runs this same code, and the fast path is
  correct for any of them -- as long as the callee is entered with *its own*
  closure, which is what `mov %rax,%r8` above is for.  Comparing closures
  instead would work for a self-recursive `local function` and quietly fall
  back to the helper everywhere else.

Two deliberate omissions, both because they cannot change a result:

- **No `jitEnabled` or bail-limit check.**  `jitRunCode` refuses to *enter*
  code that is off or blacklisted; a frame that is already running compiled
  code does not become wrong because a nested call turned the JIT off, and
  `bails` is a heuristic, not a correctness gate.  A callee that bails is
  still handled: the fast path checks the return value and jumps to the
  helper, which re-runs the frame in the interpreter.
- **The profiler flag is checked, and it disables this path.**  `LJ_PROFILE=1`
  counts machine-code calls in `jitRtCall`, so a profile run has to measure
  the generic path rather than a fast path that hides work from the counters.
  Profiles of `fib` therefore show the helper, not this.

Instructions, `perf stat -e instructions:u`, best of 3, 16 repetitions of the
benchmark body in one process, one binary (`LJ_NOSELFCALL=1` is the A/B):

| benchmark | helper (self-call off) | self-call on | |
|---|---|---|---|
| **fib** | 7,901,710,843 | 4,628,151,370 | **-41.43%** |
| loops | 3,575,482,047 | 3,575,382,167 | -0.00% |
| closures | 1,709,077,969 | 1,708,997,827 | -0.00% |
| methods | 14,246,406,897 | 14,246,286,730 | -0.00% |
| strings | 452,560,697 | 455,582,789 | +0.67% |
| tables | 4,652,384,081 | 4,655,122,020 | +0.06% |
| type | 3,783,826,297 | 3,783,673,451 | -0.00% |
| **suite** | 36,321,448,831 | 33,053,196,354 | **-9.00%** |

`strings` and `tables` pay the guard where no call can be a self-call -- 12
instructions per static call site, and a filter that emitted the guard only
where `GETUPV` writes the callee register bought 0.08% and was not worth the
code, so the guard is emitted everywhere.  The cost is bounded and understood;
`fib` is not.

Wall clock, `just bench` (n=1, reps=7, best of the seven):

| benchmark | lj | LuaJIT | ratio | before |
|---|---|---|---|---|
| **fib** | **18.76 ms** | 20.13 ms | **1.00x** | 1.70x |
| loops | 25.81 ms | 11.43 ms | 2.26x | 2.26x |
| closures | 10.91 ms | 9.068 ms | 1.20x | 1.17x |
| methods | 80.15 ms | 0.4370 ms | 183x | 180x |
| strings | 1.525 ms | 0.5790 ms | 2.63x | 2.59x |
| tables | 22.06 ms | 10.05 ms | 2.20x | 2.12x |
| type | 18.11 ms | 27.45 ms | 1.00x | 1.00x |

`fib` goes from 1.70x LuaJIT to 1.00x -- the fastest implementation in the
run, 7% ahead of LuaJIT and 2.6x ahead of Lua 5.4 -- because the benchmark is
nothing but compiled-to-compiled calls.  The rest of the column is run-to-run
spread, not movement: a second run put `fib` at 19.45 ms against 21.51 ms, and
`closures` and `methods` differ between the two runs by more than the self-call
could have moved them.  The instruction table above is the load-independent
measure, and it is the one that says the guard costs `strings` and `tables`
0.7% and 0.06%.  Four tests in `tests/jit.test.lua` under "The direct
self-call" cover what the guard has to get right: an upvalue reassigned
mid-recursion, a callee reached through a global, a callee that bails back into
the interpreter with the same error, and two closures of one proto where the
fast path must pass the callee *its own* upvalues.

### Where the frame traffic actually is (measured, not yet taken)

Item 3 of the plan -- keeping values in registers instead of loading and
storing the frame per op -- is the largest remaining cost, and the gmatch scan
says how it divides.  The compiled inner loop is **236 instructions for eleven
Lua ops** (about 21 per op):

| | instructions | share |
|---|---|---|
| frame loads and stores (`-0x..(%rbp)`) | 33 | 14% |
| number guards (mask + compare + branch) | ~45 | 19% |
| data movement between registers | ~40 | 17% |
| the operations themselves, branches, calls | the rest | |

Two ways to attack it were checked against the bytecode and are **blocked for
this loop**, which is worth writing down before anyone tries them:

- **Hoisting the guards** needs a loop-invariant register.  Every operand in
  the scan comes from a `GETUPV` *inside* the loop (`GETUPV` at ops 17, 18, 22
  and 25 of the iterator), so no register is invariant, and the guard is
  guarding a value that was just loaded and could be anything.
- **Caching the upvalue values across the loop** would remove both the walk and
  the guard, and needs the body to be unable to run Lua.  Op 21 is `GETTAB`
  (`sbp[i]`, the byte load) -- metamethod-capable, so it can run Lua, and Lua
  can write an upvalue.

**The first piece of it is taken: the store a guard reads straight back.**
An op's result is stored to its frame slot in the register it was produced in,
and the next thing emitted is very often a guard on that same slot -- an op's
result is guarded by the op that consumes it -- which loaded it straight back
out of the frame it had just been written to.  The guard now tests the register
it is already in.

The safety argument is one comparison, and it is exact rather than a proof
about the code: the store records the emitted-code length right after itself,
and the guard uses the register only while that length is unchanged.  Nothing
has been emitted, so nothing can have overwritten the register -- and a label
emits no bytes, so a store followed by a branch target still counts.  There is
no dataflow analysis and nothing to get wrong about control flow.

The same cache covers the xmm side, where the win is larger, because an
arithmetic loop stores and reloads every result: a `movsd` that reads a slot
stored one instruction earlier becomes a register-to-register move, and when
the value is already in the destination register it becomes nothing at all.

| benchmark | reload | register | |
|---|---|---|---|
| loops | 3,578,565,936 | 3,418,103,127 | **-4.48%** |
| strings | 440,962,669 | 434,699,112 | **-1.44%** |
| tables | 4,211,377,200 | 4,178,716,867 | **-0.78%** |
| closures | 1,712,362,600 | 1,707,174,418 | -0.30% |
| methods | 14,262,775,165 | 14,250,623,273 | -0.09% |
| fib / type | -- | -- | within 0.02% |
| **suite** | 32,141,324,110 | 31,923,729,001 | **-0.68%** |

Best of 3, 16 repetitions, one binary (`LJ_NOPEND=1` is the A/B).  In the
gmatch scan the loop went 222 instructions to 217 and its frame accesses from
51 to 46.

**The wall clock moves far more than the instruction count**, which is the
interesting part and the reason to keep measuring both.  Best of 11: `loops`
26.10 -> 23.72 ms, `tables` 19.95 -> 18.24 ms, `strings` 1.347 -> 1.302 ms,
`fib` 18.41 -> 18.19 ms.  A load that reads a slot stored one instruction
earlier is a store-to-load forward, and the win here is that latency, not the
instruction: these loops are chains of exactly those, so one instruction off
per op is worth several percent.  A peephole like this cannot be judged by its
instruction count alone.

**The counter in a register: 9.4% fewer instructions, 4.2x the time, reverted.**
The obvious next step was the for-loop's own induction variable.  In `loops`
the counter is the loop's private state -- the FLOOP is the only thing that
writes it, and in a region where `loopRegs` holds nothing in the body can run
Lua or reach the frame -- so it can live in `xmm5` (free; 0-3 are scratch and
6-7 hold the step and the limit) with the frame flushed only at the exit and at
a bail.  It was built and it worked: the body reads the counter with
`movsd %xmm5,%xmm0`, the FLOOP updates it with `addsd %xmm6,%xmm5`, the loop
went from 21 instructions to 19 and its frame accesses from 9 to 6, and the
branch was right -- `loops` measured **-9.36%** instructions with nothing else
moving (`LJ_NOCTRREG=1` as the A/B, -1.01% over the suite).

The wall clock said the opposite, reproducibly and by two independent
measurements: `loops` 23.6 ms -> **99.3 ms**, and `time` on the same
`BI_N=8` workload 0.19 s -> 0.80 s.  Same loops, same three regions, same
seven runs, zero bails, identical sums.

That combination -- fewer instructions, correct results, 4.2x the time -- is
not a trade-off to be argued, it is a mechanism nobody has explained yet, and
an optimisation whose effect cannot be explained is not one to ship.  It was
reverted.  `perf stat -e instructions:u` cannot see that, and neither can a
test suite: the tests were green and the sums were right.

Round 28 ran the experiment that paragraph asked for, and two more, and the
idea is now ruled out on evidence rather than suspicion:

- **Placement.** `LJ_PAD=N` pads the region body with N no-op moves (three
  bytes each) and is still in the codegen for exactly this.  Sweeping it from
  0 to 96 bytes leaves `loops` at 0.19 s at every value, so the shipped
  baseline is not placement-sensitive and round 26's 4x was not an alignment
  accident.
- **The stale slot.** Re-landing the counter with the frame store *kept* --
  the register is the authority for reads, but every update still writes the
  slot -- is just as slow (0.80 s against 0.19 s).  So it is not the frame
  going stale that costs; it is reading the counter out of a register.
- **Where the cycles are.** `perf record -F 4000 -e cycles:u` puts 66% of them
  on three consecutive instructions of the `%` expansion and the accumulator
  add -- code that is byte-for-byte the same in both versions, in a loop that
  19.7 instructions per iteration instead of 22.

Measured both ways on the same binary: **1.78G cycles for 800M instructions
(IPC 0.45)** with the counter in a register against **444M cycles for 880M
instructions (IPC 1.98)** with it in the frame.  Same loops, same regions,
same runs, zero bails, same sums.

The shipped build runs `loops` at 880M instructions and 444M cycles
(`BI_N=4`, both counters measured): 1.98 IPC.  Whatever the register form is
doing, it is not doing more work -- it is running at 0.45 IPC, four times the
cycles for nine percent fewer instructions, with the code around it unchanged.
That is a microarchitectural effect and not a codegen one, and the next attempt
should start from the three findings above rather than from the idea.

What is left of the frame traffic is the store itself, and the loads that a
guard still makes when its operand was produced further back.  For a single
straight-line run a peephole on those is worth about 2% of the scan.

**The per-iteration FLOOP test is the next thing to take, and it is analysed.**
In `loops` the compiled loop is 21 instructions, and the back-edge is six of
them:

```
ucomisd %xmm3,%xmm6   ; step against zero
jp                    ; <- dead
jb   negative         ; <- the direction test
ucomisd %xmm7,%xmm0   ; counter against limit
jp                    ; <- dead
jbe  back
```

The two `jp`s are dead, and provably so, because the VM's own number test
already excludes NaN: `isNum(v)` is `(v & QNAN) != QNAN`, and a NaN double has
exactly those bits, so anything that passes a numeric guard -- every register
the region entry proves, and every value the FPREP accepted -- is a non-NaN
double.  `ucomisd` on two of those cannot set PF.

**Landed.**  A stronger form of the argument holds as well, and it does not
even need `stateSafe`: a NaN state cannot *reach* a region, because a loop
whose step, limit or init is NaN runs at most one iteration -- the interpreter
stops after one, or never starts -- and a region is only entered after 56.
So the branches were unreachable, not merely dead.

| benchmark | branches kept | branches removed | |
|---|---|---|---|
| loops | 3,418,255,230 | 3,098,046,842 | **-9.37%** |
| tables | 4,178,906,165 | 4,050,670,502 | **-3.07%** |
| type | 3,563,659,621 | 3,499,409,259 | **-1.80%** |
| closures | 1,706,698,584 | 1,703,598,436 | -0.18% |
| methods | 14,250,934,162 | 14,234,864,428 | -0.11% |
| strings | 434,904,846 | 434,286,891 | -0.14% |
| fib | 4,371,068,647 | 4,370,927,547 | -0.00% |
| **suite** | 31,924,427,255 | 31,391,803,905 | **-1.67%** |

Best of 3, 16 repetitions, one binary (`LJ_NONAAN=1` is the A/B).  Nothing
bails and no loop changes behaviour: the step's sign falls straight through to
the negative path, which is where a NaN went before.  Wall clock, best of 11:
`loops` 23.72 -> 23.18 ms, `tables` 17.98 -> 17.87 ms, `type` 17.27 -> 17.21 ms,
`strings` unchanged, `fib` and `closures` inside their own run-to-run spread.
The NaN cases were checked against PUC Lua both ways and are unchanged, and
they differ from it identically with the branches kept -- a pre-existing
deviation in lj's numeric for, not something this touched.

The direction test is the other three — now four, since the removal moved the
step's sign test next to it — and it needs work rather than a proof:
which comparison the back-edge makes (`<=` or `>=`) follows from the step's
sign, and the sign is loop-invariant but not known at compile time.  Hoisting
it means either specializing the loop body per sign (the emitter emits each op
once, so that is a structural change) or normalising the step at the prologue
-- swap the meaning of counter and limit, negate the step -- which is sound
only because `loopRegs` keeps the step and limit in registers the region owns,
leaving the frame's copies in the interpreter's orientation for a bail.  That
is the shape worth trying; it is three instructions and one branch.

The bigger prize is elsewhere:

### The shape proof is regions only, and the field-read case shows it

The same argument that lets a region skip the tag and kind checks on a `GETTAB`
applies to `GETFIELD`: the register is a proven, unwritten `O_TAB`, and a
table's kind cannot change.  Round 42 extended the candidate pass to field reads
and let the field probe skip those two tests, and **measured nothing at all** --
`methods` moved by 0.0005%, `tables` and `type` by the same nothing, the suite
by 0.001%.

The reason is placement, not the argument: **the shape proof only runs for
regions**.  `methods` is a whole-chunk compile, `region` is nil, and there is no
prologue to have proved anything -- so the flag is always false and the skipped
tests are never skipped.  Every benchmark with field-heavy code is in that
position.  Extending the proof to whole-function compiles is the prerequisite,
not the field-read plumbing; the plumbing is twenty lines and it is already
written, twice, in this document's history.

It was reverted: neutral is not a win, and the goal's rule is that a change
stays only if it beats the current numbers.

### The prologue proves what cannot change, and only that (landed)

`tables` is 2M array stores and 2M array loads, and profiling it shows **no C
helper above 2%** -- it is all generated code, which makes it the one benchmark
where code quality is the whole gap.  Both loops are *regions*, and in a region
the inline `SETTAB`/`GETTAB` fast path re-checks the same things on every
iteration:

```
an object?                    immutable  -- hoisted
kind is O_TAB?                immutable  -- hoisted
no flags (frozen/sealed)?     Lua can change it  -- stays
no metatable?                 Lua can change it  -- stays
index is a positive integer?  the loop changes it -- stays
t->alen / t->acap room?       a store changes it  -- stays
arr[ai-1] = v
```

Seven instructions leave each access in the two loops of `tables`: the tag test
is `mov`/`sar`/`cmp`/`jne` and the kind test is `movabs`/`loadb`/`cmp`/`jne`.
In their place the prologue of the region runs a load, a shift, a compare and
one byte load, once per entry.

**The rule is "immutable", not "cannot run Lua".**  The two attempts above both
asked the other question -- whether the region can run Lua and so change the
table under the guard -- and both failed on it.  The narrow form excluded the
loops it existed for; the wide form hoisted the metatable check, which made a
prologue guard that *fails* for an object-oriented `self`, and a failing guard
bails the region, so the loop ran one iteration per entry until the blacklist
dropped it to the interpreter -- `tables` was 2x slower.  A guard is only as
good as its failure mode, and a guard over a property Lua cannot change has
none.

Dropping the "cannot run Lua" requirement also drops the disqualification pass
it needed, and the candidate set becomes the simple thing it should have been:
a register an inline `GETTAB`/`SETTAB` reads as its table, which the region
never writes.  That is why `type` now benefits as well -- its region contains a
call, so the wide condition excluded it, and the call has nothing to do with
whether `t[i]`'s table can change kind.  It cannot.

Instructions, best of 3, 16 repetitions per run, one binary (`LJ_NOSHAPE=1` is
the A/B, so the two columns differ only in the sequence a table access compiles
to):

| benchmark | guard per access | guarded once | |
|---|---|---|---|
| tables | 4,659,039,989 | 4,211,278,766 | **-9.62%** |
| type | 3,787,686,507 | 3,563,920,303 | **-5.91%** |
| strings | 453,010,470 | 452,205,674 | -0.18% |
| fib | 4,629,624,362 | 4,629,689,303 | -0.00% |
| loops | 3,578,301,413 | 3,578,477,364 | -0.00% |
| closures | 1,711,659,245 | 1,711,729,292 | -0.00% |
| methods | 14,250,234,743 | 14,251,154,237 | -0.01% |
| **suite** | 33,069,556,729 | 32,398,454,939 | **-2.03%** |

Wall clock, best of 9: `tables` 22.11 ms -> 20.06 ms (**-9.3%**, 2.17x LuaJIT
-> 1.93x), `type` 17.84 -> 17.62 ms, everything else inside the suite's noise
band.

Two tests pin the design, and both fail against the version that hoists the
metatable check as well.  A table that gains a metatable *between* two runs of
an already-compiled loop must route its new keys through `__newindex`, and must
still be compiled afterwards; a loop over a table that has a metatable from the
start must stay compiled -- that one is the 2x-slower failure mode, and it is
caught as `jit.iscompiled` going false rather than as a wrong answer, because
the bail makes the *interpreter* produce the right answer.  Both tests take the
table as a loop-function *parameter*: a table that arrives through an upvalue
is re-loaded by a GETUPV inside the region, so it is never a candidate and the
proof is not exercised at all.  That is the one shape of this optimisation that
a test can silently miss.

The same question -- what can Lua reach -- was also wrong in the *other*
hoisted proof.  The sealed-foreign-callee check (see "An ffi call is inlined or
it is 21x more expensive") requires that nothing in the region can reassign the
callee upvalue, and it tested `OPAQUE`, which asks only whether an op can
*reach* a metamethod.  That misses a plain static `CALL` -- an op `OPAQUE` does
not list at all -- and a method lookup, where `Op.SELF` reaches `__index`.  Any
of them can call Lua, and Lua can reassign the upvalue the prologue hoisted.
No region in the suite emitted a seal before that fix and none emits one after
(the seal needs the call's destination register to be written by nothing else
in the loop, and register reuse for the accumulator write usually breaks that),
so the correction costs nothing measurable: `target/w/seal2.lua` is a probe that
does seal, and it measures 20,740,991 instructions against 20,739,720 either
way.

### The key checks are twelve instructions, and proving them away is blocked

`t[i] = i` compiles to 45 instructions an iteration, twelve of which are the key:
is it a number (`and`/`cmp`/`je`), is it an integer (`cvttsd2si`, `cvtsi2sd`,
`ucomisd`, `jne`), is it at least 1 (`cmp`/`jl`), is it below 2^32
(`movabs`/`cmp`/`jae`).  For a key that is the loop's own counter all four are
answerable at compile time, because the counter is an `FFLOOP` induction
variable -- integer constants in, `addsd` steps, kept inside `[init, limit]` by
the FPREP and FLOOP -- so inside the body it is a non-NaN double, integral, and
in range.  Ten of the twelve would go; the two that must stay are the array
bounds, which are what actually keeps the store inside `arr`.  `tables` is 12%
of the suite's instructions and both of its loops are `t[i]`-with-a-counter, so
this is the largest piece of item 1 that is not taken.

**Round 36 tried it and reverted, twice, and the reason it cannot be done as
written is the interesting part: the codegen has no numeric-constant decoder.**
It deliberately treats constants as opaque bytes and checks them at run time --
`m:load(rax, r12, 8 * (c - 1))` followed by the number guard, hoisted once per
region through `constNumOk` -- so `consts[k]` in the compiler is an eight-byte
string, not a Lua number.  An analysis that wants to know whether the loop's
init, limit and step are integers has to decode those bytes first, and nothing
in `src/jit` does that today.

The two builds also found two things worth keeping, both caught by the suite
rather than by reasoning:

- **A backward scan does not respect control flow.**  Taking the nearest write
  to each state register before the FPREP is unsound: a jump landing between
  those writes and the FPREP leaves the registers holding whatever that path put
  there.  The proof needs the three writes to be the ops immediately before the
  FPREP *and* every jump target in the proto checked against that window.
- **It never fires on source-compiled chunks anyway** while constants are
  undecoded, so the estimate above is unproven rather than available: the
  failure is not a slow loop but a store outside `arr`, and the first version
  compiled a corrupted loop that the suite reported as "attempt to index a
  non-table value".

**The decoder is the wrong place to solve this, and that is the conclusion
worth carrying forward.**  Round 38 built one -- `string.unpack("<d")` where
available, `ffi` otherwise, gated on the VM's own number test expressed in the
top 16 bits (`hi % 32768 == 0x7FFC`, since QNAN's low 48 bits are zero) -- and
the decoder itself works.  The *proof* around it is what fails, on a path with
no table access at all, which says the analysis is reading state that is not
what it thinks it is rather than the constants being unreadable.

The VM has the constants as real `Value`s.  `jitHotLoop` in `vm/interp.c` sees
the proto, the `FLOOP` pc and the `p->consts` array directly, so it can decide
"init, limit and step are integers with 1 <= init <= limit <= 2^32-1" in C and
pass that verdict to `jit._hotloop` as one extra argument.  No decoder, no
byte-level number test, no second guess at what a constant is -- and the Lua
side becomes a consumer of a boolean instead of an analysis.  That is where the
next attempt should start, with the traceback from the failing test in hand
before anything else is written.

The proof's three obligations do not change: the counter is integral, it is a
non-NaN double, and the key is the counter itself rather than something derived
from it and rounded.

### A 32-bit field does not need two instructions
### A 64-bit immediate cannot be built in a Lua double

The boxed nil/false/true values are `QNAN|1`, `QNAN|2` and `QNAN|3`, and the
codegen builds them in two instructions -- copy the mask register, add the low
bits -- at 27 sites, almost all of them on the hot side of a comparison or a
miss check.  `m:mov` with an immediate that does not fit in 32 bits emits a
single `movabs`, so writing the value out should be one instruction.

It is not, and the reason is worth knowing before anyone tries it again:
`0x7FFC * 2^48 + 1` needs 63 bits of precision and a Lua number is a double.
The arithmetic silently rounds back to plain `QNAN`, so the "boxed nil" becomes
a bare NaN tag and 22 tests fail.  The mask that works today (`2^48-1`) works
only because it happens to be exactly representable.  `M.mov` does carry an
exact path for a 64-bit immediate -- a `cdata` payload is read byte by byte
rather than through a double -- but that means building the constant in `ffi.u64`
arithmetic, and the assembler also runs where `ffi` is absent.  One instruction
per site is not worth that; the two-instruction form stays.

### A 32-bit field does not need two instructions to zero-extend

The inline table fast paths read the table's array length, its hash count and
its array capacity out of 32-bit fields, and each read was a 64-bit load
followed by `shl $32` / `shr $32` to clear the upper half.  A 32-bit load does
that for free -- writing a 32-bit register zeroes the whole 64-bit register on
x86-64 -- and `m:loadl` was already in the assembler, used by the string-length
fast path for exactly this reason.  Four sites, two instructions each, all of
them in the `SETTAB` and `GETTAB` fast paths; `tables`' store loop went from 45
instructions an iteration to 39.

| benchmark | before | after | |
|---|---|---|---|
| tables | 4,050,670,502 | 3,794,450,555 | **-6.32%** |
| type | 3,499,409,259 | 3,435,269,294 | **-1.83%** |
| strings | 434,286,891 | 432,539,960 | **-0.40%** |
| fib / loops / closures / methods | -- | -- | within 0.01% |
| **suite** | 31,391,803,905 | 31,069,416,494 | **-1.03%** |

Best of 3, 16 repetitions.  The benchmarks with no table access in their hot
loops are flat to 0.01%, which is the check that the change does what it says.
Wall clock, best of 11: `tables` 17.87 -> 16.97 ms and `type` 17.21 -> 16.69 ms
-- the two that moved in instructions are the two that moved in time, by about
the same proportion.

### An upvalue read is five loads, and only the last one can change

Reading an upvalue walks closure -> `cl->upvals` -> `Upval` -> `u->slot` ->
value: five loads for one value, and the gmatch scan reads four upvalues per
byte it scans (`slen`, `sbp`, `lo1`, `hi1`).  Only the last of those loads can
change while a frame runs, so generated code now resolves each `Upval`'s slot
pointer once, in the prologue, into a frame slot, and a GETUPV is two loads
and a store instead of five loads and a store.

It is sound because both halves of the walk are fixed for the life of the
frame.  `cl->upvals[i]` is set when the closure is created, and `u->slot` only
moves when the upvalue closes -- which happens when the frame that owns it
returns.  A frame running this code is inside a call from that frame, so it
cannot have returned, or the upvalue was already closed and the pointer is
`&u->closed`, equally fixed.  A value written through the pointer is still read
through the pointer, so nothing is cached but the address.  (lj has no
coroutines, so a frame cannot be suspended and resumed while an owner returns
underneath it; if that changes, this and the closure slot both need revisiting.)

Two things the implementation had to respect, both measured:

- **The fill has to earn itself.** It costs five instructions per upvalue per
  *call*, while a read saves three -- so a small hot function that reads each
  upvalue once loses.  `fib` is 14 ops and one upvalue and measured **+1.86%**
  with an unconditional cache.  The cache is therefore only reserved for protos
  of 25 ops or more, which leaves `fib`, `loops`, `tables`, `type`, `methods`
  and `closures` within 0.02% of where they were.
- **`compileProto` is at Lua's 60-upvalue ceiling** (see the comparison-fusion
  section below), so the change introduces no new binding: the cache slots are
  addressed as `clsOff - 8*k` instead of through a table, the condition is
  written out at each of the three sites instead of being named, and the A/B
  knob is read with `os.getenv` inline rather than into a local.  A file-level
  local it references -- or an inner local a nested emitter captures -- is one
  binding too many and the whole bundle stops building.

Instructions, best of 3, 16 repetitions, one binary (`LJ_NOUPVCACHE=1` is the
A/B):

| benchmark | walk every read | cached | |
|---|---|---|---|
| **strings** | 456,036,854 | 442,750,154 | **-2.91%** |
| fib, methods | | | +0.00% |
| closures | | | +0.02% |

Wall clock (`just bench`, n=1, reps=7): `strings` is **1.376 ms against Lua
5.4's 1.392 ms** -- ahead of it for the first time, where the previous
measurement was 1.525 against 1.385.  It is also the first change this session
to move `strings` rather than `fib`, and it moves it in the direction the
benchmark was singled out for.

### An ffi call is inlined or it is 21x more expensive

Two hypotheses about `strings` died to measurement here, and the measurements
are worth keeping.

The first was that `table.concat`'s per-item `libc.memcpy` was not inlined.  It
is: a loop calling `libc.memcpy` through an **upvalue** -- the shape the
standard library has -- costs 88 instructions per call (measured by
differencing a loop with the call against the same loop without it).  An ffi
call that is *not* inlined costs about 1912 instructions, so the difference is
21x, and nothing in a profile shows which one you have.

The second is a limitation that difference exposes: `traceCall` recognises
`_G[K]`, `upvalue(k)[K]` and a bare `upvalue(k)`, plus the MOVE in front of a
local callee -- but a callee held in a **local register** is not resolved, because
resolving it needs the value at compile time and a register has no closure to
read it from.  The same loop with `libc.memcpy` reached through a local cost
22.6 ms against 1.55 ms through an upvalue.  User code that does
`local memcpy = libc.memcpy` at chunk scope pays that, and it is written down
here rather than fixed because the fix is a compile-time value analysis, not a
guard: the runtime check that makes the upvalue shape safe (`info.guardv`)
cannot help resolve a value the compiler never sees.

### A comparison whose result is never a value (landed, on by default)

`if x < y then` is LT/LE followed by a JF on the value the comparison just
wrote, so the boolean exists only for that test.  Compiling the pair to a
compare and a branch is worth about 9% of the instructions in a byte-scanning
loop: the gmatch scan's inner loop is 254 instructions per byte, and its three
comparisons (about 25 instructions each, plus 5 for the JF that tests one) are
a quarter of that.

**Status: landed, on by default** (`LJ_NOCMPBRANCH=1` restores the boolean).
A comparison followed by a JF on its destination compiles to one compare and
one branch: no boolean boxed, none tested.

There are two folds, and the difference between them is what happens to the
boolean.

**The proven fold** drops it.  Its proof is small and deliberately so: **the
comparison's destination must be written by that comparison and by nothing
else, and read by the JF and by nothing else.**  Then the boolean cannot
escape -- no other op can see it, no upvalue can (a register a sub-proto
captures is excluded), and nothing can jump straight to the JF.  The analysis
keeps its state in arrays indexed by register, reused between calls, so it
allocates nothing and never walks a table with `pairs`.

**The plain fold** keeps the store, on both paths, and only replaces the JF's
load-and-test with the flags the comparison already set: falsy branches to the
JF's target, true falls through to the op behind it, and each path stores its
own boolean before it goes anywhere.  It needs no proof at all, because the
register file ends up exactly as the interpreter would have left it -- the
branch is the only thing that changed.  That is 12 instructions where the
unfolded pair is 18.

The plain fold is the one that fires.  The proven fold wants the destination
written once in the *whole proto*, and the compiler reuses temporaries hard --
the gmatch scan loop writes the same register from a GETUPV, an ADD and the
comparison itself -- so the proven fold is rare and the loop it was written
for was getting nothing.  In that loop's compiled body, 232 instructions
became 222, three pairs at 18 becoming 12 with one already proven.

| | instructions | |
|---|---|---|
| fib | 4,629,822,075 -> 4,371,040,674 | **-5.59%** |
| strings | 452,389,174 -> 440,669,036 | **-2.59%** |
| loops / closures / tables / type | -- | within 0.02% |
| methods | 14,250,687,102 -> 14,261,879,096 | +0.08% |
| **suite** | 32,398,878,871 -> 32,138,396,753 | **-0.80%** |

Best of 3, 16 repetitions, one binary (`LJ_NOLAXBRANCH=1` disables the plain
fold alone; `LJ_NOCMPBRANCH=1` disables both).  The `methods` column is the one
loss, 0.08%, and it is code layout rather than a changed path: the profiler
reports the same regions compiled, the same runs, the same helper counts and
zero bails either way.  Wall clock, best of 9: `fib` 18.71 -> 18.31 ms,
`strings` 1.396 -> 1.348 ms, `closures` 10.75 -> 10.34 ms, `loops` 26.28 ->
25.91 ms, and `methods` 77.61 -> 78.04 ms.

Two tests cover what the plain fold has to get right, and both fail against a
version that omits the store.  One compares once and reads the boolean with
*two* ifs (`f(5)` is 52 rather than 22 without the store); the other checks the
NaN rule, since the fold branches on the flags and `jp` has to come first.  The
suite already had a third: "an upvalue rebind mid-call is seen by the guard"
catches the same bug.

That last part is the whole story of this feature.  It is worth 2.3% on
`strings` and nothing anywhere else, and three earlier versions of the analysis
cost far more than that:

| analysis | build phase | gmatch phase | suite, fusion on |
|---|---|---|---|
| backward-sweep liveness fixpoint | 96,655,154 (+28%) | 318,535,826 (+137%) | +0.08% |
| worklist fixpoint | 90,125,066 (+20%) | 256,206,556 (+91%) | -- |
| per-register lists, fixpoint | 79,742,627 (+6%) | 144,276,049 (+7.5%) | -- |
| **one pass, no iteration** | **75,182,070 (baseline)** | **134,141,229 (baseline)** | **-0.12%** |

Two traps in that table are worth keeping:

- The first measurement said `fib` improved 8.70%.  It had not: the *analysis*
  was running inside the measured workload and shifted where the hot threshold
  fired, which moved the interpreted/compiled mix of the run.  A cheap analysis
  made the win disappear.  Nothing in this file is a win until it survives a
  cheap version of itself.
- The second measurement said `strings` regressed 20%.  That was also the
  analysis -- the JIT profiler counts `jitRtLen` for the *compiler's* own
  `#list` operations, because the compiler is Lua running inside the VM.  A
  profiler that shares a process with the thing it profiles will bill you for
  the compiler.

Final numbers, instructions, best of 3, 16 repetitions, one binary
(`LJ_NOCMPBRANCH=1` is the A/B):

| benchmark | fusion on | off | |
|---|---|---|---|
| **strings** | 449,949,972 | 460,535,605 | **-2.30%** |
| methods | 14,252,395,637 | 14,272,803,767 | -0.14% |
| closures | 1,713,317,089 | 1,714,689,991 | -0.08% |
| type | 3,789,391,495 | 3,792,489,201 | -0.08% |
| tables | 4,660,833,935 | 4,663,932,794 | -0.07% |
| loops | 3,579,618,839 | 3,581,719,347 | -0.06% |
| fib | 4,631,684,712 | 4,632,358,708 | -0.01% |
| **suite** | 33,077,191,679 | 33,118,529,413 | **-0.12%** |

Wall clock (`just bench`): `fib` 18.65 ms (1.00x, ahead of LuaJIT's 20.68) and
`strings` 1.352 ms against Lua 5.4's 1.344 -- parity, inside the run-to-run
spread of the suite.

What is kept from the attempt is the design, because a future attempt should not
rediscover it:

| benchmark | fusion on | off | |
|---|---|---|---|
| **fib** | 4,226,085,723 | 4,628,752,245 | **-8.70%** |
| loops | 3,584,685,608 | 3,576,221,210 | +0.24% |
| **strings** | 532,205,672 | 443,078,342 | **+20.12%** |
| tables | 4,669,039,535 | 4,655,961,835 | +0.28% |
| closures | 1,721,492,985 | 1,709,822,226 | +0.68% |
| methods | 14,256,179,900 | 14,247,579,279 | +0.06% |
| type | 3,798,872,145 | 3,784,515,045 | +0.38% |
| **suite** | 32,788,561,568 | 33,045,930,182 | -0.78% |

`strings` is the one to understand before this can be turned on.  Profiling it
with the fusion on shows `jitRtLen` called 70514 times against 4577 -- and
tracing the helper's argument shows every extra call is for a **table**.  The
results are identical, so nothing is computed wrongly; the same `#` sites are
simply *executed about five times as often*, which is what a control-flow
difference in the fused loop looks like from there.  The branch conditions
themselves check out (`jp` then `jae` for LT, `jp` then `ja` for LE, against
the target `i + 2 + jf[3]`, which is the JF's own target), so the remaining
suspects are the loop-invariant-register analysis that also reads `chainSkip`,
and the interaction between a skipped store and the `numericReg` proofs.  Until
that is settled the fusion stays behind the flag: the suite total is 0.78%
better with it on, which is not worth a 20% regression on the benchmark that
was singled out.

### What the fusion actually cost

The first measurement of the fusion showed `strings` **+20.12%** and the suite
+0.78% the other way, and the 20% turned out to be **the analysis, not the
generated code**.  Two measurements say so:

- The fused set for the phase was *empty* -- the analysis returned "fuse
  nothing" -- and the phase still cost 28% more instructions.
- Tracing the helper the JIT profile blamed (`jitRtLen`, 4577 calls -> 70514,
  every extra one on a *table*) showed it was the analysis's own `#list`
  operations: `jitRtLen` is the general `#`, and the compiler is Lua running
  inside the VM, so its table lengths are counted by the same profiler.

So the analysis was costing millions of instructions per benchmark, and the
fixes, in order of what they bought:

| analysis | build phase | gmatch phase |
|---|---|---|
| backward-sweep fixpoint | 96,655,154 (+28%) | 318,535,826 (+137%) |
| worklist fixpoint | 90,125,066 (+20%) | 256,206,556 (+91%) |
| per-register lists, no liveness pass | 79,742,627 (+6%) | 144,276,049 (+7.5%) |
| baseline (no analysis) | 75,182,070 | 134,141,229 |

The last step replaced the liveness fixpoint with a rule that needs one pass:
**the comparison's destination must be written by that comparison and by
nothing else, and read by the JF and by nothing else.**  Then the boolean
cannot escape -- no other op can see it, no upvalue can (captured registers are
excluded), and nothing can jump straight to the JF.  The per-pc read/write sets
that fed the fixpoint are gone with it; the pass now notes each register's
readers and writers directly, which is four fewer tables per op.

The analysis got even here only after another change: **it no longer walks any
table with `pairs`**.  Every set carries an append-only list of its keys and every
iteration is `for i = 1, #list`, which is what made it stop hanging (see the
traversal section below) -- and the fused set it returns is a dense array that
codegen walks numerically for the same reason.

What it took, all of it measured or forced:

- **"Nothing can observe it" is liveness, not "no other reader".**  The
  compiler reuses a comparison's destination for a live local (`while pos <=
  slen + 1` writes `pos`), so that register is read all over the function --
  before the comparison and after some later write to it.  The question is
  whether the boolean is live on either edge out of the JF, which needs a
  liveness fixpoint over the ops.
- **A comparison reading its own destination is not a second reader.**  `LE
  R2, R2, R3` reads R2 before it writes it, and that shape is everywhere.
- **Reads and writes must be keyed by pc, not by register.**  The first version
  built per-register sets and then indexed them with a pc.
- **A closure's captured registers are the child proto's `upvals` entries.**  An
  upvalue reads the register whenever its closure runs, which program-order
  liveness cannot bound, so a captured register must never be fused.  vm/interp.c
  addresses them as `&slot0[-d]`, so an entry `d > 0` *is* the enclosing
  register number.  Marking only those keeps the fusion alive in a function
  that makes closures.
- **The marking has to happen after the pass that records jump targets.**
  That pass skips `chainSkip` ops too, so marking first loses the label the
  fused branch jumps to (`asm: undefined label 'pc6'`), the compile fails, and
  the function silently stays interpreted -- which measured as a 5.5 ms
  regression on `fib` and looked like a slow optimization rather than a failed
  compile.
- **No new binding in `compileProto`.**  It is at Lua's 60-upvalue ceiling: a
  file-level local it references, or an inner local a nested emitter captures,
  is one binding past the limit and the whole bundle stops building.  The
  analysis therefore lives at file level in `jit/init.lua` and its result
  travels on the reflected proto table, which costs codegen nothing.

### A `pairs` loop that never ends (open, mechanism identified)

Found by the analysis above walking into it; it is what keeps that analysis
opt-in.

**What happens.** An *interpreted* `pairs` loop over a small table never
terminates.  Traced with the traversal instrumented, the keys came out as
`1, 2, 3, 4, 0, 4, 0, 4, ...` -- a five-key set that a bounded counter walked
more than 200000 times.  The table itself is not corrupt: dumping `next`'s view
of the hash part showed cap 16, alen 1, n 6 and each key in exactly one slot.
The sets the analysis iterates were tiny (at most five keys) and -- after the
fixpoint below was rewritten to be delete-free -- built by insertion only, so
this is not "modified during traversal".

**The mechanism.**  `natNext` resumes a hash walk at
`findSlot(t->slots, t->cap, k) + 1`, and for a *numeric* key it first checks
`k >= 1 && k <= t->alen`: a key whose index is inside the array extent resumes
**in the array**, not in the hash.  A key can be in the hash and still satisfy
`k <= alen` -- it was added while `alen < k` (so `tabSet` sent it to the hash),
and later stores grew the array extent past it.  `tabSet`'s own hash check
normally keeps that key where it is ("a key already in the hash part stays
there"), so the two poles stay disjoint for stores that go through `tabSet` --
but the traversal then restarts: `next(t, 4)` resumes at the end of the array
and scans the hash from slot 0, which yields `0`; `next(t, 0)` scans forward
from slot 0, which yields `4` again.  Two keys, alternating forever.

**What was tried and does not reproduce it** (so it is not retried):

- Grow, delete every key, re-add them, then iterate -- including the exact
  sequence that produced the bug, replayed in a fresh process.
- A sparse key first (`t[5]`, then filling 1..5) -- `tabSet`'s hash check sends
  the later store to the hash and the array extent stays below the key.
- Anything with the JIT off: `LJ_NOJIT=1`, `LJ_JIT_HOT=1000000` and
  `LJ_NOREGION=1` all behave the same, which is the strongest hint that the
  trigger is a table state, not a compilations state.

The remaining suspect is the one path that writes the array extent *without*
`tabSet`'s hash check: `tabSetListPrefix` (SETLIST, i.e. a `{...}` constructor),
which stores `arr[j]` directly and raises `alen` to the list length.  A
constructor that fills past a key already parked in the hash by an earlier
sparse store is exactly the missing reproduction.

**The way around it, and it worked:** the analysis does not iterate hash-keyed
sets any more.  Every set carries an append-only list of its keys and every
walk is `for i = 1, #list`, which never calls `next` -- and the fused set comes
back as a dense array that codegen walks numerically too.  That is what turned
the analysis from "hangs the compile" into "works, and is one unexplained
regression away from being on by default".

**Also changed, and kept:** the liveness fixpoint below builds its sets without
ever deleting a key -- `(successors | reads) - (writes - reads)` is computed by
testing each candidate on the way in rather than by deleting keys afterwards.
That is a genuine improvement on its own terms (a set that only grows cannot
interact with a traversal) and it did not make this bug go away.

### The embedded images can fail to inflate, and it is not the image### The embedded images can fail to inflate, and it is not the image

Adding the self-call changed the jit bundle's bytecode, which changed what
`gzip -9` produced for it, and the next build started with

```
lj: corrupt embedded image
```

The image was fine: `zlib` decoded it, and the `inflate()` in `vm/inflate.c`
decoded the stdlib and compiler bundles out of the same build.  Only the jit
bundle failed, and it failed on its **last block**:

```
block type=2 last=0 at=0
...
block type=1 last=1 at=86912        <- a fixed-Huffman block
  huffBuild n=30 left=2048 max=5    <- the fixed *distance* alphabet
```

The fixed distance alphabet is 30 codes of length five, which leaves two of
the 32 codewords unused, and `huffBuild` rejected any code with an unused
codeword -- so the decoder refused a valid stream that happened to end in a
fixed-Huffman block.  gzip picks that block type for the tail of an image when
it comes out shorter, which depends on the *bytes being compressed*: any
change to the bytecode can flip it, so this was a latent build failure waiting
for an unrelated edit.  (zlib never validates the fixed distance table.)

The fix is to accept a code with unused codewords (an over-subscribed one is
still an error, since that is not a prefix code).  It cannot invent a symbol:
`huffDecode` looks a codeword up, finds nothing, runs off the end of the
length walk and returns -1, which fails the block exactly as a corrupt stream
should.  A block with no matches -- a distance alphabet of one code of length
zero -- is the same shape and is equally legal.

## Why `strings` is 2.4x LuaJIT, measured phase by phase

The benchmark is 2.16-2.43x LuaJIT's time, and it divides into three phases that
can be timed separately (500 reps each, wall clock, one process per phase, so
the numbers do not depend on `os.clock` being trustworthy):

| phase | lj | LuaJIT | PUC 5.4 | lj vs LuaJIT |
|---|---|---|---|---|
| build 5000 `"item"..i` | 260 us | 160 us | 800 us | 1.6x slower, **3x faster than 5.4** |
| `table.concat(parts, ",")` | 240 us | 40 us | 120 us | **6.0x slower** |
| `for w in gmatch(s, "[^,]+")` | 1020 us | 440 us | 560 us | **2.3x slower** |
| **total** | 1520 us | 640 us | 1480 us | **2.4x** |

The gap decomposes exactly: gmatch +580 us (66%), concat +200 (23%), build +100
(11%) -- the whole 880 us difference.

**Both gaps are implementation language, not code quality.** LuaJIT's and PUC's
pattern matcher and `table.concat` are C; lj's are self-hosted Lua, which is the
project's design decision.

- `table.concat` is the clearest case: LuaJIT's C builtin does 5000 pieces in
  40 us, lj's Lua loop with one `libc.memcpy` per piece takes 240 us **even
  compiled as a region**, and PUC's C version (120 us) beats it too. The loop is
  compiled and does not bail; it is simply a Lua loop doing what a C loop does.
- `gmatch` is the scan: lj's compiled inner loop is **215 instructions per
  scanned byte** (disassembled; it is one Lua op per byte of `[^,]+`), where a C
  matcher's inner loop is ten to fifteen. Per byte that is a 15-20x difference,
  and the totals are only 2.3x apart because both VMs pay a large per-*match*
  cost: substring creation is the top symbol in **both** profiles (`newStr`
  9.7% for lj, `lua_pushlstring` 5.2% for LuaJIT), and the iterator call itself
  is `jitRtCall` at 4.4% of lj's gmatch cycles.

**The collector is not involved.** In lj's profile of the whole benchmark there
is no `gcCollect` at all -- `gcAlloc` 0.17% and `gcShutdown` 0.53% (process
exit) are the only GC symbols. Allocation is visible (`newStr` 8.8%), collection
is not. LuaJIT's profile has the same shape.

**Found while checking that: lj's standard library has no `collectgarbage`.**
`type(collectgarbage)` is nil, and `collectgarbage("count")`, `("stop")`,
`("step")`, `("collect")` all fail with "attempt to call a non-function value",
where LuaJIT and PUC implement them. That is a compatibility gap rather than a
performance one, and it is why the first attempt at a GC measurement here died
silently.

### Where inside `table.concat` the time goes

The phase split above says the gap is implementation language.  That is true and
too glib: a JITed Lua loop *should* approach a C loop, so the question is which
part of it does not.

`table.concat`'s loop **is** compiled -- its region is entered on the first call
(`calls=1, bails=0`), and the JIT is worth 6.1x on it in instructions:

| | JIT off | JIT on |
|---|---|---|
| one call, 5000 pieces | 21,910,034 | 3,582,702 steady state |
| the first call | 21,910,034 | 36,843,172 (includes ~14.9M of compiling) |

Nothing is lost to the trigger: the region compiles inside the first call, and
the interpreted part is ~56 of 5000 iterations, about 1%.  What *is* real is the
compile's own cost -- ~14.9M instructions, four calls' worth -- which is nothing
across a benchmark's 16 bodies and everything for a program that calls it once.

**The bug found here is fixed (landed).**  `table.concat`'s *whole-function*
compile used to bail on **every** invocation -- 17 calls, 17 bails, then
blacklisted -- so everything outside the loop (prologue, epilogue, and any op
that is not in the region) ran interpreted for the life of the process.  A
standard library function that never runs compiled is exactly the thing this
document's premise says should not exist.

The cause was the `EQ` op's general emission in `src/jit/codegen.lua`: both
operand guards bailed when the operand was *not* a cdata (`bailIf("jne")`), but
the operand here is a **string** (`c == sep`), so every iteration bailed on its
first comparison.  The guards are there for `__eq`, which only a table operand
can reach -- a string or closure equality is a tag/pointer compare the emitted
code handles exactly like the interpreter -- so the fix is `bailIf("je")` at
both sites: bail for `O_CD` only and let everything else fall through to
`cmp r11, 1; jne eqf` (false).  Tables still `bailTo()` for `__eq`.

Verified after the fix, with the counters read out of the live `Jit` struct
(`bails` at +32):

```
forced whole-function compile:  calls=0  bails=0
concat(parts, ',')  ->  true  calls=7  bails=0
concat({'a','b'},'-')-> true  calls=8  bails=0
concat({'a','b'})   ->  true  calls=9  bails=0
concat({}, ',')     ->  true  calls=62 bails=0
```

The whole-function compile now runs clean, so no `@jit.on`-style annotation is
needed for `table.concat` and none was added.

**Where the instructions are.**  The compiled region is **837 instructions per
iteration** (disassembled) -- 297 `mov`, 91 `cmp`, 71 `add`, 53 `jne`, 48 `jmp`,
38 `and`, **36 `movabs`**, 35 `je`, **17 call sites**, and **151 frame
accesses**.  The `movabs` are the runtime-helper addresses, materialised inside
the loop at every helper call site; the frame accesses are the per-op
load/store of item 3 of the plan.

The helper counters say the inline paths are working -- `gettab` is called
**zero** times, `len` in 2.6% of length ops, `call` in ~1% -- so this is not
slow-path traffic.  It is the size of the emitted fast paths themselves: ~20
instructions per Lua op, plus an inlined foreign call that the earlier section
measures at ~88 instructions, where C's `table.concat` pays one call of ten or
so and a `memcpy` of five.

That last one is the most concrete lead in this whole document: an inlined
`libc.memcpy` costing ~88 instructions is *more* than a plain call to it, and the
21x figure that justified inlining was measured against the *unresolved* path
(1912 instructions), not against a resolved call.  The next measurement worth
making is a foreign call in a loop with the inline disabled against the same
call resolved and called.

Where the leverage actually is, in order: the per-byte scan (a matcher fast path
for "scan to a literal delimiter" -- `string.find(s, sep, pos, true)` -- would
collapse the common case to a C loop, which is a standard library change and not
a JIT one); the per-match protocol (substring creation and the iterator call);
and `table.concat`'s per-piece Lua loop, which no amount of codegen will turn
into a C loop.

### The `gmatch` scan: a compiled iterator is not the win (measured, rejected)

The scan is the 66% phase, and the obvious target was the one thing that is not
compiled in it: the iterator closure.  The outer `for w in it do` loop compiles
as a region, so the iterator is only ever *called from compiled code* -- and
nothing in that path ran the hot counter, so it stayed interpreted forever.  The
gap is real and reproducible: `timeout 10 ./vm/target/lj` on
`for w in string.gmatch(s, "[^,]+") do ... end` has `p->calls` stuck at 1 for the
whole run while the region around it compiles on schedule.

**Fixed and then rejected on measurement.**  The deferral mechanism works: count
the closure's hot counter in `jitRtCall`'s two direct-entry paths, notify only
at a safe point (a new `jitDepth` counter around every compiled invocation, with
a small `jitPending` queue drained where `jitDepth` returns to 0), and the
iterator does compile -- `calls=150021 bails=0` in the compiled path, versus a
counter frozen at 1 before.  It is worth ~5% of the *scan phase* wall clock in
isolation and **nothing at all** on the workload:

| | pre-change | with the deferral |
|---|---|---|
| `strings` whole workload, best of 200, 6 interleaved runs | 1146-1176 us | 1148-1180 us |
| instructions, same workload | 221,277,428 | 223,260,371 (+0.9%) |
| instructions, scan-only probe | 636,954,249 | 655,898,070 (+3.0%) |

The reason is not "compiled is slower".  The per-byte cost is what governs this
phase, and it was measured directly, four ways, all with the JIT on:

| probe (one pass over the 43,892-byte subject, 5000 matches) | us/rep |
|---|---|
| `for i = 1, L do n = n + 1 end` (empty loop, same trip count) | 165 |
| `n = n + sbp[i]` — raw byte read through a refined pointer | 350 |
| the real inner scan shape, `sbp[pos + n2 - 1]`, in a compiled function | 600 |
| the same scan as a **closure** — one call per match, as an iterator | 700 |
| the same closure, plus `string.sub` per match (i.e. `gmatch`) | 1100 |
| the original `gmatch` | 1265 |

So `gmatch`'s 1265 us is 700 of scan, ~400 of substring creation and iterator
protocol, and the rest dispatch.  Forcing the iterator proto to compile directly
(`jit._hot` on the closure the stdlib returns, held by a wrapper) moves the whole
workload from **1101 to 1049 us** -- 5%, not the 4x the "it is interpreted" theory
predicts.  That is the honest answer to why compiling the closure is not the win:
the cost is the *number of byte-by-byte steps*, and moving them between the
interpreter and compiled code does not change that number.  Rejected, reverted,
and recorded here so it is not re-attempted as an "obvious" fix.

**Confirmed a second time, from the other direction.**  The deferral mechanism was
built again with the re-entrancy guard in place (see below) and the result is the
same:

| | pre-change | with auto-compile of the iterator |
|---|---|---|
| `gmatch` phase, 6 interleaved pairs | 1105-1130 us | 1110-1130 us |
| instructions, whole workload | 7,679,929,312 | 7,822,648,249 (**+1.9%**) |
| official suite, `strings` | 2.33x | 2.37x |

So the closure *does* compile automatically now and it is worth nothing.  Two
independent measurements, one by forcing `_hot` by hand and one by making the
runtime do it, both say the same thing.

**`LJ_JIT_HOT` is not a tuning knob for this.**  A sweep from 4 to 200 on the
whole `strings` workload, best of three processes at each setting, is flat:
0.93-0.98 s across the entire range.  Whatever the threshold decides about which
protos get compiled, it does not change this workload's throughput.  (`LJ_JIT_HOT`
does matter for *startup* -- a low threshold compiles more, sooner -- so it stays
at 56; it just is not a lever here.)

### The scan is already the fastest thing Lua can express for it (measured, four ways)

This is the measurement that settles the phase.  Each row is a gmatch-shaped
iterator over the same subject, all with the JIT on, 200 passes:

| scan implementation | s / 200 passes | us per pass |
|---|---|---|
| the stdlib's pointer scan (`sbp[pos + n2 - 1]`) | 0.23 | 1150 |
| `string.byte` per byte (a VM native, ~35 ns a call) | 0.40 | 2000 |
| `string.find(s, ",", pos, true)` per match | 0.60 | 3000 |
| `libc.memchr` per match through the ffi | 1.34 | 6700 |
| `for w in string.gmatch(...)` (the stdlib, for reference) | 0.27 | 1350 |

**LuaJIT is the control here, and it loses the same way.**  Run the first three
through `luajit` and its *Lua-level* matchers are much slower than its own
`string.gmatch` -- because LuaJIT's `gmatch` is not a Lua matcher at all, it is
`lj_str.c`'s `match()` written in C.  Against this workload lj's interpreted
matcher beats LuaJIT's hand-written Lua matcher; what it cannot beat is LuaJIT's C.

The reason the two "let C do the scan" rows lose by 3-6x is a property of this
VM's call path, and it is worth stating as a rule.  Measured on a loop whose body
runs 5000 times, 400 reps (2,000,000 calls a row), subtracting the empty loop:

| call, once per match, from a compiled loop | ns per call |
|---|---|
| the empty loop (no call) | 5 |
| `string.byte(s, i)` — a VM `Native` | 35 |
| `libc.memchr(...)` — an ffi-bound foreign function | 170 |
| `libc.memmem(...)` — an ffi-bound foreign function | 170 |

> **A VM native costs ~35 ns a call from compiled Lua; an ffi binding costs ~170.**

The 135 ns difference is the ffi call's marshalling and pointer boxing, and it is
what kills every "scan in C" design that goes through `ffi.lib`: at 5000 matches a
pass it adds **675 us** before the scan does any work at all.  A C scanner would
have to be a `Native` (a plain C function pointer the VM calls directly, like
`string.byte`, `string.sub` and `string.find`) and would have to be called once per
*pass*, not once per match — which is a different `gmatch`, not a faster one.

**Where that leaves it.**  The scan is 44,892 bytes through a compiled loop whose
loop-carried index and count are reloaded from frame slots every iteration; the
floor for that shape in *any* Lua implementation is the 165 us empty loop plus a
read and a compare per byte.  Measured, that is the 1150 us row above.  A version
that scanned with C would need to be a `Native` (not an ffi binding) and would
have to be called once per *pass*, not once per match -- which is a different
`gmatch`, not a faster one.

### The one honest bug found in this area: a foreign call inside a **region** never inlines (open)

Chasing the 170 ns ffi call above turned up a real defect, and it is a codegen
defect rather than a library one.  Measured, one call per iteration of a compiled
loop, `instructions:u` for 200 x 5000 iterations against an empty loop at
100,137,887:

| body | instructions | per call |
|---|---|---|
| empty loop | 100,137,887 | 0 |
| `n = n + string.byte(full, i)` (a VM `Native`) | 428,227,165 | **~64** |
| `n = n + libc.strlen(full)` (ffi) | 5,138,031,883 | **~1000** |
| `n = n + (libc.memchr(...) ~= nil and 1 or 0)` (ffi) | 2,003,871,889 | **~380** |

`jitRtCall` and `callForeign` are the top two symbols in the profile of that loop:
the ffi call is taking the **generic runtime path** instead of the inlined bare
call the module docs promise.  The reason is in `reflect.traceCall`, which
recognises the chain that produces a foreign callee by *position*:

```lua
-- libc.memchr(base, 44, len) inside a hot loop compiles to:
--   66 GETFIELD 19 2 9   ; R19 = R2["memchr"]      <- container in R2, not R20
--   67 MOVE     20 9 0   ; arg 1
--   68 LOADK    21 24 0  ; arg 2
--   69 MOVE     22 10 0  ; arg 3
--   70 CALL     19 4 2
```

The two-op shapes require the container register to be `r + 1` (`g2[3] == r + 1`).
That holds when the compiler emits the chain right before the call — which is
what a **whole-function** compile sees, and why `table.concat`'s `libc.memcpy`
does inline.  Inside a **region** it does not: the container was loaded outside
the loop and lives in a register of the enclosing function, so it can be any
register at all (R2 here, `r - 17`).  Every foreign call in every hot loop is
therefore rejected, and hot loops are exactly where inlining matters.

`traceCall` also scans backwards with `while j >= 1` and has no notion of the
region's start, so inside a region it can walk out into the enclosing function's
ops and name an unrelated register — a second, latent unsoundness in the same
place.

**This is not landed.**  Two attempts were made and both were reverted:

- Relaxing `g2[3] == r + 1` to "any register" without a proof: 13 test failures,
  `jit.test.lua`'s inlined-ffi cases among them.  A wrong container resolves to a
  wrong `FFun`, and the emitted code calls it — so the register's value at the
  call has to be *proved*, not assumed.
- The sound version needs an invariant: the container register must not be
  written between the op that loaded it and the call, which needs a per-op write
  set.  That needs a helper inside `compileProto`, and `compileProto` is at Lua's
  ceiling of **60 upvalues** — one more reference and the bundle fails to compile
  ("function at line 258 has more than 60 upvalues").  Extracting a chunk of
  `compileProto` to file scope is the prerequisite; a botched extraction cost a
  `codegen.lua` recovery from git in this session, so do it in one piece and
  verify with `lde run -- embed-jit vm/target/jit` before building.

The fix is worth having on its own terms — it is the difference between a
compiled `libc` call costing ~380 instructions and ~15 — and it is the
prerequisite for any further `table.concat`/`strings` work, since those phases
are 5000 ffi `memcpy` calls each.

**Where `table.concat` actually stands, measured.**  300 calls of
`table.concat(parts, ",")` over 5000 pieces, `instructions:u` whole-process:

| | instructions | per call | per piece |
|---|---|---|---|
| JIT off | 6,530,187,831 | 21.8M | ~4350 |
| JIT on | 862,349,169 | 2.87M | **~574** |

The JIT is worth 7.6x here and the region does not bail, but 574 instructions per
piece is still a rounding error away from what the work needs: one `t[k]` array
load, one `#v`, one `memcpy` of five bytes, one pointer bump.  That is the
"foreign call in a region does not inline" gap above showing up in a benchmark —
`libc.memcpy` is reached through the module table, so it takes the generic path
per piece.  Nothing else in the loop explains 574.

**A native call is what per-byte work actually costs.**  `string.byte` is a C
native, and calling it from a compiled loop costs **24 ns per call** -- 100x the
empty loop's per-iteration cost, and 6x a raw pointer read of the same byte
(`n = n + byte(full, i)` 0.24 s against `n = n + sbp[i]` 0.07 s over the same
200 x 43,892 iterations).  That is the single most useful number in this whole
section: any per-*element* work in the `strings` benchmark that goes through a
stdlib function instead of an inline op pays ~24 ns, and at 5000 elements that
alone is 120 us.

Three more results from the same investigation, all negative and all worth not
repeating:

- **`memchr` for `[^X]+`** (the natural shape for "split on one delimiter"):
  tried a third time, now with a gmatch-shaped iterator whose scan *is* a bare
  bounded `memchr` over the delimiter, holding the subject's address as a number
  so no pointer is marshalled per call.  **1.34 s against `gmatch`'s 0.26 s** --
  5x worse.  A resolved FFI call from Lua costs more per *match* than the whole
  byte scan costs per match, so the scan is not where the leverage is.  (Two
  subtleties worth keeping: `ffi.addr` on a pointer cdata returns the address of
  the *box*, not the pointer's target -- get the address by casting the pointer
  ctype to an integer; and `memchr` must be handed a `ffi.ptr`, not a
  `ffi.ptr(ffi.u8)`, or the call returns NULL for every needle.)
- **Pre-sizing `table.concat`'s buffer** from a first sum pass: measured
  **215 us/rep against 190** for the grow-as-you-go version.  The extra pass over
  5000 elements (one array load, one `type` test and one `#` each) costs more
  than the ten `realloc`s and the per-piece capacity test it removes.  Reverted.
- **Deferring the notification needs a re-entrancy guard.**  The first version of
  the queue notified from inside `jitDrain`, and the notification runs Lua that
  calls back into interpreted closures -- each of which re-queued an entry the
  loop then compiled again: an unbounded spin (confirmed by sampling: 10M+ drain
  iterations with `n=1`).  Reachable at `LJ_JIT_HOT=12` and above, invisible at
  56.  The baseline binaries do **not** hang at any threshold, so this was the
  change's own bug; the fix is to refuse to queue while a drain is running (the
  counter keeps running, so the next drain picks it up).

### What `strings` within 1.1x of LuaJIT would require, and why it is not reachable here

The target is 0.70 ms.  LuaJIT measures 0.635 ms on this machine.  Adding up the
floors that were actually measured above, phase by phase:

| phase | LuaJIT | lj now | lj's measured floor |
|---|---|---|---|
| build 5000 `"item"..i` | 160 us | 215 | ~160 (string intern + one concat each) |
| `table.concat(parts, ",")` | 40 us | 190 | ~150 (5000 `memcpy` calls from Lua) |
| `for w in gmatch(s, "[^,]+")` | 440 us | 1100 | ~470 (6 ns/byte x 44,892 + 40 ns/match) |

The floor column is not an estimate of achievable work: it is the *measured* cost
of the primitives with the current call and allocation paths -- 350 us for the
byte reads alone, ~200 us for the 5000 substring allocations.  Summing the floors
gives ~0.8 ms, which is 1.25x LuaJIT, and that is with **zero** iterator protocol
overhead and **zero** dispatch for the 10,000 calls per iteration.  Reaching
0.70 ms would require the per-byte scan to be free (it is 350 us), the per-match
substring to be free (it is ~200 us), or both -- that is, a change to what the
workload does, not to how well it is compiled.

The two changes that *are* real, and are what closed the gap from 2.4x to 2.0x
on this machine, are recorded above: fixing the `EQ` bail that kept
`table.concat`'s whole-function compile from ever running, and the string hash.
The remaining distance is dominated by a byte-at-a-time scan that no codegen
change removes and a per-element call path that costs 24 ns per element.




**Measurement note.**  Instruction counts are load-independent, but *which loops
compile* is not: `jitHotLoop` drops a trigger that arrives while another compile
is running (it resets the counter rather than blacklisting), and each proto has
two region slots.  A machine under different load can therefore compile a
different set of loops, and the totals move by up to a few percent without any
code difference -- `fib` compiling three regions instead of two is +1.2%, and a
region entered 51 times instead of 23 is +4.5% on `closures`.  Any A/B must
build both binaries and measure them back to back, which is what the tables in
this document do; comparing against numbers recorded earlier in a session is not
safe at this precision.


- The interpreter stays the reference. The JIT must produce the same
  results, including errors and metamethods (by bailing out).
- The JIT must never make the interpreter more complex. All JIT state
  lives in Lua-side tables and the struct cdata; the VM adds one branch
  in `call()` and one marked slot in the GC.
- Every bailout must be cheap. A function that bails often is put on a
  blacklist and stays in the interpreter.
- Generated code must be writable by the GC rules: no pointers into the
  GC heap in machine code, except guarded loads that bail out on a
  mismatch.
