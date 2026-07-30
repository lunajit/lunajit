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

## Rules for the JIT

- The JIT compiler will be written in Lua.
- The interpreter and the bytecode must be designed to help the JIT.
- The interpreter stays simple. Do not make the interpreter complex to
  gain speed. That is the job of the JIT.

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
LuaJIT and PUC Lua. Run `benchmarks/run.sh` to see the times.
Keep these benchmarks small enough for lj to run today.
Do not make the interpreter complex only to win a benchmark.
