#!/bin/sh
# Tests for FFI calls and callbacks on wasm32. Needs emcc in PATH.
# Usage: run.sh <binary> [fuzz programs]
# The binary is only used to run tools/ffigen.lua and to find libluajit.a.
# JS selects another engine (default: node), LDFLAGS adds linker flags.
# Failing programs are kept.
#
# Everything runs in three modes:
#   module  no thunks in the image, small modules are created at runtime
#   both    thunks for the signatures of the app, modules for all others
#   thunk   the host refuses to create modules
set -eu
[ $# -ge 1 ] && [ -x "$1" ] || { echo "usage: $0 <binary> [fuzz programs]" >&2; exit 2; }
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
src=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)
bin=$src/$(basename -- "$1")
count=${2:-4}
JS=${JS:-node} CC=${CC:-emcc}
work=$(mktemp -d "${TMPDIR:-/tmp}/wasmffi.XXXXXX")
fail=0
CF="-O2 -sSUPPORT_LONGJMP=wasm -mbulk-memory -mnontrapping-fptoint -msign-ext"
LF="-sSTACK_SIZE=1048576 -sALLOW_MEMORY_GROWTH -sALLOW_TABLE_GROWTH -sENVIRONMENT=node -sNODERAWFS -sNODE_HOST_ENV ${LDFLAGS:-}"
libc=$($CC -print-file-name=libc.a 2>/dev/null || :)
[ -f "$libc" ] || libc=$(em-config CACHE)/sysroot/lib/wasm32-emscripten/libc.a

compile() { $CC $CF -I"$src" -I"$src/include" -w -c "$1" -o "$2"; }
# link <name> <libs for ffigen> <ffigen arguments> <linker arguments>
link() {
  "$bin" "$here/../../tools/ffigen.lua" -o "$work/$1.syms.c" $2 --lib "c=$libc" $3 2>"$work/$1.gen" ||
    { cat "$work/$1.gen"; exit 1; }
  $CC $CF -fno-builtin -I"$src" -c "$work/$1.syms.c" -o "$work/$1.syms.o"
  $CC $CF $LF "$work/$1.syms.o" $4 "$src/libluajit.a" -o "$work/$1.js"
}
# check <text> <expected last line> <command...>
check() {
  text=$1 want=$2; shift 2
  "$@" >"$work/out" 2>&1 || echo "exit $?" >>"$work/out"
  if [ "$(tail -n 1 "$work/out")" = "$want" ]; then echo "$text: ok"
  else echo "$text: FAILED"; tail -n 20 "$work/out" | cut -c1-200; fail=1; fi
}
modes() {  # name script expected
  check "$1, modules" "$3" env FFI_MODE=module $JS "$work/$1-m.js" "$2"
  check "$1, thunks and modules" "$3" env FFI_MODE=both $JS "$work/$1-t.js" "$2"
  check "$1, thunks only" "$3" env FFI_MODE=thunk $JS "$work/$1-b.js" "$2"
}
build() {  # name script objects
  link "$1-m" "--lib test=$3" "--no-thunks $2" "$src/build/cli/luajit.o $3 -sEXIT_RUNTIME"
  link "$1-t" "--lib test=$3" "$2" "$src/build/cli/luajit.o $3 -sEXIT_RUNTIME"
  cat "$here/block.js" "$work/$1-t.js" >"$work/$1-b.js"
  sed -i "s/$1-b\.wasm/$1-t.wasm/g" "$work/$1-b.js"
}

compile "$here/cases.c" "$work/cases.o"
build cases "$here/cases.lua" "$work/cases.o"
modes cases "$here/cases.lua" "cases: ok"

i=1
while [ "$i" -le "$count" ]; do
  d=$work/fuzz$i; mkdir "$d"
  "$bin" "$here/gen_fuzz.lua" "$d" 500 "$i"
  compile "$d/fuzz.c" "$d/fuzz.o"
  build "fuzz$i" "$d/fuzz.lua" "$d/fuzz.o"
  modes "fuzz$i" "$d/fuzz.lua" "fuzz: ok"
  i=$((i + 1))
done

# Callbacks from the event loop. The runtime and the Lua state stay alive.
compile "$here/async.c" "$work/async.o"
link async "--lib test=$work/async.o" "$here/async.lua" "$work/async.o"
for k in main yielded dead error freed; do
  (cd "$here"; $JS "$work/async.js" async.lua $k 2>&1 || echo "exit $?") >>"$work/async.txt"
done
if cmp -s "$here/async.expected" "$work/async.txt"; then echo "event loop: ok"
else echo "event loop: FAILED"; diff "$here/async.expected" "$work/async.txt" || :; fail=1; fi

# Suspend a C function with JSPI, if the engine has it.
if $JS -e 'process.exit(WebAssembly.Suspending ? 0 : 1)' 2>/dev/null; then jspi=$JS
elif $JS --experimental-wasm-jspi -e 'process.exit(WebAssembly.Suspending ? 0 : 1)' 2>/dev/null; then
  jspi="$JS --experimental-wasm-jspi"
else jspi=; fi
if [ "$jspi" ]; then
  compile "$here/jspi.c" "$work/jspi.o"
  link jspi "--lib test=$work/jspi.o" "$here/jspi.lua" "$work/jspi.o -sJSPI"
  check "suspend with JSPI" "jspi: ok" $jspi "$work/jspi.js" "$here/jspi.lua"
  # Callbacks from the event loop while a C function is suspended.
  compile "$here/suspend.c" "$work/suspend.o"
  link suspend "--lib test=$work/suspend.o" "$here/suspend.lua" "$work/suspend.o -sJSPI -sJSPI_EXPORTS=t_fire"
  for k in callback nested error; do
    (cd "$here"; $jspi "$work/suspend.js" suspend.lua $k 2>&1 || echo "exit $?") >>"$work/suspend.txt"
  done
  if cmp -s "$here/suspend.expected" "$work/suspend.txt"; then echo "event loop while suspended: ok"
  else echo "event loop while suspended: FAILED"; diff "$here/suspend.expected" "$work/suspend.txt" || :; fail=1; fi
else echo "suspend with JSPI: skipped, not supported by the engine"; fi

# A Lua error runs the destructors of C++ frames. catch (...) doesn't stop it.
$CC $CF -fwasm-exceptions -c "$here/cxx.cpp" -o "$work/cxx.o"
link cxx "--lib test=$work/cxx.o" "$here/cxx.lua" "$src/build/cli/luajit.o $work/cxx.o -fwasm-exceptions -lc++ -lc++abi -sEXIT_RUNTIME"
check "error through a C++ frame" "cxx: ok" $JS "$work/cxx.js" "$here/cxx.lua"

if [ "$fail" = 0 ]; then rm -rf "$work"; else echo "kept: $work"; fi
exit "$fail"
