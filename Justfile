set shell := ["sh", "-c"]

vm := "vm/target/lj"
vm_gcstress := "vm/target/lj-gcstress"
luajit := "luajit"
# Bootstrap needs the lj module tree and the lde-managed process dependency on
# package.path.  `lde sync` creates target/process; the workflow runs it first.
bootstrap_luapath := "target/?.lua;target/?/init.lua;target/process/?.lua;target/process/?/init.lua;target/process/raw/?.lua;./?.lua;./?/init.lua;;"

default: test

# Compatibility FFI front-end (ffi.cdef/new/typeof/...).  The same value must
# reach the C build (which gates the compat introspection natives) and the
# stdlib bundler (which decides whether to carry the ffi_cdef/ffi_compat Lua
# modules), so it is both a cflag and an exported environment variable.
compat := env_var_or_default("LJ_FFI_COMPAT", "1")
export LJ_FFI_COMPAT := compat

# The opcode table lives in src/ops.lua; the C VM includes the generated
# header (see the ISA contract in that file).  `just bootstrap` uses the plain
# LuaJIT host instead of lde.
ops:
    mkdir -p vm/target
    lde run -- genops vm/target/ops.h

# Compile the Lua standard library and the compiler into binary images
# (vm/target/*.ljbc) and emit them as one generated C file of byte arrays with
# explicit LEN symbols (see writeImages in src/init.lua).
stdlib: ops
    mkdir -p vm/target
    lde run -- embed vm/target/images.c

# Compile the C interpreter.
# libdl for ffi's dlopen (glibc only; folded into libc elsewhere).
dl := if os() == "linux" { "-ldl" } else { "" }

cflags := "-Wall -Wextra -Wno-array-bounds -std=c11 -O2 -fomit-frame-pointer -fno-asynchronous-unwind-tables -fno-unwind-tables -DLJ_FFI_COMPAT=" + compat

# -Wno-array-bounds: gcc false-positives on NaN-boxing's bit-masked pointers.
# -O2, not -O3: for a single-hot-function interpreter, -O3's extra inlining
# and unrolling bloat the dispatch loop's I-cache and usually lose (the same
# reason LuaJIT builds at -O2). -fomit-frame-pointer is already the x86-64
# default at -O1+; it is written out to document the intent.
#
# -O2, not -Os, and this is measured rather than assumed.  -Os saves about
# 40 KB of .text, and it costs 14-26% where the C helper path dominates --
# because it stops gcc inlining the helper call chain dispatched operations go
# through.  Instructions executed, perf stat -e instructions:u, -Os -> -O2:
# methods -26.4%, strings -23.3%, fib -15.9%, closures -13.2%, tables -5.2%,
# type -2.6%, loops -0.9%.  Wall clock agrees: methods -25.8%, strings -21.9%,
# closures -19.7%, fib -14.4%.
#
# -fno-asynchronous-unwind-tables: nothing unwinds through the C frames --
# errors are longjmp -- so the tables are dead weight, and dropping them
# takes .eh_frame from 8 KB to 140 bytes.  This one costs nothing.
build: ops stdlib
    mkdir -p vm/target
    gcc {{cflags}} -o {{vm}} vm/*.c vm/target/images.c -lm {{dl}}

# Bootstrap the Lua images with a plain LuaJIT host, then link the same C
# interpreter.  This is the fallback path for a clean checkout: it uses the
# lde-managed process dependency but not lde as the compiler host.  Run
# `lde sync` first so target/process and target/lj exist.
bootstrap-prepare:
    mkdir -p target vm/target
    [ -e target/process ] || (echo "bootstrap: run 'lde sync' first" >&2; exit 1)
    [ -e target/lj ] || ln -s "$PWD/src" target/lj

bootstrap-images: bootstrap-prepare bootstrap-ops
    LUA_PATH='{{bootstrap_luapath}}' {{luajit}} src/init.lua embed vm/target/images.c

# The bootstrap path generates ops.h with the plain LuaJIT host, like the
# images, so it never needs lde at build time.
bootstrap-ops: bootstrap-prepare
    mkdir -p vm/target
    LUA_PATH='{{bootstrap_luapath}}' {{luajit}} src/init.lua genops vm/target/ops.h

bootstrap: bootstrap-images
    mkdir -p vm/target
    gcc {{cflags}} -o {{vm}} vm/*.c vm/target/images.c -lm {{dl}}

# Collect before every allocation (PLAN §7.4), so a value reachable only from a
# C local, or an object still under construction, is exercised at every step.
# GC_MIN_THRESHOLD=1 is not a substitute, it misses allocations below the
# threshold (P1-34).
# Build the collect-on-every-allocation GC-stress VM.
build-gcstress: ops stdlib
    mkdir -p vm/target
    gcc {{cflags}} -DLJ_GC_STRESS=1 -o {{vm_gcstress}} vm/*.c vm/target/images.c -lm {{dl}}

# The stress collector is slow by design (a full collection per allocation: a
# 100k-node graph becomes O(n^2)), so this corpus is small on purpose.  The
# deep-graph cases in security/gc.test.lua run here with LJ_GC_TEST_N, and the
# rest of the suite is left to `just test`.
# Run the GC corpus on the stress build (small graphs: stress is O(n^2)).
test-gcstress: build-gcstress
    LJ_VM="$PWD/{{vm_gcstress}}" LJ_GC_TEST_N=300 LJ_GC_TEST_TABLES=300 lde test -- tests/security/gc.test.lua tests/security/gc_stress.test.lua

# Compile with sanitizers, for debugging the interpreter.
debug: ops stdlib
    mkdir -p vm/target
    clang -Wall -Wextra -std=c11 -g -O1 -DLJ_FFI_COMPAT={{compat}} -fsanitize=address,undefined -o {{vm}} vm/*.c vm/target/images.c -lm {{dl}}

# Run the whole test suite (compiler tests + the C VM through lde-test).
test: build
    lde test

# Run a single test file, e.g. `just test-one vm`.
test-one name: build
    lde test -- tests/{{name}}.test.lua

# Compile a .lua file to bytecode and run it on the C VM.
run file: build
    lde run -- run {{file}}

# The benchmark suite is its own lde package (benchmarks/): a fine-grained
# case catalog measured in isolated child processes against lj, LuaJIT and
# Lua 5.4.  It writes JSON plus the static site under benchmarks/web/data.
# Extra arguments go to the package, e.g.
# `just bench --only tables/unpack --platforms lj,luajit,lua`.
bench *args: build
    lde -C ./benchmarks run -- --perf {{args}}

# A small, tagged subset for local smoke checks.
bench-quick *args: build
    lde -C ./benchmarks run -- --quick --perf {{args}}

# The whole catalog plus perf counters (may take a while).
bench-full *args: build
    lde -C ./benchmarks run -- --full --perf {{args}}

# List the cases and which platforms are available.
bench-list: build
    lde -C ./benchmarks run -- --list

# Preview the generated interactive site locally.
bench-serve:
    python3 -m http.server 8790 --bind 127.0.0.1 --directory benchmarks/web

clean:
    rm -rf vm/target benchmarks/target
