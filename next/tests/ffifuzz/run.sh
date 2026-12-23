#!/bin/sh
# Compare FFI calls and callbacks with the oracle on random C signatures.
# Usage: run.sh <binary> [count] [first seed]
# Every program has 240 calls: scalar, struct, vector and complex arguments and
# results, callbacks with scalar types, and varargs. Uses CC (default: cc).
# Failing programs are kept.
set -eu
[ $# -ge 1 ] && [ -x "$1" ] || { echo "usage: $0 <binary> [count] [first seed]" >&2; exit 2; }
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
bin=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")
count=${2:-20} seed=${3:-1}
oracle=$here/../oracle-nojit/src/luajit
work=$(mktemp -d "${TMPDIR:-/tmp}/ffifuzz.XXXXXX")
export here bin oracle work

one() {
  d=$work/$1; mkdir "$d"; cd "$d"
  python3 "$here/gen.py" "$1" . || { echo "FAIL $1: generator"; return; }
  ${CC:-cc} -w -O1 -shared -fPIC -o t.so t.c 2>cc.log || { echo "FAIL $1: C compiler, see $d/cc.log"; return; }
  "$oracle" -joff t.lua >oracle.out 2>&1; echo "exit $?" >>oracle.out
  "$bin" -joff t.lua >out 2>&1; echo "exit $?" >>out
  if [ "$(tail -n1 oracle.out)" != "exit 0" ]; then echo "FAIL $1: oracle, see $d"
  elif cmp -s oracle.out out; then echo "ok $(grep -c ' | true | ' out) $(grep -c ' | false | ' out)"; cd /; rm -rf "$d"
  else echo "FAIL $1: $d"; diff oracle.out out | head -n 4 | cut -c1-200
  fi
}

if [ "${FFIFUZZ_SEED:-}" ]; then work=$FFIFUZZ_WORK; set +e; one "$FFIFUZZ_SEED"; exit 0; fi
i=$seed
while [ "$i" -lt $((seed + count)) ]; do echo "$i"; i=$((i + 1)); done |
  FFIFUZZ_WORK=$work xargs -P "$(nproc)" -I{} env FFIFUZZ_SEED={} sh "$0" "$bin" >"$work/log"
grep -v '^ok ' "$work/log" || :
awk -v n="$count" '/^ok /{p++; t += $2; e += $3} END {
  printf "%d programs, %d differ; %d calls succeed, %d raise the same error\n", n, n-p, t, e; exit p != n }' "$work/log" &&
  rm -rf "$work"
