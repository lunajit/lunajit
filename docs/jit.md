# lj — JIT plan

This document is the plan for the JIT compiler of lj.
Read `docs/rationale.md` first.
The JIT is written in Lua. Only the parts that Lua cannot do are in C.

## Status

- **Done: the assembler.** `src/asm/init.lua` emits x86-64 machine code.
  It is standalone and has no dependencies. `tests/asm.test.lua` checks
  every encoding against known bytes and executes generated code.
- **Not done: everything else.** The stages below are the draft.

## The shape of the JIT

The JIT is a method JIT, not a tracing JIT. A tracing JIT is faster but
much larger. The plan has four stages. Each stage is useful on its own.

### Stage 1: call machine code from Lua (C work)

Lua must be able to call generated code. The FFI cannot do this today:
it binds symbols by name. Add the smallest possible C support:

- `ffi.jit(code, sig)`: takes a code string and a signature, copies the
  code into executable memory (`mmap` + `mprotect`), and returns a
  callable object. The call path reuses the existing FFI trampoline.
- The object is a cdata with a finalizer: the GC frees the memory when
  the function dies. No other GC work is needed in stage 1.

This is the only new C the whole plan needs. Everything above it is Lua.

### Stage 2: leaf functions on doubles (Lua work)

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
