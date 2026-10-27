# lj

A Lua VM built around one idea: **the interpreter should be as simple as
possible, and performance should come from JIT compilation.**

## Shape of the thing

| part | what it is |
|---|---|
| `vm/` | the C interpreter: NaN-boxed values, a computed-goto dispatch loop, an arena allocator with a mark-and-sweep collector |
| `src/compiler/` | the compiler, in Lua: lexer, parser, code generator, bytecode serializer |
| `src/jit/` | the method JIT, in Lua: decodes bytecode and emits x86-64 machine code |
| `src/asm/` | a small x86-64 assembler, in Lua, with no dependencies |
| `src/stdlib/` | the standard library, in Lua: strings (with full pattern matching), tables, math, io, os, bit, buffer, package |

The compiler and the standard library are written in Lua and run on the VM
itself. C provides only the primitives Lua cannot express. There is no Lua C
API: C libraries bind through the FFI.

## The rules

- **Simple interpreter, real JIT.** The dispatch loop stays small. Anything
  clever belongs in the JIT.
- **Self-hosted.** The standard library, the compiler, and the JIT are Lua.
- **Modular.** GC is the one part allowed to be intricate, because
  performance depends on it; the allocator and the mark/sweep pass live in
  `vm/gc.c`/`vm/gc_mark.c` and nothing else does its job. Likewise the JIT
  runtime helpers, the calling convention, and the compiler back end each sit
  in their own file.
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

Stage-0 targets are interpreter-only (no JIT bundle) and build through the same
Justfile. Each cross recipe re-enters `just` with `LJ_TARGET_ARCH`/`LJ_TARGET_OS`
so the C FFI unit, the image emitter, and `src/platform.lua` agree:

```sh
just build-nojit     # interpreter-only x86-64, no JIT image
just smoke-nojit
just build-aarch64   # AArch64 Linux (arm64 container; native on arm64)
just test-aarch64    # vm/stdlib/ffi against the AArch64 binary
just build-android   # Android AArch64 via Termux/bionic
just smoke-android
RISCV_CC=riscv64-linux-gnu-gcc just build-riscv64
RISCV_RUNNER='qemu-riscv64-static -L /path/to/sysroot' just smoke-riscv64
just test-riscv64
just build-windows-nojit   # llvm-mingw cross build; or clang @vm/build-windows.rsp
just build-wasm            # wasm32-wasip1 (needs WASI_SDK)
just smoke-wasm            # runs under WASMTIME
just test-wasm            # vm + stdlib + ffi against the wasm VM
just test-wasm-ffi        # FFI suite only
```

`build-aarch64`/`build-android` need `podman` (with qemu-user/binfmt); the wasm
recipes need `WASI_SDK` (34.0) and `WASMTIME` (50.0.0, with exceptions enabled); both default under `/tmp`. Windows ARM64 is
an explicit build error until the AArch64 backend lands.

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
friends are the ctype objects, usable anywhere a type is expected. `ffi.fn(args,
ret)` makes a function-pointer type, which is how JIT-compiled machine code
becomes callable. Signatures are parsed once at bind time, so calls do no
parsing.

With the default `LJ_FFI_COMPAT` build, LuaJIT's declaration API is available
too: `ffi.cdef`, `ffi.new`, `ffi.typeof`, `ffi.cast`, `ffi.sizeof`,
`ffi.alignof`, `ffi.offsetof`, `ffi.istype`, `ffi.load` and `ffi.C` alias the
`ffi.compat` front-end over the same VM ctypes/cdata. The low-level API remains
the primitive surface; `LJ_FFI_COMPAT=0` builds a VM without the parser and
those aliases. Callbacks, varargs, bitfields, packing and data symbols are not
implemented yet.

## JIT

`jit.compile(src)` returns a callable struct cdata; the VM recognises it and
runs the machine code, falling back to the interpreter whenever a guard fails.
Ordinary hot functions compile themselves once their call counter crosses a
threshold, and hot loops compile on their back edge as a *region* — the loop
body runs to completion in machine code with no per-op guards, a numeric for's
hottest registers live in SSE registers instead of round-tripping through the
frame, and a guard failure resumes the interpreter at the exact op that failed.

Supported: all arithmetic and bitwise ops, comparisons and branches, numeric
`for`, upvalues, varargs, returns, and every form of call — foreign calls with
a marshalable signature inline to a bare SysV call with type checks, and
anything else goes through one runtime helper, so no call shape is a compile
error. `LJ_NOJIT=1` turns it off; `jit.on()`/`jit.off()` toggle it at runtime.

## Startup

The standard library is the only bundle a run always pays for. By default the
standard library and compiler are embedded raw, so they are read directly
rather than inflated; the JIT is DEFLATE-compressed and is inflated on the
first hot use or when `jit.compile` is called. A `LJ_JIT_HOT` value low enough
to trigger during stdlib startup can load it earlier. A program that loads
`.ljbc` never touches the compiler.

Set `LJ_EMBED_RAW=stdlib,compiler,jit` to embed all images raw, or
`LJ_EMBED_RAW=""` / `none` to compress all three. `all` and `none` must be used
alone; unknown bundle names are rejected. The default is `stdlib,compiler`.

`LJ_STARTUP=1` prints every phase to stderr.
