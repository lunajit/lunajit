#!/bin/sh
# Build all configurations and run a short check of each.
# Usage: builds.sh [stripped sizes are printed, too]
set -u
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
work=$(mktemp -d "${TMPDIR:-/tmp}/lj-builds.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail=0
check='local t = {} for i = 1, 100 do t[i] = i * 2 end
assert(loadstring("return ...")(#t) == 100)
assert(select("#", pcall(error, "x")) == 2)
assert(coroutine.wrap(function(a) return a end)(7) == 7)
local ok, ffi = pcall(require, "ffi")
if ok then assert(ffi.new("int[3]", 1, 2, 3)[2] == 3 and ffi.sizeof("struct { int a; double b; }") == 16) end
assert(ok ~= (NOFFI or false))'
build() {  # name, make arguments...
  name=$1; shift
  rm -rf "$work/t"; mkdir "$work/t"
  (cd "$here/.." && tar cf - --exclude=src/build --exclude='*.a' --exclude='*.so' --exclude=src/luajit \
    src compiler cparse image tools) | (cd "$work/t" && tar xf -)
  cp "$here/../.relver" "$work/t/" 2>/dev/null
  if ! make -C "$work/t/src" clean >/dev/null 2>&1 || ! make -C "$work/t/src" -j4 "$@" >"$work/log" 2>&1; then
    echo "FAILED $name"; grep -E 'error|undefined' "$work/log" | head -5; fail=1; return
  fi
  grep -E 'warning' "$work/log" | sort -u | head -3
  case "$*" in *DISABLE_FFI*) pre='NOFFI = true ';; *) pre=;; esac
  if ! "$work/t/src/luajit" -e "$pre$check"; then echo "BROKEN $name"; fail=1; return; fi
  strip "$work/t/src/luajit"
  echo "ok $name, $(wc -c <"$work/t/src/luajit") bytes"
}
O="CCOPT=-Os -fomit-frame-pointer"
for cc in clang gcc; do
  command -v $cc >/dev/null || continue
  build "$cc" CC=$cc
  build "$cc -Os" CC=$cc "$O"
  build "$cc -Os amalg" amalg CC=$cc "$O"
  build "$cc -Os amalg, no FFI" amalg CC=$cc "$O" XCFLAGS=-DLUAJIT_DISABLE_FFI
  build "$cc -Os, unpacked images" CC=$cc "$O" XCFLAGS=-DLUAJIT_UNPACKED_IMAGES
  build "$cc, internal unwinding" CC=$cc XCFLAGS=-DLUAJIT_UNWIND_INTERNAL
done
exit $fail
