# lj (lunajit) plan: a small, portable, self-hosted LuaJIT

"Old lj" below means the first VM in this repository. It was removed after commit
064ab12, and nothing of it is used here.

Scope: a complete interpreter and a self-hosted compiler. No JIT yet, but no
decision here may block one.

## 1. Goals

1. **LuaJIT 2.1 compatible.** Language, standard library, `debug`, `ffi`,
   `bit`, `string.buffer`, `jit.*` (as a build without the JIT reports it),
   the Lua/C API and the bytecode format. The only differences are in §3.
2. **C interpreter, no assembly.** At least 95% of `luajit -joff` speed
   (geomean), no benchmark below 75%.
3. **Self-hosted compiler.** Lua source to bytecode is written in Lua, runs on
   this VM, and is fast enough without a JIT (§6).
4. **Portable.** x86-64, ARM64 and wasm32 from the same source. Linux, macOS,
   Windows, Android, iOS, web.
5. **Small.** Budgets in §8.

Non-goals for now: JIT, a new GC algorithm, 32-bit native targets, big endian.

## 2. Facts this plan is based on

Measured on this machine, 2026-12-22.

| Fact | Value |
|---|---|
| LuaJIT without JIT, `-Os`, stripped | 274 KB |
| Same, `xz -9e` | 125 KB |
| LuaJIT C lexer + parser, native code | 32 KB |
| Old lj compiler image, raw / LZMA | 66 KB / 24 KB |
| Old lj stdlib image, raw / LZMA | 69 KB / 26 KB |
| Compressed cost of bytecode | about 2 bytes per instruction |
| Gain from splitting bytecode into streams before LZMA | 4-5% |
| LuaJIT C compiler speed | 39.6 MB/s on one generated file; 66 MB/s on real files without comments |
| Old lj compiler on lj, interpreter / JIT | 0.63 / 0.61 MB/s |
| Old lj compiler on `luajit -joff` | 0.93 MB/s |
| Old lj lexer alone on `luajit -joff` (one table per token) | 2.3 MB/s |
| Prototype Lua lexer without token objects, `luajit -joff` | 17-25 MB/s |
| Same prototype on the old lj interpreter | 13-15 MB/s |
| Startup, old lj / LuaJIT | 3.9 ms / 0.66 ms |

Conclusions:

- The old compiler is slow mostly by design (token objects, AST, many small
  calls), not because Lua is too slow to lex.
- Self-hosting is for portability, one implementation and later JIT work. It
  saves little space: about 24 KB compressed replaces 32 KB of native code.
- Full LuaJIT compatibility under 100 KB is not realistic (§8).
- The phase 0 prototype reached 1.13x `luajit -joff`; the full interpreter
  still has to confirm it.

## 2a. Phase 0 results

| Question | Gate | Result |
|---|---|---|
| Compiler in Lua, `luajit -joff`, source without comments | 4 MB/s | **pass**, 8.3 MB/s (slowest file 4.6) |
| Same bytes as LuaJIT's parser | identical | **pass**, 381 of 381 files in the subset, 70k random programs |
| Compiler size, stripped / `xz` raw | none | 34.7 KB / 15.9 KB |
| C interpreter against `luajit -joff`, x86-64 | 0.95 mean, 0.75 worst | **pass**, 1.13 mean, 1.02 worst |
| wasm dispatch | none | `switch` is 2.5x faster than tail calls on V8 |
| wasm interpreter against native `luajit -joff` | none | 0.60 mean |
| FFI calls without assembly, System V and Windows x64 | all tests | **pass**, 2000 random signatures |
| FFI calls on ARM64 | all tests | not run, generated code looks right |
| C interpreter in the real tree, x86-64 tail shape | 0.95 mean, 0.75 worst | **pass**, 1.14 mean / 0.93 worst on harness; 1.07 / 0.92 on builtins |
| Switch shape native | — | 0.89 / 0.60 on harness; 0.92 / 0.77 on builtins; to be improved by a separate copy for hooks |
| FFI C parser in Lua | identical | **pass**, identical on 35,427 header declarations; 11 MB/s; 11.5 KB `xz` raw |

Timings were taken while other jobs ran and must be repeated on a quiet
machine. Not measured yet: builtins that LuaJIT implements in assembly
(`string.byte`, `math.*` and others), and any ARM64 speed. The prototypes are
in `.scratch/phase0/`, each with a `RESULTS.md`.

## 3. Differences from LuaJIT 2.1

Only these. Each needs a test marked `diverges`.

| # | Change | Source |
|---|---|---|
| 1 | 3.0 syntax extensions | LuaJIT #1475, decided |
| 2 | Pointer, integer and vector cdata are table keys by value | LuaJIT #1475 comment by Mike Pall |
| 3 | Scalar number cdata is accepted wherever a number is expected | ours; no upstream statement found |
| 4 | `jit.on()` does nothing in a build without a JIT, instead of raising an error | ours |
| 5 | cdata stores no size unless the type cannot tell it | mostly true in 2.1 already |

Details:

- **2.** An int64/uint64 cdata key whose value a double represents exactly
  becomes that plain number, so `t[5LL]`, `t[5ULL]` and `t[5]` are the same
  key. It can use the array part and no boxed key is kept. Other 64-bit
  integers are hashed by value. A signed and an unsigned key with the same
  mathematical value are the same key; `-1LL` and `0xffffffffffffffffULL` are
  different keys. Pointers are hashed by address and never equal a number key.
  Exception: in a table with weak keys a pointer stands for the object, as in 2.1.
  Otherwise `anchors[ptr] = buf` would keep `buf` forever, and a cache like
  `palettes[face]` in `texter` would return stale data for a reused address.
  Vectors are hashed by type and contents. Aggregates (structs, arrays) keep
  identity. `pairs`/`next` return the normalized key, so a key stored as
  `5LL` comes back as `5`. This differs from 2.1. The plain number and string
  key paths get no extra check; all of this is on the cdata path only.
- **3.** Covers builtin arguments, `for` bounds and `string.format`. 2.1 raises
  an error in these places (`string.rep("a", 3LL)`), so no working program
  changes. A 64-bit value a double cannot represent exactly raises an error
  instead of losing precision. `type()` still returns `"cdata"`.
- **5.** 2.1 stores a length only for VLA/VLS and over-aligned objects. The
  length of a VLA stays, because `ffi.sizeof(vla)`, `ffi.fill` and `ffi.copy`
  callers depend on it. Fixed-size objects never store one.

`# line` directives, `continue`, `const`, `?.`, `??`, `?:`, compound
assignment, short functions, `...name`, `//`, bit operators and `1_000` are all
part of item 1. `//` and `...name` need no new opcode: they use operands of
`ISTYPE` which no other compiler emits, and such dumps have version 0x82. Not done:
the third argument for metamethods of compound assignment (`__add(a, b, true)`). It
would change the bytecode of every function with a compound assignment.

## 4. Method: rewrite by replacement

Compatibility is mandatory, so the tree must be compatible from the first
commit. Start from the C sources of the LuaJIT fork (MIT, notices kept) with the
JIT removed, then replace one module at a time. Every step passes the same
conformance suite and is measured for size and speed.

A blank-page start would spend most of its life failing tests for reasons
unrelated to the module being written.

- **Rewritten:** interpreter, lexer, parser, code generator, C declaration
  parser, most of the standard library, build system, FFI calls and callbacks.
- **Ported and trimmed:** GC, tables, strings, number scanning and formatting,
  C type conversion, cdata arithmetic, C API, error unwinding.
- **Removed:** DynASM, `buildvm`, `minilua`, all `lj_asm*`, `lj_opt*`,
  `lj_record`, `lj_snap`, `lj_mcode`, 32-bit and big-endian paths.

Later steps may replace ported modules when there is a measured reason.

### Source tree

| Directory in `src` | What is in it |
|---|---|
| `include` | the public headers |
| `core` | objects, strings, tables, buffers, GC, memory, threads |
| `vm` | interpreter, metamethods, errors, hooks, debug info |
| `vm/interp` | the parts of the interpreter, included by `vm/interp.c` |
| `compile` | loader, bytecode reader and writer, the embedded compiler |
| `ffi` | C types, conversions, calls, callbacks, libraries |
| `ffi/abi` | one header per calling convention |
| `text` | conversion of numbers, `string.format`, serialization |
| `api` | the C API and `lauxlib` |
| `lib` | the C parts of the standard library |
| `cli` | the `luajit` program |
| `host` | tools which run during the build |
| `jit` | the Lua modules `jit.*` |

A file has the name of its functions: `lj_ccall_*` is in `ffi/ccall.c`. The build puts
everything it makes into `src/build`, except the programs, the libraries,
`include/luajit.h` and `jit/vmdef.lua`.

## 5. VM

### 5.1 Bytecode: LuaJIT's, unchanged

Use the 2.1 instruction set and dump format with two-slot frames (FR2) on every
target, including wasm32. This buys:

- one bytecode file that runs on every platform;
- stock LuaJIT as the bootstrap host;
- byte-for-byte comparison of our compiler against LuaJIT's;
- working `string.dump`, `jit.bc` and existing precompiled bundles;
- the `J*`/`I*` opcodes and hot counters a JIT needs later.

Private opcodes are not added. If one is ever needed, the dump version becomes
`0x80` or higher, as LuaJIT requires.

### 5.2 Values and state

- 64-bit NaN-boxed values, LuaJIT GC64 layout, on all targets.
- Everything hangs off `lua_State` and `global_State`. **No mutable globals**:
  threads each own a state. One exception: the FFI callback slot table is shared
  by the process, because C code calling a callback cannot pass a Lua state.
  Slots are taken and released atomically.
- Roots are precise. The collector never scans the C stack.

### 5.3 Dispatch

One handler body per opcode, written once with macros, built in two shapes:

| Shape | Used on |
|---|---|
| tail calls (`musttail`, `preserve_none`) | x86-64, ARM64 |
| one function with `switch` | wasm32, compilers without `musttail` or `preserve_none` |

Phase 0 measured both on V8: `switch` is 2.5x faster.

- Pinned: `base`, `pc`, constants, dispatch table, `L`.
- Slow paths are separate cold functions.
- No quickening and no type-specialized opcodes beyond LuaJIT's own. Measured with
  prototypes on 2026-12-25, against the same interpreter without them:

  | | tight loops | realistic programs |
  |---|---|---|
  | Fusing the 64 most common pairs, x86-64 | 1.03x | 1.00x |
  | Ditto, V8 | 1.12x | 0.99x |
  | Bytecode translated to C ahead of time | 1.0-3.3x | 0.94-1.14x |
  | LTO, PGO | 1.00x | 1.00x |

  Realistic programs need 20 to 130 cycles per instruction. That time is spent in
  tables, strings, the allocator and the FFI, not in the dispatch.
- Caches instead, where an operation looks up the same thing again and again. The FFI
  has two: the meaning of a field or element per C type and key (`CTAccess`), and the
  way to pass the arguments per C function (`CTCall`). They never change, since types
  cannot. Flags in the `nomm` byte of a metatable prove that the metamethods are still
  the builtin ones.
- Hooks and later trace recording swap the dispatch table in the tail-call
  shape, so they cost nothing when off. The `switch` shape checks a flag
  instead.
- `preserve_none` is required for the speed goal: without it the mean drops to
  0.94. Compilers that lack it get the `switch` shape and a lower speed.
- wasm uses the `switch` shape. V8 does not replace a running wasm function with
  its optimized version, so the interpreter leaves and re-enters its loop from
  time to time. Hooks need a flag check there instead of a table swap.
- No inline `asm`, not even empty barriers.

### 5.4 Calls, coroutines, errors

- Lua calls, metamethods, `pcall`, `xpcall` and iterators never recurse in C.
  Metamethods use continuation frames, so yielding works wherever LuaJIT allows
  it.
- A coroutine switch does not switch C stacks. `resume` enters the interpreter
  again; `yield` returns from it.
- Each C entry into the interpreter has one `setjmp`. `pcall` does not: the
  unwinder finds its frame on the Lua stack and resumes in the same C entry.
- Errors use the system unwinder when user C code may be in between, so C++
  destructors and `catch(...)` work as in LuaJIT; otherwise they jump directly.
  Nested C entries are limited to 18,000 and raise `stack overflow`.
- On wasm, use native exception handling for `setjmp`.

### 5.5 Builtins

Two kinds only:

- **C:** tiny and hot, or impossible in Lua. `type`, `next`, `rawget`,
  `string.byte/sub/char`, `math.floor`, `bit.*`, I/O primitives, number
  formatting. Hot ones get a direct path from the call opcode.
- **Lua:** everything else, embedded as bytecode.

Functions written in Lua must look like C functions, or compatibility breaks:

- `debug.getinfo` reports `what = "C"`, tracebacks print `[C]`;
- `string.dump` refuses them;
- levels for `error`, `getfenv` and `debug.getlocal` are counted as in LuaJIT;
- argument errors read `bad argument #1 to 'rep'`;
- they keep private references to primitives, so user changes to `_G`,
  `string` or the string metatable cannot break them.

One prototype flag, `PROTO_BUILTIN`, drives all of this. It is implemented and
tested before the first builtin moves to Lua.

### 5.6 FFI

- The type table, conversions, arithmetic and field access stay in C.
- The C declaration parser moves to Lua and runs on first `ffi.cdef`.
- **Calls without assembly:** on ABIs with independent register files, call
  through one C prototype holding every integer register, every float register
  and N stack words. Windows x64 needs positional slots, and a variadic
  prototype fills both register files. Verified in phase 0 for System V and
  Windows x64, including structs, varargs and stack arguments. All System V
  calls go through one variadic prototype. On Windows the four register slots
  are passed as raw bits in `double`s through a variadic prototype, which fills
  both register files.
- **wasm:** small wasm modules made at run time, one per call signature and one
  per callback, put into the function table by a host function of about 0.5 KB.
  Hosts that cannot load modules use thunks generated at build time. No libffi.
- **Callbacks:** a fixed pool of C trampolines. No runtime code generation, so
  it also works on iOS. The limit is documented and raises LuaJIT's own error.
  256 slots by default. On System V each takes 22 bytes of code and a pointer,
  since all of them hand their registers to one common function.
- `ffi.C` consults the `lde_sym` registry exactly as the fork does.

## 6. Self-hosted compiler

### 6.1 Speed target

| Case | Target | Phase 0 |
|---|---|---|
| Interpreted, required | 4 MB/s | — |
| Interpreted, goal | 8 MB/s | 8.3 MB/s |

LuaJIT compiles real files at 66 MB/s without comments, so loading from source
is about 8x slower. For beat (2.1 MB of Lua) that is about 0.25 s at 8 MB/s.
Shipped apps use bytecode and do not pay it; `lde` should cache bytecode by
content hash for development runs.
The C lexer fallback in §6.2 is dropped.

### 6.2 Design

Follow the structure of `lj_parse.c`: one pass, no AST.

- No token objects. The lexer is a cursor; token kind, start, end and value live
  in upvalues.
- No table per expression. Expression descriptors are integer indexes into
  preallocated arrays, used as a stack.
- Keywords are found by looking up the interned substring in one table.
- Whitespace, comments and strings are skipped with native scans.
- Instructions go to plain Lua arrays for opcode, A and D, because table stores
  cost less than a C call.
- No closures, varargs or `pcall` per token or per expression.

One internal primitive module in C (byte buffer, number scan, prototype
constructor). It must not require the `ffi` library, so builds without FFI can
still compile.

### 6.3 Running inside the VM

- `load` runs the compiler on a private thread owned by `global_State`. It does
  not appear in tracebacks, is not affected by hooks, and does not use the
  caller's stack.
- A second compile started from a reader function or finalizer gets its own
  thread.
- Syntax errors have LuaJIT's exact text, chunk name and line.
- The compiler is decompressed on the first `load` of source text. Programs that
  only run bytecode never pay for it.

### 6.4 Ready for a JIT

The same style that is fast interpreted also traces well: stable types, flat
loops, integer state, few closures. Rules for later:

- the trace compiler runs on its own private thread, like the source compiler;
- it is never recorded while it is recording;
- its own traces are compiled only when it is idle;
- it starts interpreted, so it must meet its own interpreted speed gate.

### 6.5 Bootstrap

1. Stock LuaJIT runs the compiler source and produces image 1.
2. The VM with image 1 compiles the same source and produces image 2.
3. The VM with image 2 produces image 3.
4. Images 2 and 3 must be identical. While we only use 2.1 opcodes, image 1 must
   match too.

The compiler and builtins are written in plain Lua 5.1 plus `bit`, so any
LuaJIT 2.1 can host step 1. The compressed bytecode is committed, so that a C
compiler is enough for a build; `make checkbc` proves that it matches the source.

## 7. Embedded images

- Standard LuaJIT dump format, stripped, then a range coder whose model knows
  the instruction layout. 22% smaller than LZMA, decoder included. The compiler
  takes 12.9 KB. `LUAJIT_UNPACKED_IMAGES` stores them unpacked.
- Separate images: base library, each large library, C parser, compiler.
- Each is decompressed on first use. Unpacking the compiler takes
  2.4 ms, so 2.9 ms from process start to the first compiled chunk (0.5 ms with
  bytecode only).

## 8. Size

Estimates from LuaJIT's `-Os` object sizes and the measured compression rate.

| Part | KB |
|---|---|
| Interpreter, GC, tables, strings, metamethods, errors, debug core | 62 |
| Number parsing and formatting, buffers, bytecode loader, decompressor | 18 |
| C API and `lauxlib` | 15 |
| FFI core, calls, callbacks | 28 |
| C parts of the libraries, main program | 11 |
| **C total** | **134** |
| Compiler image, 3.0 syntax and debug info (from 15.9 KB subset) | 22 |
| Library images, C parser included | 30 |
| **Full build** | **186** |

| Build | Budget |
|---|---|
| Full, on disk, stripped | 200 KB |
| Full, compressed download | 120 KB |
| Minimal: bytecode only, no FFI, no C API, no compiler | 100 KB |

So **under 100 KB is the minimal build**, not the compatible one. For comparison
the full build is about 32% smaller than LuaJIT without its JIT.

Measured with the compiler and the C declaration parser in Lua: 270 KB with clang,
253 KB with gcc, 245 KB with gcc as one file (`make amalg`), all `-Os` and stripped;
126 to 132 KB with `xz`. 200 KB is not reachable without dropping features. Decide
in phase 7.

## 9. Phases

Each phase ends with the conformance suite green and its gate met.

### Phase 0: prove the risky parts

**Done.** Results in §2a.

Throwaway code, before touching the tree.

- a. Lexer, expressions, calls and locals of the new compiler, run on
  `luajit -joff`. **Gate:** 4 MB/s or better, output identical to LuaJIT for the
  supported subset.
- b. About 25 opcodes in the handler style of §5.3, run on real LuaJIT bytecode.
  **Gate:** 95% of `luajit -joff` on `fib`, loops, table access and method calls.
- c. The same opcodes on wasm32 in both dispatch shapes. Picks the shape.
- d. The FFI call method on x86-64 System V, Windows x64 and ARM64 with varargs,
  stack arguments and small structs. Otherwise use libffi on those ABIs.

### Phase 1: compatible baseline

**Done.**

Import the fork's C sources, remove the JIT, 32-bit and big-endian code. Still
uses the assembly interpreter. Add the test runners from §10 and a size report.
**Gate:** results identical to `luajit -joff`.

### Phase 2: C interpreter

**Done.** Linux x86-64, Linux ARM64 (tested with qemu) and Windows x64 (tested with
wine). Not run on real ARM64 or Windows machines; macOS is only written, not built. The suites show no
real differences on Windows: `main.lua` prints temporary file names.

Replace the `.dasc` file, `buildvm` and DynASM. Includes coroutines,
continuations, hooks, unwinding and fast paths for hot builtins.
**Gate:** conformance identical, speed goal 2 met on x86-64 and ARM64, no
assembly in the tree.

### Phase 3: wasm32

**Done under Node:** 0.70 to 0.74 of native `luajit -joff`, FFI calls and callbacks
work. Browser apps work, too: `web/` has the host and the build script, and `hood` and `winit` have
web backends which pass their tests in Chromium. `lua-cjson` is still open.
Next for beat: WGSL shaders in `wonderland`, and FreeType and HarfBuzz as wasm libraries.

32-bit pointers with 64-bit slots, exact function signatures, FFI through run-time modules. Early on
purpose, so later code stays portable.
**Gate:** conformance suite passes under Node, `lua-cjson` works statically
linked.

### Phase 4: self-hosted compiler

**Done.** The C lexer and parser are gone, and so is the C declaration parser of the
FFI. About 11 MB/s on real files inside the VM.

2.1 syntax first. The C parser stays in the test build as the reference.
**Gate:** byte-identical output over the whole corpus, bootstrap fixpoint, 4 MB/s
interpreted. Then delete `lj_lex.c` and `lj_parse.c`.

### Phase 5: libraries in Lua

**Dropped, it does not pay.** The rarely used parts (`package`, `io`, `os`, `debug`,
`jit`) are 22 KB of C. Lua saved a third for the compiler and the C parser, so this
is about 6 KB before the code for `PROTO_BUILTIN`, for a slower start and a risk for
compatibility. Look at it again if the size target changes.

`PROTO_BUILTIN` first, then `package`, `table`, `io`, `os`, `debug`, patterns,
`string.buffer`, the C declaration parser.
**Gate:** no library benchmark below 75% of `luajit -joff`. A function that
misses it stays in C.

### Phase 6: 3.0 behavior

**Done**, except for `math.deg` and `math.rad`, which still do 64-bit arithmetic.

Syntax extensions, then §3 items 2 to 5.
**Gate:** `diverges` tests pass; every other test is unchanged.

### Phase 7: size and release

**Open.** `tests/builds.sh` builds and checks all configurations. Without the FFI it
is 192 KB with gcc and 213 KB with clang, so the 100 KB budget for a minimal build
is not realistic either: compiler and FFI are only a third of the size.

`lde` built with lj works (scratch copy, Linux x86-64): beat 696 of 697 tests, `beat-ui`,
`treble`, `texter`, `hood`, `json` and `lye` all pass. The one failure called
`jit.on()`, which raised an error then. 7 Vulkan tests of
wonderland fail with stock LuaJIT, too. Without a JIT the `lye` suites take 4 to 10
times as long, and `lde --version` takes 3.1 ms instead of 0.7 ms.

Trim to §8, lazy images, startup target, `lde` integration.
**Gate:** beat, wonderland, hood, treble and `lde` test suites pass with lj in
place of LuaJIT.

The JIT gets its own plan after phase 7.

## 10. Testing

`luajit -joff` built from the fork is the oracle.

- LuaJIT-test-cleanup, lua-Harness and the PUC 5.1 suite.
- Bytecode comparison: compile every Lua file in our projects with both
  compilers and compare the bytes.
- Output comparison: run generated programs on both; compare output, error text
  and tracebacks.
- C API: `lua-cjson`, `lpeg`, `luasocket`, unmodified.
- FFI: one C library of call signatures, built per ABI.
- GC stress build that collects at every allocation, plus ASan and UBSan.
- CI: x86-64 and ARM64 on Linux, macOS and Windows; wasm32 under Node.

## 11. Open decisions

| Question | Default in this plan |
|---|---|
| Drop the stored VLA length? | No. It would break `ffi.sizeof(vla)` |
| Lua/C API in the full build? | Yes. `threading` and `lua-cjson` need it |

## 12. Rules

- A failing conformance test blocks the phase. Tests are never weakened.
- No mutable globals, no assembly, no code generated at runtime.
- Every change reports size and `luajit -joff` ratio when it touches the VM.
- Add an optimization only with a benchmark that shows it.
- Keep LuaJIT's copyright notice in every file derived from it.
