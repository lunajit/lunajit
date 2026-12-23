#!/bin/sh
# Compare a candidate binary with the oracle on random programs.
# Usage: run.sh [-g gen|templates] [-j jobs] [-c cachedir] [-q] [--random-hash] <binary> [count] [first seed]
#   -g templates runs the fixed-template smoke test instead of the generator.
#   -c keeps the oracle's results, to test several binaries on the same programs.
#   --random-hash disables pinning of LuaJIT's string hash seed (default: pinned).
# Exit code, stdout and stderr must be equal, except for addresses in stderr.
# Failing programs are kept; shrink one with reduce.py.
exec python3 "$(dirname -- "$0")/run.py" "$@"
