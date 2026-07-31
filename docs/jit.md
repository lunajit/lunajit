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
  compiles a chunk to machine code. The rest of the stages are the
  draft.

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

`src/jit/init.lua` compiles the smallest useful subset: chunks that only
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
  Values (8 bytes each, indexed like LOADK).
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
  lives in Lua-side tables and the struct cdata; the VM adds one branch
  in `call()` and one marked slot in the GC.
- Every bailout must be cheap. A function that bails often is put on a
  blacklist and stays in the interpreter.
- Generated code must be writable by the GC rules: no pointers into the
  GC heap in machine code, except guarded loads that bail out on a
  mismatch.
