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

What is *not* yet zero-overhead is the marshalling around that call, and it is
worth separating the two:

- The 2M-call loop above costs 100 instructions per iteration for both calls
  together, against 13 for an equivalent C loop.  Most of that is the guards
  and the argument extraction the inline path emits per call — the `isObj`,
  kind, and type checks that decide whether the value can be marshalled
  inline at all.
- When the operand is a **constant**, those checks have a fixed answer, and
  hoisting them out of the loop is the next honest win.  Two attempts, both
  measured flat and both reverted rather than kept as dead weight:
  1. **Interning each string constant once at entry** rather than per use
     (188.06M instructions either way).  The operand here is an upvalue
     value, not a `LOADK`, so nothing was being interned per iteration.
  2. **Hoisting the object/kind walk for a loop-invariant operand** — the
     register is one the loop body never writes, so its type cannot change
     and the walk could run once at region entry.  It never fired on the
     workload that motivated it, because that loop compiles as a whole
     function, not as a region, and the property is only computed for
     regions.  A whole-function compile has no entry point inside the loop
     to hoist to.

  The shape of the next attempt: the checks are already inside
  `emitInlineCall`, which knows the operand's register and the plan, so the
  invariant test belongs where the region is set up — but it has to cover the
  whole-function compile too, and that needs a place to put a value that
  outlives a loop iteration.  Until then the honest reading is that the
  marshalling guards have not been reduced, and no change has been kept that
  claimed otherwise.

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
`mulsd` one instruction earlier had already made a number.

Three of those guards are removable, and each is a known technique rather than
a new architecture:

1. **The constant operand's guard is loop-invariant.**  `1.5` cannot change, so
   the check belongs at the loop entry, not in the body.  This is what the
   attempted hoist above was for; it needs a place to record "this operand was
   validated at entry" that reaches `emitInlineCall`, which the existing
   `numericReg` set is the natural home for.
2. **A register proven numeric stays numeric until it is written.**  The
   `numericReg` mechanism exists for exactly this, but it is cleared at every
   jump target — and inside a loop the loop head *is* a jump target — so the
   proof is rebuilt from scratch every iteration.  Carrying it across the back
   edge for registers the body does not write is sound and is the single
   largest lever here.  (Carrying it for registers the body *does* write, like
   the accumulator, needs a proper iterative dataflow and is the honest way to
   do the rest.)
3. **The two `movsd [rbp-x]` pairs are spill/reload of a value that is already
   in an xmm register.**  `mulsd`'s result is stored and immediately reloaded
   purely so the guard can read it as an integer.  Keeping the operand in the
   xmm register across the guard removes both.

None of that needs a trace compiler, a template JIT, or hand-written assembly.
It is loop-invariant code motion and a liveness property, in the generator that
already exists — which is the hybrid this document's method-JIT choice was
always going to need.  The measurements above are the acceptance test: a
compiled foreign call in a loop should cost the two instructions of the call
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
compiled code:

| | constant `floor(3.7)` | varying `floor(i * 1.5)` |
|---|---|---|
| lj (JIT) | 96.2M | 100.3M |
| lj (`LJ_NOJIT`) | 3393.6M | — |
| LuaJIT | 8.6M | 16.6M |
| LuaJIT (`-joff`) | 316.6M | 330.6M |
| Lua 5.4 | 843.5M | 879.5M |

Two things to read out of this rather than one:

- **The gap is not the call.** lj's JIT is ~14x faster than its own
  interpreter and ~3.3x faster than LuaJIT's interpreter on the same loop, so
  the generated code is not drowning in glue — the call itself is cheap.  What
  LuaJIT's JIT adds is *specialisation*: on the constant case it hoists the
  whole call out of the trace (8.6M is ~4 instructions per iteration), and it
  narrows `floor` to one `roundsd`-class operation on the varying one.
- **So the honest target for lj is not "call C faster" — it is "stop redoing
  work the loop already answered".** Every remaining per-iteration cost is
  either a guard whose answer cannot change, or a narrowing the trace
  compiler does and a method JIT has to do as its own analysis.  That is
  ordinary loop-invariant code motion and type specialisation in the
  generator, not a different JIT architecture.

The measurements above are the acceptance test for any such change: lj should
move toward LuaJIT's column on both rows without regressing the others.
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
