set shell := ["sh", "-c"]

vm := "vm/target/lj"
vm_nojit := "vm/target/lj-nojit"
luajit := "luajit"
# Bootstrap needs the lj module tree and the lde-managed process dependency on
# package.path.  `lde sync` creates target/process; the workflow runs it first.
bootstrap_luapath := "target/?.lua;target/?/init.lua;target/process/?.lua;target/process/?/init.lua;target/process/raw/?.lua;./?.lua;./?/init.lua;;"

default: test

# Compile the Lua standard library, the compiler, and the JIT into binary
# images (vm/target/*.ljbc) plus .s files that embed them with .incbin, so
# gcc never parses the bytecode (see writeImage in src/init.lua).
stdlib:
    mkdir -p vm/target
    lde run -- embed vm/target/stdlib
    lde run -- embed-compiler vm/target/compiler
    lde run -- embed-jit vm/target/jit

# The interpreter-only build embeds no JIT bundle, so it does not compile one.
stdlib-nojit:
    mkdir -p vm/target
    lde run -- embed vm/target/stdlib
    lde run -- embed-compiler vm/target/compiler

# Compile the C interpreter.
# libdl for ffi's dlopen (glibc only; folded into libc elsewhere).
dl := if os() == "linux" { "-ldl" } else { "" }

images := "vm/target/stdlib.s vm/target/compiler.s vm/target/jit.s"
images_nojit := "vm/target/stdlib.s vm/target/compiler.s"

# --- C source selection ------------------------------------------------------
# The build links explicit units, not a `vm/*.c` glob, so a target contains
# only the code its capabilities call for (vm/platform.h).  These groups are
# the extension point for the Windows, AArch64, RISC-V, and wasm lanes in
# PLAN.md: a cross build adds its platform/ABI/backend units here and selects
# the matching `images_*` set.
#
# vm_common_*: portable interpreter, compiler support, GC, and runtime helpers.
# vm_ffi: the SysV AMD64 foreign-call trampoline (LJ_HAS_FFI=1).
# vm_jit: machine-code entry, hot counters, and the jit natives (LJ_HAS_JIT=1).
#
# The concatenation order matches the shell's old `vm/*.c` expansion, so the
# shipping binary stays reproducible byte-for-byte; the groups sit where the
# capability boundaries fall in that order.
vm_common_early := "vm/bytecode.c vm/call.c vm/cdata.c vm/closure.c vm/convert.c vm/ctype.c vm/error.c"
vm_ffi := "vm/ffi.c vm/ffi_natives.c"
vm_common_mid := "vm/gc.c vm/gc_mark.c vm/inflate.c vm/interp.c"
vm_jit := "vm/jitcall.c vm/jithot.c vm/jit_natives.c"
vm_common_late := "vm/jitrt.c vm/libs.c vm/load.c vm/meta.c vm/prof.c vm/strings.c vm/tables.c vm/vm.c"
vm_common := vm_common_early + " " + vm_common_mid + " " + vm_common_late
vm_sources := vm_common_early + " " + vm_ffi + " " + vm_common_mid + " " + vm_jit + " " + vm_common_late
# The no-JIT build swaps the JIT units for the facade and embeds no jit image.
vm_sources_nojit := vm_common + " " + vm_ffi + " vm/scratch.c vm/jit_stub.c"

cflags := "-Wall -Wextra -Wno-array-bounds -std=c11 -O2 -fomit-frame-pointer -fno-asynchronous-unwind-tables -fno-unwind-tables"

# -Wno-array-bounds: gcc false-positives on NaN-boxing's bit-masked pointers.
# -O2, not -O3: for a single-hot-function interpreter, -O3's extra inlining
# and unrolling bloat the dispatch loop's I-cache and usually lose (the same
# reason LuaJIT builds at -O2). -fomit-frame-pointer is already the x86-64
# default at -O1+; it is written out to document the intent.
#
# -O2, not -Os, and this is measured rather than assumed.  -Os saves about
# 40 KB of .text, and it costs 14-26% on the benchmarks where the JIT's C
# helpers dominate -- because it stops gcc inlining the call chain
# (jitRtCall -> callDispatch -> callJit -> jitRunCode) that every compiled
# Lua call goes through.  Instructions executed, perf stat -e instructions:u,
# -Os -> -O2: methods -26.4%, strings -23.3%, fib -15.9%, closures -13.2%,
# tables -5.2%, type -2.6%, loops -0.9%.  Wall clock agrees: methods -25.8%,
# strings -21.9%, closures -19.7%, fib -14.4%.
#
# An earlier, shorter run read these as noise.  It was wrong, and the reason
# is worth keeping: the C helper path is a larger share of runtime once the
# JIT inlines more, so the cost of a slower helper grows as the JIT improves.
#
# -fno-asynchronous-unwind-tables: nothing unwinds through the C frames --
# errors are longjmp -- so the tables are dead weight, and dropping them
# takes .eh_frame from 8 KB to 140 bytes.  This one costs nothing.
build: stdlib
    mkdir -p vm/target
    gcc {{cflags}} -o {{vm}} {{vm_sources}} {{images}} -lm {{dl}}

# Interpreter-only build: the same shared units, with the JIT execution units
# excluded and vm/jit_stub.c supplying the facade (platform.h sets LJ_HAS_JIT=0
# from -DLJ_NOJIT=1).  The JIT bundle is not linked, so this binary never emits
# or runs machine code; `jit.compile` reports that the JIT is unavailable.
build-nojit: stdlib-nojit
    mkdir -p vm/target
    gcc {{cflags}} -DLJ_NOJIT=1 -o {{vm_nojit}} {{vm_sources_nojit}} {{images_nojit}} -lm {{dl}}

# Smoke-run the interpreter-only binary.  The full suite is JIT-shaped (many
# tests assert that hot functions produced machine code), so it is not a
# target here; `just test` covers the JIT build.
smoke-nojit: build-nojit
    echo 'print("nojit ok")' | {{vm_nojit}} -

# Bootstrap the Lua images with a plain LuaJIT host, then link the same C
# interpreter.  This is the fallback path for a clean checkout: it uses the
# lde-managed process dependency but not lde as the compiler host.  Run
# `lde sync` first so target/process and target/lj exist.
bootstrap-prepare:
    mkdir -p target vm/target
    [ -e target/process ] || (echo "bootstrap: run 'lde sync' first" >&2; exit 1)
    [ -e target/lj ] || ln -s "$PWD/src" target/lj

bootstrap-images: bootstrap-prepare
    LUA_PATH='{{bootstrap_luapath}}' {{luajit}} src/init.lua embed vm/target/stdlib
    LUA_PATH='{{bootstrap_luapath}}' {{luajit}} src/init.lua embed-compiler vm/target/compiler
    LUA_PATH='{{bootstrap_luapath}}' {{luajit}} src/init.lua embed-jit vm/target/jit

bootstrap: bootstrap-images
    mkdir -p vm/target
    gcc {{cflags}} -o {{vm}} {{vm_sources}} {{images}} -lm {{dl}}

# Compile with sanitizers, for debugging the interpreter.
debug: stdlib
    mkdir -p vm/target
    # -fno-sanitize=function: callJit calls raw machine code, which has no CFI cookie.
    clang -Wall -Wextra -std=c11 -g -O1 -fsanitize=address,undefined -fno-sanitize=function -o {{vm}} {{vm_sources}} {{images}} -lm {{dl}}

# Run the whole test suite (compiler tests + the C VM through lde-test).
test: build
    lde test

# Run a single test file, e.g. `just test-one vm`.
test-one name: build
    lde test -- tests/{{name}}.test.lua

# Compile a .lua file to bytecode and run it on the C VM.
run file: build
    lde run -- run {{file}}

# The benchmark suite is its own lde package (benchmarks/): an in-process
# harness that runs each workload N times inside each VM and reports
# best/median, so the numbers are not dominated by process startup or by a
# 1 ms shell clock.  Extra arguments go to the package, e.g.
# `just bench -n 4 -r 9 -p lj,lj-int`.
bench *args: build
    lde -C ./benchmarks run -- {{args}}

# List the benchmarks and which platforms are available.
bench-list: build
    lde -C ./benchmarks run -- --list

clean:
    rm -rf vm/target benchmarks/target
