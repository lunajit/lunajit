#!/bin/sh
# Build the interpreter-only wasm32-wasip1 binary.
#
# Stage 0 of the WASM lane (PLAN.md §6, §15.6): no JIT bundle, no machine code,
# no dlopen.  The images are embedded as C arrays (stdlib.c/compiler.c), the
# ffi is the static WASI import registry in vm/ffi_wasm.c, and setjmp/longjmp
# use wasi-sdk's SjLj lowering over the standard wasm exception-handling
# proposal (so run it on an engine that implements exceptions; wasmtime 20+
# does, and this script's smoke test passes -W exceptions=y).
#
# Environment:
#   WASI_SDK   wasi-sdk root (default /tmp/wasi-sdk)
#   OUT        output path (default vm/target/lj.wasm)
#   LDE        package runner used to compile the Lua images (default lde)
#   STACK_SIZE bytes of C stack in linear memory (default 8 MiB; run() keeps
#              its CallState array there, see vm/interp.c)
#   GC_MIN_THRESHOLD  collect after this many objects instead of the default
#              65536.  A small value is the GC stress build: it forces the
#              collector to run inside constructors and exposes any live Value
#              the conservative C-stack scan cannot see (see the lane report).
set -eu

cd "$(dirname "$0")/.."

WASI_SDK=${WASI_SDK:-/tmp/wasi-sdk}
OUT=${OUT:-vm/target/lj.wasm}
LDE=${LDE:-lde}
STACK_SIZE=${STACK_SIZE:-8388608}
GC_FLAGS=
if [ -n "${GC_MIN_THRESHOLD:-}" ]; then
    GC_FLAGS="-DGC_MIN_THRESHOLD=$GC_MIN_THRESHOLD"
fi

CLANG=$WASI_SDK/bin/clang
SYSROOT=$WASI_SDK/share/wasi-sysroot
[ -x "$CLANG" ] || { echo "build-wasm: no clang at $CLANG (set WASI_SDK)" >&2; exit 1; }

# The no-JIT interpreter: the shared VM units, the ABI-neutral ffi core with
# the wasm static-registry backend, and the facade instead of vm/jitcall.c,
# vm/jithot.c, and vm/jit_natives.c.
SOURCES="
vm/bytecode.c vm/call.c vm/cdata.c vm/closure.c vm/convert.c vm/ctype.c
vm/error.c vm/gc.c vm/gc_mark.c vm/inflate.c vm/interp.c vm/jitrt.c
vm/libs.c vm/load.c vm/meta.c vm/prof.c vm/strings.c vm/tables.c vm/vm.c
vm/ffi_core.c vm/ffi_natives.c vm/ffi_wasm.c vm/scratch.c vm/jit_stub.c
"

mkdir -p vm/target

# Target-resolved images: --writeImage emits C arrays for object == wasm, and
# a no-JIT target embeds no jit bundle (src/platform.lua).
LJ_TARGET_OS=wasi LJ_TARGET_ARCH=wasm32 "$LDE" run -- embed vm/target/stdlib
LJ_TARGET_OS=wasi LJ_TARGET_ARCH=wasm32 "$LDE" run -- embed-compiler vm/target/compiler

# -O2 and no unwind tables match the native build's reasoning.  -mllvm
# -wasm-enable-sjlj lowers setjmp/longjmp; -wasm-use-legacy-eh=false emits the
# standardized exception instructions instead of the removed legacy form.
# -D_WASI_EMULATED_PROCESS_CLOCKS supplies clock() (os.clock) from the wall
# clock, because WASI has no process CPU clock.
$CLANG --target=wasm32-wasip1 --sysroot="$SYSROOT" \
    -DLJ_NOJIT=1 -D_WASI_EMULATED_PROCESS_CLOCKS $GC_FLAGS \
    -Wall -Wextra -Wno-array-bounds -Wno-unused-but-set-variable \
    -std=c11 -O2 -fomit-frame-pointer \
    -fno-asynchronous-unwind-tables -fno-unwind-tables \
    -mllvm -wasm-enable-sjlj -mllvm -wasm-use-legacy-eh=false \
    -Wl,-z,stack-size="$STACK_SIZE" \
    -Wl,--initial-memory=67108864 -Wl,--max-memory=1073741824 \
    -Wl,--export-table -Wl,--growable-table -Wl,--export-memory \
    -o "$OUT" $SOURCES vm/target/stdlib.c vm/target/compiler.c \
    -lsetjmp -lm -lwasi-emulated-process-clocks

echo "build-wasm: $OUT"
