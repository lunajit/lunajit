#!/bin/sh
# Tests for the behavior which differs from LuaJIT 2.1 on purpose.
#
# Usage: tests/diverges/run.sh <binary>
#
# Each test compares with values in the test itself. The C module is built in a
# temporary directory. Exit status is 0 only if all tests pass.
set -eu

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <binary>" >&2
  exit 2
fi

dir=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
bin=$(CDPATH= cd -- "$(dirname -- "$1")" && pwd)/$(basename -- "$1")
DIVERGES_MODDIR=$(mktemp -d "${TMPDIR:-/tmp}/diverges.XXXXXX")
trap 'rm -rf "$DIVERGES_MODDIR"' EXIT HUP INT TERM
export DIVERGES_MODDIR
${CC:-cc} -shared -fPIC -O2 -I"$dir/../../src/include" -o "$DIVERGES_MODDIR/capi.so" "$dir/capi.c"

status=0
for test in "$dir"/*.lua; do
  if out=$("$bin" "$test" 2>&1); then
    echo "$(basename -- "$test"): $(echo "$out" | grep -c '^ok ') ok"
  else
    echo "$(basename -- "$test"): FAILED"
    echo "$out" | grep -v '^ok ' || :
    status=1
  fi
done
exit $status
