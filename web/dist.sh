#!/bin/sh
# Build libluajit-web-wasm32, all that's needed to make web apps without
# Emscripten: dist.sh [--vm dir] <output directory>
#   include/       headers of the Lua API
#   lib/           libluajit.a and the host
#   sysroot/       C library
#   clang.cfg      options for clang --config=, to compile C code of an app
#   link.txt       arguments for wasm-ld, one per line, relative to this directory
#   symbols.txt    library, name and signature of what an app can use with the FFI
#   web/           app.js, app.wasm (without C code of an app), index.html
#                  and the Lua modules web and webgpu
# Needs emcc and node in PATH and EM_PORT, the path of emdawnwebgpu.port.py.
set -eu
tool=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
vm=${LJ_VM:-}
[ "${1:-}" = --vm ] && { vm=$2; shift 2; }
[ $# = 1 ] && [ -f "$vm/libluajit.a" ] || { sed -n '2,13s/^# //p' "$0" >&2; exit 2; }
rm -rf "$1"; mkdir -p "$1"; out=$(CDPATH= cd -- "$1" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/lj-dist.XXXXXX")
trap 'rm -rf "$work"' EXIT
lj="node $vm/luajit"
CF="-Os -sSUPPORT_LONGJMP=wasm -mbulk-memory -mnontrapping-fptoint -msign-ext"
# The kind of exceptions which all browsers know.
export EMCC_CFLAGS="${EMCC_CFLAGS:-} -sWASM_LEGACY_EXCEPTIONS"
port=--use-port=$EM_PORT:opt_level=2
mkdir "$out/include" "$out/lib" "$out/web"

cp "$vm/include/"*.h "$vm/include/lua.hpp" "$out/include/"
cp "$vm/ffi/ccall_wasm.h" "$out/include/lj_ccall_wasm.h"
cp "$vm/libluajit.a" "$out/lib/"
# On other systems a Lua module written in C gets the API from this library. Here it is linked into the app.
printf '!<arch>\n' >"$out/lib/liblde_stub.a"
emcc $CF -Wall -I"$vm" -I"$vm/include" -I"$tool" -c "$tool/web.c" -o "$out/lib/web.o"

# The Lua modules.
sed -n '/^\/\* CDEF/,/^\/\* END/p' "$tool/web.h" | sed '1d;$d' >"$work/cdef"
sed -e "/@CDEF@/{s/@CDEF@.*//;r $work/cdef
a ]]
}" "$tool/web.lua" >"$out/web/web.lua"
h=$(dirname "$EM_PORT")/webgpu/include/webgpu/webgpu.h
mkdir "$work/inc"
for f in stdint stddef math; do : >"$work/inc/$f.h"; done
emcc -E -P -nostdinc -I"$work/inc" -DWGPU_SKIP_PROCS "$h" -o "$work/webgpu.i"
$lj "$tool/genwebgpu.lua" "$work/webgpu.i" "$h" "$out/web/webgpu.lua"

# Linking anything builds the C++ part of WebGPU.
echo 'int main(void) { return 0; }' >"$work/t.cpp"
em++ $CF "$port" "$work/t.cpp" -o "$work/t.js"
sys=$(em-config CACHE)/sysroot a=$sys/lib/wasm32-emscripten
webgpu=$(ls -t "$a"/libemdawnwebgpu-*-O2.a | head -n 1)

# A program which refers to all symbols, for the JS part of all of them.
$lj "$vm/../tools/ffigen.lua" -o "$work/syms.c" --no-thunks --all --list "$out/symbols.txt" \
  --lib web="$out/lib/web.o" --lib webgpu="$webgpu" --lib c="$a/libc.a,$a/libdlmalloc.a" --js webgpu=wgpu \
  "$out/web/web.lua" "$out/web/webgpu.lua"
emcc $CF -w -fno-builtin -I"$vm" -I"$vm/include" -c "$work/syms.c" -o "$work/syms.o"
# C code of an app can also call functions which are in no library, because they
# are written in JS: those of the C headers, and what the C libraries use.
llvm=$(dirname "$(em-config LLVM_ROOT)/x")
"$llvm/llvm-nm" -u --quiet "$a/libc.a" "$a/libc++-legacyexcept.a" "$a/libc++abi-legacyexcept.a" "$a/libunwind-legacyexcept.a" 2>/dev/null |
  sed -n 's/^ *U //p' | sort -u >"$work/undefined"
node "$tool/dist.mjs" js "$(em-config CACHE)" "$work/undefined" >"$work/js.c"
emcc $CF -w -fno-builtin -c "$work/js.c" -o "$work/js.o"
em++ $CF -fwasm-exceptions "$out/lib/web.o" "$work/syms.o" "$work/js.o" "$out/lib/libluajit.a" -o "$out/web/app.js" -v \
  "$port" --js-library "$tool/library_web.js" --pre-js "$tool/pre.js" \
  -O1 -sENVIRONMENT=web,worker -sSTACK_SIZE=1048576 -Wl,--stack-first -sALLOW_MEMORY_GROWTH -sALLOW_TABLE_GROWTH \
  --closure 1 -sFORCE_FILESYSTEM -lidbfs.js -sINCOMING_MODULE_JS_API=canvas,preRun,onAbort,print,printErr \
  2>"$work/log" || { cat "$work/log" >&2; exit 1; }
cp "$tool/shell.html" "$out/web/index.html"

mkdir -p "$out/sysroot/lib/wasm32-emscripten"
cp -rL "$sys/include" "$out/sysroot/"
# Not the headers of ports, nor of libraries which the JS part has no support for.
(cd "$out/sysroot/include" && rm -rf fakesdl AL EGL GL GLES GLES2 GLES3 GLFW KHR SDL X11 mimalloc* \
  freetype2 harfbuzz crc32.h deflate.h gzguts.h inffast.h inffixed.h inflate.h inftrees.h trees.h zconf.h zlib.h zutil.h)
node "$tool/dist.mjs" link "$work/log" "$out" "$a"
emstrip --strip-debug "$out"/sysroot/lib/wasm32-emscripten/*.a "$out/lib/web.o"
cat >"$out/clang.cfg" <<'C'
--target=wasm32-unknown-emscripten
--sysroot=<CFGDIR>/sysroot
-idirafter <CFGDIR>/sysroot/include/compat
-idirafter <CFGDIR>/include
# As on other systems. For WebAssembly, clang hides all symbols which a library does not mark.
-fvisibility=default
-fwasm-exceptions
-mllvm -wasm-enable-sjlj
-mllvm -wasm-use-legacy-eh
-mbulk-memory
-mnontrapping-fptoint
-msign-ext
C
