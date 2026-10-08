# lj

lj is a Lua virtual machine. The plan for lj is a self-hosted Lua system with a JIT compiler.

## What lj is

lj has three parts:

- A bytecode interpreter written in C (`vm/vm.c`). It is small and fast. Values use NaN boxing. Memory comes from an arena. The system does not free memory during a run.
- A compiler written in Lua (`src/compiler/`). It changes Lua source code into bytecode. The compiler runs on the lj VM itself. Its bytecode is embedded in the `lj` binary. This makes `load()`, `loadstring()`, and source files work at runtime.
- An x86-64 assembler written in Lua (`src/asm/`). It emits machine code and is the base of the future JIT compiler. It is standalone and has no dependencies. See `docs/jit.md` for the JIT plan.
- A standard library written in Lua (`src/stdlib/init.lua`). It has the base functions, `string`, `table`, `math`, `io`, `os`, `bit`, `string.buffer`, and `package` with `require`. The C code gives only the primitives that Lua cannot do.

The VM also has an FFI library. It calls C functions directly, with no wrapper code. Types are parsed one time at bind. Calls do no parsing. It supports the types `f32`, `f64`, `i8` to `i64`, `u8` to `u64`, `ptr`, `bool`, `void`, and `str`. It supports cdata and C structs. Pointers coerce to their address, so pointer arithmetic (`p + 4`) works like C.

Types are values: `ffi.u64`, `ffi.i32`, `ffi.f64`, `ffi.ptr`, `ffi.void`, ... are the ctype objects. They work anywhere a type is expected — `ffi.cast`, struct fields, signatures — and calling one constructs a cdata. `ffi.fn(args, ret)` makes a function-pointer type; calling the type with a code pointer returns a callable function. This is how JIT-compiled machine code becomes callable. `ffi.ptr(ty)` makes a refined pointer type; `ffi.ptr()` and `ffi.ptr` are the generic pointer.

`string.buffer` (like [LuaJIT's buffer extension](https://luajit.org/ext_buffer.html)) is pure Lua on the FFI. Use it to build strings in loops: it reserves space up front and allocates one string at the end. `table.concat` and `string.gsub` use it internally.

## The plan

These rules guide the project:

- **JIT first.** The design of the interpreter and the bytecode must help a future JIT compiler. Speed comes from the JIT, not from a complex interpreter. The interpreter stays simple and decently optimized.
- **Self-hosted.** The standard library is Lua. The compiler is Lua. The JIT compiler will also be Lua. C does only what Lua cannot do.
- **No Lua C API.** lj is not compatible with the Lua C API. The FFI takes its place. C libraries bind through the FFI, not through an API layer.
- **No debug library.** The `debug` library will not exist. This keeps the VM internals simple and fast.

## Usage

Build the VM:

```sh
just build
```

Run the tests:

```sh
just test
```

Run a source file or a bytecode file:

```sh
vm/target/lj examples/hello.lua
vm/target/lj examples/hello.ljbc
```

The compiler commands run through `lde`:

```sh
lde run -- run file.lua      # compile and run
lde run -- compile file.lua  # make an .ljbc file
lde run -- dis file.lua      # show the bytecode
```

Compile source at runtime:

```lua
local f = loadstring("return 1 + 2")
print(f())  --> 3
```

Call C through the FFI:

```lua
local ffi = require("ffi")
local libc = ffi.lib("c", {
    strlen = ffi.fn({ ffi.str }, ffi.u64),
    puts   = ffi.fn({ ffi.str }, ffi.i32),
})
libc.puts("hello")
print(libc.strlen("hello"))  --> 5

local Point = ffi.struct({ { "x", ffi.f64 }, { "y", ffi.f64 } })
local p = Point({ x = 1, y = 2 })
print(p.x + p.y)  --> 3
```

## Syntax lj adds

lj is Lua, plus a few things. Each one is either a compile-time rewrite or a
new opcode; no existing program changes meaning.

**Type annotations** are documentation. `local x: number = 5`, `local f:
number[]`, `local t: table<number, foo[]>` and `local function f(a: number)`
all parse, and the compiler records the text of the type on the declaration
without a single line of code reading it. Nothing is checked and nothing is
enforced — write whatever reads well. An annotation ends at the `=` or `,`
that follows it, at a line break, or at a statement keyword, so a type with
commas in it (`class<number, string, bool>`, `map<string, list<number>>`) stays
one annotation.

**A call can take a table constructor or a string directly**, as in Lua:

```lua
print { 1, 2 }          -- print({ 1, 2 })
obj:method { v = 42 }   -- obj:method({ v = 42 })
require "foo"           -- require("foo")
```

**Decorators** wrap a function declaration:

```lua
@memoize
local function fib(n) ... end
```

is exactly `local fib = memoize(function(n) ... end)`, and the decorated name
is *not* in scope inside its own body. Decorators stack, innermost first, and
work on `local function`, `function name`, `function a.b` and `function a:m`
(where `self` comes first, as always).

**A struct constructor takes its record in place.** `Point { x = 1, y = 2 }`
compiles to one `NEWREC` instead of building a table for the ctype's `__call`
to read back, so no table is allocated at all — the fields are written straight
into the struct. A callee that is not a struct ctype still gets exactly the
table it always did, so this is not a bet on what the name resolves to:

```lua
local Point = ffi.struct({ { "x", ffi.f64 }, { "y", ffi.f64 } })
local p = Point { x = 1, y = 2 }   -- one cdata, zero tables
```

It also compiles: the whole form is one opcode the JIT emits directly. On a
twelve-field struct a loop building records ran 1.5x faster than the same loop
building the table by hand and passing it in.

## Startup

A program that embeds lj and runs its own bytecode starts in **665 us** on this
machine, against 584 us for LuaJIT and a 396 us `fork`/`exec` floor — 1.14x
LuaJIT, with lj's own work at 269 us against LuaJIT's 188 us.

`LJ_STARTUP=1 lj program.ljbc` prints every phase to stderr:

```
startup openLibs           44.5 us
startup   src/stdlib/init.lua    233.5 us inflate (14725 -> 31814 bytes)
startup   src/stdlib/init.lua    162.3 us run
startup stdlib            408.8 us
startup chunk               3.6 us
startup TOTAL             457.4 us
```

The standard library is the only bundle a run always pays for. The compiler is
inflated and run the first time something is handed *source*, and the JIT the
first time something gets hot, so a program that loads `.ljbc` never touches
either.

`LJ_EMBED_RAW` chooses how much of each bundle is compressed at build time:

| `LJ_EMBED_RAW` | binary | bytecode input | source input |
|---|---|---|---|
| *(unset)* | 200 KB | 863 us | 1571 us |
| `stdlib` | 221 KB | 665 us | 1394 us |
| `all` | 307 KB | 673 us | 1029 us |

A raw bundle skips inflate and is read straight out of `.rodata`, so there is no
decoded buffer, no copy into it, and none of the page faults filling it costs.
It is a size-for-latency trade and the default keeps the size.
