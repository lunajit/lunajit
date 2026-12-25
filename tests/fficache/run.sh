#!/bin/sh
# Compare accesses to cdata and calls of C functions with LuaJIT, which has no
# caches for them. Usage: tests/fficache/run.sh <binary> [programs] [seed]
set -eu
dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
bin=$1 n=${2:-20} seed=${3:-1}
ORACLE=${ORACLE:-$dir/../oracle-nojit/src/luajit}
tmp=$(mktemp -d "${TMPDIR:-/tmp}/fficache.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
status=0
check() {
  "$ORACLE" "$@" >"$tmp/a" 2>&1 || :
  "$bin" "$@" >"$tmp/b" 2>&1 || :
  cmp -s "$tmp/a" "$tmp/b" && return
  echo "different: $*"; diff "$tmp/a" "$tmp/b" | cut -c1-200 | head -${LINES_MAX:-10}; status=1
}
check "$dir/invalidate.lua"
check "$dir/hooks.lua"
i=0
while [ $i -lt "$n" ]; do check "$dir/random.lua" $((seed + i)) 200; i=$((i + 1)); done
[ $status = 0 ] && echo "ok, $(wc -l <"$tmp/a") lines in the last one"
exit $status
