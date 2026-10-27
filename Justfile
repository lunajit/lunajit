set shell := ["sh", "-c"]

vm := "vm/target/lj"
vm_nojit := "vm/target/lj-nojit"
vm_gcstress := "vm/target/lj-gcstress"
luajit := "luajit"
# Bootstrap needs the lj module tree and the lde-managed process dependency on
# package.path.  `lde sync` creates target/process; the workflow runs it first.
bootstrap_luapath := "target/?.lua;target/?/init.lua;target/process/?.lua;target/process/?/init.lua;target/process/raw/?.lua;./?.lua;./?/init.lua;;"

default: test

# --- target selection --------------------------------------------------------
# A native build uses the host; a cross build sets LJ_TARGET_ARCH / LJ_TARGET_OS
# to the machine the binary will run on.  The same variables drive the Lua-side
# target descriptor for image emission (src/platform.lua), so they are exported
# to every recipe rather than repeated in each one.  The cross recipes below
# re-enter just with the pair set, which also selects the matching FFI unit and
# image emitter in this file.
target_arch := env_var_or_default("LJ_TARGET_ARCH", arch())
target_os := env_var_or_default("LJ_TARGET_OS", os())

export LJ_TARGET_ARCH := target_arch
export LJ_TARGET_OS := target_os

# LuaJIT-shaped FFI front-end (ffi.cdef/new/typeof/...).  The same value must
# reach the C build (which gates the compat introspection natives) and the
# stdlib bundler (which decides whether to carry the ffi_cdef/ffi_compat Lua
# modules), so it is both a cflag and an exported environment variable.
compat := env_var_or_default("LJ_FFI_COMPAT", "1")
export LJ_FFI_COMPAT := compat

# Only x86-64 Linux/macOS have a JIT in this tree (PLAN.md §14).  Every other
# target is interpreter-only, so the host `build`/`bootstrap` recipes follow the
# same capability rather than linking the x86 JIT into a tree built on, or for,
# an AArch64/RISC-V/Windows/wasm machine.
jit_target := if target_arch == "x86_64" {
    if target_os == "linux" { "jit" } else if target_os == "macos" { "jit" } else { "nojit" }
} else {
    "nojit"
}

# Compile the Lua standard library, the compiler, and (on a JIT target) the JIT
# into binary images (vm/target/*.ljbc) plus an embedder that carries the bytes
# and an explicit NAME_LEN (see writeImage in src/init.lua).
stdlib:
    mkdir -p vm/target
    lde run -- embed vm/target/stdlib
    lde run -- embed-compiler vm/target/compiler
    {{ if jit_target == "jit" { "lde run -- embed-jit vm/target/jit" } else { ":" } }}

# The interpreter-only build embeds no JIT bundle, so it does not compile one.
stdlib-nojit:
    mkdir -p vm/target
    lde run -- embed vm/target/stdlib
    lde run -- embed-compiler vm/target/compiler

# Compile the C interpreter.
# libdl for ffi's dlopen (glibc only; folded into libc elsewhere).
dl := if os() == "linux" { "-ldl" } else { "" }

images_jit := "vm/target/stdlib.s vm/target/compiler.s vm/target/jit.s"
images_nojit := "vm/target/stdlib.s vm/target/compiler.s"
images := if jit_target == "jit" { images_jit } else { images_nojit }

# --- C source selection ------------------------------------------------------
# The build links explicit units, not a `vm/*.c` glob, so a target contains
# only the code its capabilities call for (vm/platform.h).
#
# vm_common_*: portable interpreter, compiler support, GC, and runtime helpers.
# vm_ffi_core: the ABI-neutral foreign-call core (LJ_HAS_FFI=1).
# ffi_abi: exactly one trampoline/loader unit for the target ABI:
#   ffi_sysv64.c   x86-64 SysV (Linux/macOS)
#   ffi_win64.c    x86-64 Win64
#   ffi_aapcs64.c  AArch64 AAPCS64 (Linux/macOS/Android)
#   ffi_riscv64.c  RISC-V LP64D (Linux)
#   ffi_wasm.c     wasm32 static import registry
# vm_jit: machine-code entry, hot counters, and the jit natives (LJ_HAS_JIT=1).
#
# The concatenation order matches the shell's old `vm/*.c` expansion, so the
# shipping x86-64 binary keeps the same unit order; the FFI split changes only
# that unit's internal boundaries.
vm_common_early := "vm/bytecode.c vm/call.c vm/cdata.c vm/closure.c vm/convert.c vm/ctype.c vm/error.c"
ffi_abi := if target_arch == "wasm32" {
    "vm/ffi_wasm.c"
} else if target_arch == "riscv64" {
    "vm/ffi_riscv64.c"
} else if target_arch == "aarch64" {
    "vm/ffi_aapcs64.c"
} else if target_os == "windows" {
    "vm/ffi_win64.c"
} else {
    "vm/ffi_sysv64.c"
}
vm_ffi := "vm/ffi_core.c " + ffi_abi + " vm/ffi_natives.c"
vm_common_mid := "vm/gc.c vm/gc_mark.c vm/inflate.c vm/interp.c"
vm_jit := "vm/jitcall.c vm/jithot.c vm/jit_natives.c"
vm_common_late := "vm/jitrt.c vm/libs.c vm/load.c vm/meta.c vm/prof.c vm/strings.c vm/tables.c vm/vm.c"
vm_common := vm_common_early + " " + vm_common_mid + " " + vm_common_late
vm_sources := if jit_target == "jit" {
    vm_common_early + " " + vm_ffi + " " + vm_common_mid + " " + vm_jit + " " + vm_common_late
} else {
    vm_common + " " + vm_ffi + " vm/scratch.c vm/jit_stub.c"
}
# The no-JIT build swaps the JIT units for the facade and embeds no jit image.
vm_sources_nojit := vm_common + " " + vm_ffi + " vm/scratch.c vm/jit_stub.c"

cflags := "-Wall -Wextra -Wno-array-bounds -std=c11 -O2 -fomit-frame-pointer -fno-asynchronous-unwind-tables -fno-unwind-tables -DLJ_FFI_COMPAT=" + compat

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

# --- AArch64 (interpreter only, stage 0) ------------------------------------
# The lane links the AAPCS64 trampoline and the interpreter; no JIT unit is
# compiled and LJ_HAS_JIT stays 0 (vm/platform.h).  On an AArch64 host the
# compile is native; otherwise it runs in an arm64 container under podman's
# qemu-user/binfmt support.  The tree is bind-mounted at /work so the binary
# lands in vm/target on the host.  glibc (not musl) keeps dlopen behaviour the
# same as the shipping Linux build.
aarch64_base  := "docker.io/library/debian:bookworm"
aarch64_image := env_var_or_default("LJ_AARCH64_IMAGE", "localhost/lj-aarch64-gcc")
aarch64_sysroot := "vm/target/aarch64-sysroot"
aarch64_runner := "vm/target/lj-aarch64-run"
vm_aarch64 := "vm/target/lj-aarch64"

# Build the cross toolchain image once; reuse it afterwards.  A native AArch64
# host (Linux `aarch64` or macOS `arm64`) already has a compiler.
aarch64-toolchain:
    #!/bin/sh
    set -eu
    case "$(uname -m)" in aarch64|arm64) exit 0 ;; esac
    podman image exists {{aarch64_image}} && exit 0
    printf '%s\n' \
      'FROM {{aarch64_base}}' \
      'RUN apt-get update -qq && apt-get install -y -qq --no-install-recommends gcc libc6-dev make >/dev/null' \
      | podman build --arch arm64 -t {{aarch64_image}} -f - .

# `target_arch` is fixed when this Justfile is parsed, so each cross lane
# re-enters just with the target in the environment: that selects the ABI unit
# in vm_ffi, the image emitter in src/init.lua, and the stream in
# src/platform.lua.  (Setting LJ_TARGET_ARCH=aarch64 before invoking just does
# the same thing.)  The OS stays the host's for AArch64, so an Apple Silicon
# host builds its own Mach-O binary instead of a Linux one.
build-aarch64:
    LJ_TARGET_ARCH=aarch64 LJ_TARGET_OS={{ if target_os == "macos" { "macos" } else { "linux" } }} just _build-aarch64

_build-aarch64: stdlib-nojit aarch64-toolchain
    #!/bin/sh
    set -eu
    mkdir -p vm/target
    compile='gcc {{cflags}} -DLJ_NOJIT=1 -o {{vm_aarch64}} {{vm_sources_nojit}} {{images_nojit}} -lm {{dl}}'
    case "$(uname -m)" in
    aarch64|arm64) sh -c "$compile" ;;
    *)
        if [ "{{target_os}}" = macos ]; then
            echo "_build-aarch64: macOS AArch64 needs an Apple Silicon host" >&2
            exit 1
        fi
        podman run --arch arm64 --rm -v "$PWD:/work" -w /work {{aarch64_image}} sh -c "$compile"
        ;;
    esac

# Runs the AArch64 binary natively on an AArch64 host, or in the toolchain
# container (qemu-user/binfmt) everywhere else.
smoke-aarch64: build-aarch64
    #!/bin/sh
    set -eu
    case "$(uname -m)" in
    aarch64|arm64) ./{{vm_aarch64}} tests/vm/target-smoke.lua ;;
    *) podman run --arch arm64 --rm -v "$PWD:/work" -w /work {{aarch64_image}} \
         ./{{vm_aarch64}} tests/vm/target-smoke.lua ;;
    esac

# Host-side runner for the test suite: lde-test spawns LJ_VM once per case, and
# a `podman run` per case is far too slow.  A native AArch64 host runs the
# binary directly; elsewhere extract the target's glibc from the toolchain
# image and let qemu-aarch64-static resolve it with -L.
aarch64-runner: build-aarch64 aarch64-toolchain
    #!/bin/sh
    set -eu
    mkdir -p vm/target
    case "$(uname -m)" in
    aarch64|arm64)
        printf '#!/bin/sh\nexec "%s/%s" "$@"\n' "$PWD" "{{vm_aarch64}}" > {{aarch64_runner}}
        ;;
    *)
        command -v qemu-aarch64-static >/dev/null || {
            echo "aarch64-runner: qemu-aarch64-static is not installed" >&2; exit 1; }
        if [ ! -x "{{aarch64_sysroot}}/lib/ld-linux-aarch64.so.1" ]; then
            rm -rf {{aarch64_sysroot}}
            mkdir -p {{aarch64_sysroot}}
            podman create --arch arm64 --name lj-aarch64-sysroot {{aarch64_image}} >/dev/null
            trap 'podman rm -f lj-aarch64-sysroot >/dev/null 2>&1 || true' EXIT
            podman export lj-aarch64-sysroot | tar -x -C {{aarch64_sysroot}}
            podman rm -f lj-aarch64-sysroot >/dev/null 2>&1 || true
        fi
        printf '#!/bin/sh\nexec qemu-aarch64-static -L "%s/%s" "%s/%s" "$@"\n' \
          "$PWD" "{{aarch64_sysroot}}" "$PWD" "{{vm_aarch64}}" > {{aarch64_runner}}
        ;;
    esac
    chmod +x {{aarch64_runner}}

# The full suite asserts JIT code generation, which this lane does not have.
# These are the target-neutral suites: the interpreter (vm), the standard
# library (which reaches libc/libm through the FFI), and the FFI suite itself.
test-aarch64: aarch64-runner
    LJ_VM="$PWD/{{aarch64_runner}}" lde test -- tests/vm.test.lua tests/stdlib.test.lua tests/ffi.test.lua

# --- Android AArch64 (interpreter only, stage 0) ----------------------------
# bionic, not glibc: the loader, dlopen, and libc differ, so this lane is built
# and run inside the Termux image, which supplies a full /system/lib64.  The
# AAPCS64 trampoline is shared with Linux/macOS AArch64; `ffi.os` reports
# "android" (vm/libs.c).  As on Linux AArch64, LJ_HAS_JIT is 0.
android_image := env_var_or_default("LJ_ANDROID_IMAGE", "docker.io/termux/termux-docker:aarch64")
android_clang := env_var_or_default("LJ_ANDROID_CLANG", "localhost/lj-termux-clang")
vm_android := "vm/target/lj-android-aarch64"

# Like the Debian toolchain image: build once, reuse.
android-toolchain:
    #!/bin/sh
    set -eu
    podman image exists {{android_clang}} && exit 0
    podman rm -f lj-termux-clang-build >/dev/null 2>&1 || true
    podman run --arch arm64 --name lj-termux-clang-build {{android_image}} \
      sh -c 'apt-get update -qq && apt-get install -y -qq clang'
    podman commit lj-termux-clang-build {{android_clang}} >/dev/null
    podman rm lj-termux-clang-build

build-android:
    LJ_TARGET_ARCH=aarch64 LJ_TARGET_OS=android just _build-android

# The Termux entrypoint drops privileges to the unprivileged termux user, and
# a rootless bind mount is not writable from it, so the link output goes to the
# container's $TMPDIR and is copied out afterwards.
_build-android: stdlib-nojit android-toolchain
    #!/bin/sh
    set -eu
    podman rm -f lj-android-build >/dev/null 2>&1 || true
    trap 'podman rm -f lj-android-build >/dev/null 2>&1 || true' EXIT
    podman run --arch arm64 --name lj-android-build -v "$PWD:/work:ro" -w /work \
      {{android_clang}} sh -c \
      'clang {{cflags}} -DLJ_NOJIT=1 -o "$TMPDIR/lj-android-aarch64" {{vm_sources_nojit}} {{images_nojit}} -lm -ldl'
    podman cp lj-android-build:/data/data/com.termux/files/usr/tmp/lj-android-aarch64 {{vm_android}}

smoke-android: build-android
    podman run --arch arm64 --rm -v "$PWD:/work" -w /work {{android_image}} \
      ./{{vm_android}} tests/vm/target-smoke.lua

# --- RISC-V64GC (interpreter only, stage 0) ---------------------------------
# Stage 0: interpreter, stdlib, and FFI only (PLAN.md §13.3, §15.3).  There is
# no RISC-V JIT backend, so the build links the JIT facade and embeds no jit
# image.  A cross gcc is needed on a foreign host; qemu-riscv64-static (with a
# RISC-V sysroot) or a riscv64 container runs the result.
riscv_cc := env("RISCV_CC", "riscv64-linux-gnu-gcc")
# Everything up to the first space is the emulator; the rest is passed through.
riscv_runner := env("RISCV_RUNNER", "qemu-riscv64-static -L /tmp/lj-riscv-rootfs")
riscv_run_script := "vm/target/lj-riscv64-run"
vm_riscv64 := "vm/target/lj-riscv64"

build-riscv64:
    LJ_TARGET_OS=linux LJ_TARGET_ARCH=riscv64 just _build-riscv64

_build-riscv64: stdlib-nojit
    mkdir -p vm/target
    {{riscv_cc}} {{cflags}} -DLJ_NOJIT=1 -o {{vm_riscv64}} {{vm_sources_nojit}} {{images_nojit}} -lm {{dl}}

# Wrapper so lde-test can spawn the target binary once per case; the emulator
# arguments cannot be part of LJ_VM itself.
riscv-runner: build-riscv64
    printf '#!/bin/sh\nexec %s "%s/%s" "$@"\n' "{{riscv_runner}}" "$PWD" "{{vm_riscv64}}" > {{riscv_run_script}}
    chmod +x {{riscv_run_script}}

smoke-riscv64: riscv-runner
    {{riscv_run_script}} tests/vm/target-smoke.lua

# Target-neutral suites, as on AArch64: the JIT tests assert x86 codegen and
# are not part of an interpreter-only lane.
test-riscv64: riscv-runner
    LJ_VM="$PWD/{{riscv_run_script}}" lde test -- tests/vm.test.lua tests/stdlib.test.lua tests/ffi.test.lua

# --- Windows x86-64 (stage 0: interpreter only) -----------------------------
# Cross-build from Linux with llvm-mingw, e.g.
#   MINGW_CC=/opt/llvm-mingw/bin/x86_64-w64-mingw32-clang just build-windows-nojit
# On Windows (where just is not installed) the equivalent is:
#   lde run -- embed vm/target/stdlib
#   lde run -- embed-compiler vm/target/compiler
#   clang @vm/build-windows.rsp
# lde.exe detects the Windows host, so the embedder emits PE .rdata, and the
# JIT bundle is never generated.  Windows ARM64 is build-gated in
# vm/platform.h until the AArch64 backend lands.
mingw_cc := env("MINGW_CC", "x86_64-w64-mingw32-clang")

build-windows-nojit:
    LJ_TARGET_OS=windows LJ_TARGET_ARCH=x86_64 just _build-windows-nojit

# vm/build-windows.rsp is the source of truth for the Windows build: the VM
# runs `clang @vm/build-windows.rsp` because it has no `just`.  It keeps the
# C frames' unwind tables (stage 0 has no JIT unwind metadata, and Windows may
# unwind on longjmp).
_build-windows-nojit: stdlib-nojit
    {{mingw_cc}} @vm/build-windows.rsp

# --- wasm32-wasip1 (PLAN.md §6, §15.6) --------------------------------------
# No JIT bundle, no executable memory, no dlopen.  Images are emitted as C
# arrays (target.object == wasm), setjmp/longjmp uses wasi-sdk SjLj over the
# standardized exception proposal, and the ffi is a static import registry.
# The scripts hold the exact flags, so they also run outside `just`.
wasi_sdk := env_var_or_default("WASI_SDK", "/tmp/wasi-sdk")
wasmtime := env_var_or_default("WASMTIME", "/tmp/wasmtime/wasmtime")
vm_wasm := "vm/target/lj.wasm"

build-wasm:
    WASI_SDK={{wasi_sdk}} vm/build-wasm.sh

smoke-wasm chunk="": build-wasm
    WASMTIME={{wasmtime}} vm/smoke-wasm.sh {{chunk}}

# Run the target-neutral FFI suite against the wasm module through a wrapper
# that preserves stdin, argv, and a test environment variable.
test-wasm-ffi: build-wasm
    WASMTIME={{wasmtime}} WASM="$PWD/{{vm_wasm}}" LJ_VM="$PWD/vm/wasm-run.sh" lde test -- tests/ffi.test.lua

# Full interpreter/stdlib/FFI surface for the no-JIT wasm target.  JIT/asm
# suites stay in the native x86 job; the target facade reports no machine code.
test-wasm: build-wasm
    WASMTIME={{wasmtime}} WASM="$PWD/{{vm_wasm}}" LJ_VM="$PWD/vm/wasm-run.sh" \
      lde test -- tests/vm.test.lua tests/stdlib.test.lua tests/ffi.test.lua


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
    {{ if jit_target == "jit" { "LUA_PATH='" + bootstrap_luapath + "' " + luajit + " src/init.lua embed-jit vm/target/jit" } else { ":" } }}

bootstrap: bootstrap-images
    mkdir -p vm/target
    gcc {{cflags}} -o {{vm}} {{vm_sources}} {{images}} -lm {{dl}}

# Collect before every allocation (PLAN §7.4), so a value reachable only from a
# C local, or an object still under construction, is exercised at every step.
# Native targets only (wasm has no C-stack scan); GC_MIN_THRESHOLD=1 is not a
# substitute, it misses allocations below the threshold (P1-34).
# Build the collect-on-every-allocation GC-stress VM.
build-gcstress: stdlib
    mkdir -p vm/target
    gcc {{cflags}} -DLJ_GC_STRESS=1 -o {{vm_gcstress}} {{vm_sources}} {{images}} -lm {{dl}}

# The stress collector is slow by design (a full collection per allocation: a
# 100k-node graph becomes O(n^2)), so this corpus is small on purpose.  The
# deep-graph cases in security/gc.test.lua run here with LJ_GC_TEST_N, and the
# rest of the suite is left to `just test`.
# Run the GC corpus on the stress build (small graphs: stress is O(n^2)).
test-gcstress: build-gcstress
    LJ_VM="$PWD/{{vm_gcstress}}" LJ_GC_TEST_N=300 LJ_GC_TEST_TABLES=300 lde test -- tests/security/gc.test.lua tests/security/gc_stress.test.lua

# Compile with sanitizers, for debugging the interpreter.
debug: stdlib
    mkdir -p vm/target
    # -fno-sanitize=function: callJit calls raw machine code, which has no CFI cookie.
    clang -Wall -Wextra -std=c11 -g -O1 -DLJ_FFI_COMPAT={{compat}} -fsanitize=address,undefined -fno-sanitize=function -o {{vm}} {{vm_sources}} {{images}} -lm {{dl}}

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

# --- FFI fixtures and validation --------------------------------------------
# The FFI tests load this shared library with ffi.lib(); they skip cleanly when
# it has not been built.  layout.c is the layout oracle the parser/layout tests
# diff against.  Both are host-native; cross-target fixtures are built by the
# target lanes.
ffi-fixture:
    mkdir -p tests/ffi/native
    cc -O2 -fPIC {{ if os() == "macos" { "-dynamiclib" } else { "-shared" } }} -o tests/ffi/native/libffi_fixture.{{ if os() == "macos" { "dylib" } else { "so" } }} tests/ffi/native/ffi_fixture.c
    cc -O2 -std=c11 -o tests/ffi/native/layout tests/ffi/native/layout.c

# Build + test + the FFI benchmark regression gate.  The loop also builds the
# fixture above before running the suite.
ffi-validate:
    lua tools/ffi_validate.lua

clean:
    rm -rf vm/target benchmarks/target
