#!/bin/sh
# Run many seeds: sh fuzz.sh <luajit> <reference luajit> valid|invalid first last [cases]
# Prints the totals and the first differences. HOST runs the comparison, if the
# reference cannot start other processes.
here=$(dirname "$0")
seq "$4" "$5" | xargs -P 8 -I@ "${HOST:-$2}" "$here/../compiler/check.lua" "$1" "$2" "$here/fuzz.lua" @ "${6:-300}" "$3" 2>&1 |
  awk '/^[0-9]+ results, / { runs++; results += $1; bad += $5; next }
       lines < 40 { lines++; print substr($0, 1, 600) }
       END { print runs + 0, "runs", results + 0, "results", bad + 0, "different" }'
