# lj

lj (lunajit) is a small, portable Lua VM which runs LuaJIT 2.1 programs. It is
made from LuaJIT's sources, with these differences:

- The interpreter is C, without any assembly. It is about as fast as
  `luajit -joff`.
- The compiler and the FFI's C declaration parser are written in Lua and run on
  the VM itself.
- FFI calls and callbacks need no code generation. They also work on WebAssembly.
- There is no JIT compiler yet. `jit.status()` returns `false`, and `jit.on()`
  does nothing.

The bytecode format, the `ffi` and `debug` libraries and the Lua/C API are those of
LuaJIT 2.1. The program is still called `luajit`, and `jit.version` starts with
`LuaJIT 2.1`, because programs check for it.

## Differences in behavior

| Change | Example |
|---|---|
| Syntax of LuaJIT 3.0 | `continue`, `const`, `a?.b`, `a ?? b`, `a += 1`, `7 // 2`, `...name` |
| 64-bit integers, pointers and vectors are table keys by value | `t[5LL]` and `t[5]` are the same |
| Number cdata works wherever a number does | `string.rep("a", 3LL)` |

`tests/diverges` has a test for each of them, and `PLAN.md` the details.

## Download

The [nightly release](https://github.com/lunajit/lunajit/releases/tag/nightly) has the program
(`luajit-*`) and the static library (`libluajit-*`) for Linux, Windows, macOS, FreeBSD, Android,
iOS (only the library) and the web. `tools/release.sh` builds these files.

## Build

    make -C src CC=clang

This needs GNU make and a C compiler. Use clang 19 or later for the best speed: other
compilers get a slower dispatch loop.

| Goal | Command |
|---|---|
| Smallest build | `make -C src amalg CC=gcc CCOPT="-Os -fomit-frame-pointer"` |
| No FFI | add `XCFLAGS=-DLUAJIT_DISABLE_FFI` |
| Windows x64, from Linux | `make -C src HOST_CC=clang CC=clang CROSS=x86_64-w64-mingw32- TARGET_SYS=Windows` |

## Status

| Platform | Tested |
|---|---|
| Linux x86-64 | yes |
| Linux ARM64 | with qemu only |
| Windows x64 | with wine only |
| WebAssembly | Node.js, Chromium and Firefox |
| macOS, iOS, Android | no |

## Tests

The tests compare with a LuaJIT without JIT, whose sources are in
`tests/oracle-nojit`. Build it once:

    make -C tests/oracle-nojit/src XCFLAGS=-DLUAJIT_DISABLE_JIT

| Command | What it does |
|---|---|
| `tests/run.sh src/luajit` | LuaJIT's, PUC-Rio's and lua-Harness test suites |
| `tests/diverges/run.sh src/luajit` | the intended differences |
| `tests/unwind/run.sh src/luajit` | errors through C and C++, callbacks, hooks, GC |
| `tests/capi/run.sh src/luajit` | lua-cjson, LPeg and LuaSocket. Downloads them |
| `tests/ffifuzz/run.sh src/luajit` | random C function signatures |
| `tests/fficache/run.sh src/luajit` | caches for cdata and C calls |
| `tests/fuzz/run.sh` | random programs |
| `tests/builds.sh` | builds and checks all configurations |

## Web

`web/build.sh` makes a web page of a directory with a `main.lua`. It needs Emscripten, and
this VM built with it (`make -C src HOST_CC=clang CC=emcc`) in a copy of the tree:

    web/build.sh --vm <copy>/src --package name=dir <app> <output directory>

- `main.lua` runs in a coroutine and calls `web.poll()` once per frame. `require("web")` has
  input, sound and time, `require("webgpu")` has the declarations of `webgpu.h`.
- `hood` and `winit` have backends for it, `hood-webgpu` and `winit-web`. Programs which use them
  do not need `web` themselves.
- `EM_PORT` is the path of `emdawnwebgpu.port.py`. The tests in `web/test` need Playwright:
  `host.sh` for the host, `hood.sh` and `winit.sh` for the two backends, and `packages.sh`
  for packages with JavaScript of their own.

## Change the compiler or the C declaration parser

Their sources are in `compiler` and `cparse`. The repository has their bytecode, too, so
that a build needs no Lua. After a change:

    make -C src privatebc   # writes the bytecode
    make -C src checkbc     # checks that it matches the source

## License

MIT, like LuaJIT. See `COPYRIGHT`.
