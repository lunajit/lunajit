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
