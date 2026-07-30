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
  `mprotect`, and `memcpy` from libc, machine code becomes callable with
  no new C. See the test "a function type called with a code pointer
  calls machine code" in `tests/ffi.test.lua`.
- **Not done: the compiler from bytecode to machine code.** The stages
  below are the draft.

## The shape of the JIT

The JIT is a method JIT, not a tracing JIT. A tracing JIT is faster but
much larger. The plan has four stages. Each stage is useful on its own.

### Stage 1: call machine code from Lua (done)

`ffi.fn(args, ret)` is a function-pointer type. Calling the type with a
code pointer returns a callable function; the call goes through the FFI
trampoline. Executable memory comes from libc (`mmap` + `mprotect`) and
the code is copied with `memcpy`. A pure-Lua helper in the stdlib or the
JIT module will wrap these steps (`jit.exec(code, fntype)`), including a
finalizer that `munmap`s when the function dies.

### Stage 2: leaf functions on doubles (Lua work, next)

Compile the smallest useful subset: functions that only do arithmetic on
numbers and return. No calls, no loops, no tables, no strings.

Calling convention between the VM and generated code (SysV):

- In: `rdi` = pointer to the argument Values, `rsi` = pointer to the
  result Value slot.
- Each argument Value is checked for the number tag. A non-number
  argument exits to the interpreter (see below).
- Numbers stay in xmm registers as raw doubles. The NaN-box tag is added
  only when the result Value is stored.

Example: `function f(a, b) return a * 2 + b end` becomes

```
loadsd  xmm0, [rdi]      ; a (tag check elided in stage 2 draft)
loadsd  xmm1, [rdi+8]    ; b
addsd   xmm0, xmm0       ; a * 2
addsd   xmm0, xmm1       ; + b
storesd [rsi], xmm0
ret
```

Bailout: when a guard fails (an argument is not a number), the generated
code returns a sentinel. The VM then runs the function in the interpreter.
One bailout mechanism serves every later stage.

### Stage 3: loops and native calls (Lua work)

- Compile `for` loops and `while` loops: labels and conditional jumps on
  number compares (`ucomisd`).
- Inline the hot C natives. First candidates: `string.byte` (one
  bounds check + `loadb`), `string.char`, `math.floor` (one
  `cvttsd2si`/`cvtsi2sd` pair or a roundsd), `type`. These are the
  functions that make the pattern matcher and `string.buffer` slow.
- Counters on functions and loop edges decide what to compile. Start
  simple: compile a function after N calls. N is a tunable constant.

### Stage 4: the rest

- Table access with a shape check (hash slot computed inline, bail out
  on a miss).
- Closures and upvalues.
- Calls between two compiled functions stay in machine code.
- Deoptimization with on-stack replacement, if it is ever necessary.

Each stage must keep the test suite green before the next one starts.

## Rules

- The interpreter stays the reference. The JIT must produce the same
  results, including errors and metamethods (by bailing out).
- The JIT must never make the interpreter more complex. All JIT state
  lives in Lua-side tables; the VM sees only `ffi.jit` objects.
- Every bailout must be cheap. A function that bails often is put on a
  blacklist and stays in the interpreter.
- Generated code must be writable by the GC rules: no pointers into the
  GC heap in machine code, except guarded loads that bail out on a
  mismatch.
