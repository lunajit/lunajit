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
- **Not done: everything else.** Closures and upvalues, calls to Lua
  closures (compiled or not), LEN/SETLIST and the bit ops, and
  deoptimization are stage 4.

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

### `methods` is 222x slower because the loop never compiles at all

The suite's largest single gap is not a slow path — it is no path.  Profiling
`benchmarks/src/benchmarks/methods.lua`, whose body is
`acc = acc + p:add(q):dot(q)` in a half-million-iteration loop:

```
ops executed: 5499374 (interpreted)
  MOVE     2499715      GETFIELD  999886      CALL  999886
  ADD       499943      FLOOP     499943
hot paths: all of them at methods.lua:12
```

Every op is interpreted.  The method lookup `p.add` is a `GETFIELD` on a table
whose `__index` is the class table, so the inline array fast path fails, the
region bails on its first iteration, the bail limit blacklists it, and the loop
stays interpreted forever.  `perf` agrees: the profile is `run`, not generated
code, which is why the benchmark is 222x LuaJIT rather than the 2-3x every
other row shows.

This is the `__index`-chain case `gettabFast` in `vm/interp.c` already handles
in C, one level deep (instance -> class table).  The reason it is not in the
JIT is the register budget this document records above: an inline probe wants a
table pointer, a slots base, a Slot address, a slot key and a mask at once, and
four scratch registers do not cover a walk that also needs a boxed-nil test.
The documented way to do it is to spill through a frame slot instead
(`extraSlot()` already exists for this) rather than reaching for a fifth
register.

Until that lands, the honest reading of the suite is: `methods` 222x is a
missing compile, not a slow one, and fixing it is worth more than any further
tuning of the paths that do compile.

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

## Rules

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
