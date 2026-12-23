#!/bin/sh
# Usage: tests/size.sh <binary>
# Prints the size of a stripped copy of <binary> and the sizes of its .text,
# .rodata and .data sections (bytes).
set -eu

if [ "$#" -ne 1 ]; then
  echo "usage: $0 <binary>" >&2
  exit 2
fi

bin=$1
tmp=$(mktemp "${TMPDIR:-/tmp}/lj-size.XXXXXX")
trap 'rm -f "$tmp"' EXIT
cp "$bin" "$tmp"
strip "$tmp" 2>/dev/null || strip --strip-all "$tmp"

total=$(stat -c '%s' "$tmp")
echo "stripped: $total"
size -A "$tmp" | awk '
  $1 == ".text"   { text = $2 }
  $1 == ".rodata" { rodata = $2 }
  $1 == ".data"   { data = $2 }
  END {
    printf ".text: %d\n.rodata: %d\n.data: %d\n", text, rodata, data
  }'
