#!/bin/sh
# Build a web app: build.sh [options] <directory with main.lua> <output directory>
#   --vm dir          source directory of a VM built for wasm32
#   --package name=dir  Lua package, name for require()
#   --lib name=file   link a C library (.c, .o or .a), name for ffi.load()
#   --js              declared functions which are in no library are from a JS
#                     library of Emscripten
#   --title text      title of the page
#   --all             link all declared functions, not only the used ones
#   --plain           do not compress the bundle
# Needs emcc and node in PATH and EM_PORT, the path of emdawnwebgpu.port.py.
set -eu
tool=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
vm=${LJ_VM:-} title= used=--used gzip="gzip -9n" libs= js= packages=
while [ $# -gt 2 ]; do
  case $1 in
    --vm) vm=$2; shift;;
    --package) packages="$packages $2"; shift;;
    --lib) libs="$libs $2"; shift;;
    --js) js="--js js";;
    --title) title=$2; shift;;
    --all) used=;;
    --plain) gzip=cat;;
    *) echo "unknown option $1" >&2; exit 2;;
  esac
  shift
done
[ $# = 2 ] && [ -f "$1/main.lua" ] && [ -f "$vm/libluajit.a" ] ||
  { sed -n '2,12s/^# //p' "$0" >&2; exit 2; }
app=$(CDPATH= cd -- "$1" && pwd)
mkdir -p "$2"; out=$(CDPATH= cd -- "$2" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/lj-web.XXXXXX")
trap 'rm -rf "$work"' EXIT
lj="node $vm/luajit"
CF="-Os -sSUPPORT_LONGJMP=wasm -mbulk-memory -mnontrapping-fptoint -msign-ext"

# Files of the app and the modules of the host.
[ -e "$app/web.lua" ] && { echo "$app/web.lua hides the module of the host" >&2; exit 1; }
mkdir "$work/app"
cp -rL "$app/." "$work/app/"
for p in $packages; do
  [ -f "${p#*=}/init.lua" ] || { echo "${p#*=} has no init.lua" >&2; exit 1; }
  mkdir "$work/app/${p%%=*}"
  cp -rL "${p#*=}/." "$work/app/${p%%=*}/"
done
sed -n '/^\/\* CDEF/,/^\/\* END/p' "$tool/web.h" | sed '1d;$d' >"$work/cdef"
sed -e "/@CDEF@/{s/@CDEF@.*//;r $work/cdef
a ]]
}" "$tool/web.lua" >"$work/app/web.lua"
find "$work/app" -name '*.lua' >"$work/files"

# The webgpu module, if a file of the app uses it.
port=
if [ ! -e "$work/app/webgpu.lua" ] && xargs -d '\n' grep -qE "require *\(?[\"']webgpu[\"']" <"$work/files"; then
  h=$(dirname "$EM_PORT")/webgpu/include/webgpu/webgpu.h
  mkdir "$work/inc"
  for f in stdint stddef math; do : >"$work/inc/$f.h"; done
  emcc -E -P -nostdinc -I"$work/inc" -DWGPU_SKIP_PROCS "$h" -o "$work/webgpu.i"
  set --; [ "$used" ] && while read -r f; do set -- "$@" "$f"; done <"$work/files"
  $lj "$tool/genwebgpu.lua" "$work/webgpu.i" "$h" "$work/app/webgpu.lua" "$@"
  port=--use-port=$EM_PORT js="--js webgpu=wgpu"
fi

# C libraries, the host and the symbol table.
emcc $CF -Wall -I"$vm" -I"$vm/include" -I"$tool" -c "$tool/web.c" -o "$work/web.o"
args="--lib web=$work/web.o" link=
for l in $libs; do
  name=${l%%=*} file=${l#*=}
  case $file in *.c) emcc $CF -w -c "$file" -o "$work/$name.o"; file=$work/$name.o;; esac
  args="$args --lib $name=$file" link="$link $file"
done
if [ "$port" ]; then
  # The C++ part of the port. Linking anything builds it.
  echo 'int main(void) { return 0; }' >"$work/t.cpp"
  em++ $CF "$port:opt_level=2" "$work/t.cpp" -o "$work/t.js"
  args="$args --lib webgpu=$(ls -t "$(em-config CACHE)"/sysroot/lib/wasm32-emscripten/libemdawnwebgpu-*-O2.a | head -n 1)"
fi
libc=$(em-config CACHE)/sysroot/lib/wasm32-emscripten
libc=$libc/libc.a,$libc/libdlmalloc.a
find "$work/app" -name '*.lua' >"$work/files"
set --; while read -r f; do set -- "$@" "$f"; done <"$work/files"
$lj "$vm/../tools/ffigen.lua" -o "$work/syms.c" --no-thunks $used $args --lib "c=$libc" $js "$@"
emcc $CF -fno-builtin -I"$vm" -I"$vm/include" -c "$work/syms.c" -o "$work/syms.o"

em++ $CF "$work/web.o" "$work/syms.o" $link "$vm/libluajit.a" -o "$out/app.js" \
  ${port:+$port:opt_level=2} --js-library "$tool/library_web.js" --pre-js "$tool/pre.js" \
  -sENVIRONMENT=web,worker -sSTACK_SIZE=1048576 -Wl,--stack-first -sALLOW_MEMORY_GROWTH -sALLOW_TABLE_GROWTH \
  --closure 1 -sFORCE_FILESYSTEM -lidbfs.js -sINCOMING_MODULE_JS_API=canvas,preRun,onAbort,print,printErr ${WEB_LDFLAGS:-}

# The bundle: a tar file in a fixed order.
(cd "$work/app" && find . -type f ! -path '*/.*' | sed 's/^..//' | LC_ALL=C sort >"$work/files" &&
  tar --format=ustar --owner=0 --group=0 --mode=644 --mtime=@0 -cf "$work/bundle" -T "$work/files")
$gzip <"$work/bundle" >"$out/app.bundle"
: "${title:=$(basename "$app")}"
title=$(printf %s "$title" | sed 's/&/\&amp;/g; s/</\&lt;/g; s/[&/\]/\\&/g')
sed "s/@TITLE@/$title/" "$tool/shell.html" >"$out/index.html"
