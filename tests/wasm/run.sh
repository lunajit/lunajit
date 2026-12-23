#!/bin/sh
# Conformance tests for a wasm32 build which runs under Node.js.
# Usage: run.sh <binary>
# 1. Runs ../run.sh. All differences must be listed in expected.txt.
# 2. Runs the tests which start other processes in the oracle, but lets them
#    start the wasm32 binary.
set -u
[ $# -eq 1 ] && [ -x "$1" ] || { echo "usage: $0 <binary>" >&2; exit 2; }
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
bin=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")
tests=$here/.. oracle=$here/../oracle-nojit/src/luajit
work=$(mktemp -d "${TMPDIR:-/tmp}/wasm-tests.XXXXXX")
trap 'rm -rf "$work"' EXIT
fail=0

"$tests/run.sh" "$bin" >"$work/log"
grep 'tests=' "$work/log"
sed -n 's/^  different: //p' "$work/log" | tr ',' '\n' | tr -d ' ' | grep -v '^(none)$' | sort >"$work/diff"
grep -v '^#' "$here/expected.txt" | cut -f1 | sort >"$work/expected"
comm -23 "$work/diff" "$work/expected" | sed 's/^/UNEXPECTED difference: /' >"$work/bad"
comm -13 "$work/diff" "$work/expected" | sed 's/^/listed in expected.txt, but the same: /'
cat "$work/bad"
[ -s "$work/bad" ] && fail=1
echo "expected differences: $(comm -12 "$work/diff" "$work/expected" | wc -l)"

child() {  # suite file args...
  suite=$1 file=$2; shift 2
  for b in "$oracle" "$bin"; do
    rm -rf "$work/d"; cp -r "$tests/vendor/$suite" "$work/d"
    [ -f "$tests/patched/$file" ] && cp "$tests/patched/$file" "$work/d/"
    cp "$tests/puc-driver.lua" "$work/d/__driver.lua"
    cp -r "$(dirname "$b")/jit" "$work/d/"
    (cd "$work/d" && LUA_PATH="?;./?.lua;;" timeout 120 "$oracle" -joff \
      -e "arg = {[-1] = '$b', [0] = ''}" "$@" "$file" 2>&1 </dev/null; echo "exit $?") |
      sed -e "s#$b#<LUAJIT>#g" -e 's/0x[0-9a-fA-F]*/ADDR/g' >"$work/out.$(basename "$(dirname "$b")").$([ "$b" = "$bin" ] && echo c || echo o)"
  done
  if cmp -s "$work"/out.*.o "$work"/out.*.c; then echo "started by the oracle: $file same ($(wc -l <"$(ls "$work"/out.*.c)") lines)"
  else echo "started by the oracle: $file DIFFERENT"; diff "$work"/out.*.o "$work"/out.*.c | head -n 20; fail=1; fi
}
child lua-Harness/test_lua 241-standalone.t -l profile_luajit21
child lua-Harness/test_lua 320-stdin.t -l profile_luajit21
child lua-Harness/test_lua 411-luajit.t -l profile_luajit21
child lua5.1-tests main.lua
exit $fail
