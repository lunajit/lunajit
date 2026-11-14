# lj

A Lua VM: a small C interpreter with the compiler and the standard library
written in Lua and running on the VM itself.

The tree is mid-rewrite. `PLAN.md` is the plan that drives it.

## Shape of the thing

| part | what it is |
|---|---|
| `vm/` | the C interpreter: NaN-boxed values, a computed-goto dispatch loop, an arena allocator with a mark-and-sweep collector |
| `src/compiler/` | the compiler, in Lua: lexer, parser, code generator, bytecode serializer |
| `src/stdlib/` | the standard library, in Lua: strings (with full pattern matching), tables, math, io, os, bit, buffer, package |

The compiler and the standard library are written in Lua and run on the VM
itself. C provides only the primitives Lua cannot express. There is no Lua C
API: C libraries bind through the FFI.

## The rules

- **Simple interpreter.** The dispatch loop stays small. The JIT returns in a
  later phase of the rewrite; until then every program runs in the interpreter.
- **Self-hosted.** The standard library and the compiler are Lua.
- **Modular.** GC is the one part allowed to be intricate, because
  performance depends on it; the allocator and the mark/sweep pass live in
  `vm/gc.c`/`vm/gc_mark.c` and nothing else does its job.
- **No debug library.** Keeping the VM internals simple is worth more.

## Build and test

```sh
just build       # compiles the Lua images with lde, then the C interpreter
just bootstrap   # compiles the images with plain LuaJIT (run `lde sync` first)
just test        # the whole suite
just bench       # fine-grained suite; writes JSON + the static site
just bench-quick # tagged smoke subset
just bench-serve # preview benchmarks/web on localhost:8790
```

Run a program:

```sh
vm/target/lj program.lua
vm/target/lj program.ljbc
```

Compiler commands run through `lde`:

```sh
lde run -- compile file.lua   # write file.ljbc
lde run -- dis file.lua       # show the bytecode
```

## Language

lj is Lua 5.1 with a few additions. Each is a compile-time rewrite or a new
opcode; no existing program changes meaning.

**Type annotations are documentation.** `local x: number = 5`,
`local f: number[]`, `local t: table<number, foo[]>` and
`local function f(a: number)` all parse, and the compiler records the text of
the type without a single line of code reading it. Nothing is checked and
nothing is enforced.

**A call can take a table constructor or a string directly**, as in Lua:
`print { 1, 2 }`, `require "foo"`.

**Decorators** wrap a function declaration:

```lua
@memoize
local function fib(n) ... end
```

is `local fib = memoize(function(n) ... end)`, and the decorated name is not
in scope inside its own body.

**A struct constructor takes its record in place.** `Point { x = 1, y = 2 }`
compiles to one `NEWREC` instead of building a table for the ctype's
`__call` to read back, so no table is allocated — the fields are written
straight into the struct. A callee that is not a struct ctype still gets the
table it always did.

## FFI

```lua
local ffi = require("ffi")
local libc = ffi.lib("c", {
    strlen = ffi.fn({ ffi.str }, ffi.u64),
    puts   = ffi.fn({ ffi.str }, ffi.i32),
})
libc.puts("hello")

local Point = ffi.struct({ { "x", ffi.f64 }, { "y", ffi.f64 } })
local p = Point({ x = 1, y = 2 })
```

Types are values: `ffi.u64`, `ffi.i32`, `ffi.f64`, `ffi.ptr`, `ffi.void` and
friends are the ctype objects, usable anywhere a type is expected.
`ffi.fn(args, ret)` makes a function-pointer type, so machine-code addresses
are callable. Signatures are parsed once at bind time, so calls do no parsing.

With the default `LJ_FFI_COMPAT` build, LuaJIT's declaration API is available
too: `ffi.cdef`, `ffi.new`, `ffi.typeof`, `ffi.cast`, `ffi.sizeof`,
`ffi.alignof`, `ffi.offsetof`, `ffi.istype`, `ffi.load` and `ffi.C` alias the
`ffi.compat` front-end over the same VM ctypes/cdata. The low-level API remains
the primitive surface; `LJ_FFI_COMPAT=0` builds a VM without the parser and
those aliases. Callbacks, varargs, bitfields, packing and data symbols are not
implemented yet.

## Startup

The standard library and compiler images are embedded in the binary as C
arrays and read directly. A program that loads `.ljbc` never touches the
compiler. `LJ_STARTUP=1` prints every phase to stderr.
