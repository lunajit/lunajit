#!/bin/sh
# Runs every benchmarks/*.lua on lj, LuaJIT (JIT on + off), and PUC Lua.
# Prints one row per benchmark with the wall time of each VM (best of RUNS runs).
#
# Usage: benchmarks/run.sh [runs]
#
# Missing interpreters are skipped. Override the binaries with the
# LJ, LUAJIT, and LUA environment variables.

set -u
cd "$(dirname "$0")/.."

RUNS=${1:-3}
LJ=${LJ:-vm/target/lj}
LUAJIT=${LUAJIT:-luajit}
LUA=${LUA:-lua}

if [ ! -x "$LJ" ]; then
    echo "lj binary not found at $LJ — run 'just build' first" >&2
    exit 1
fi

vms="lj lj-int"
command -v "$LUAJIT" >/dev/null 2>&1 && vms="$vms luajit luajit-int"
command -v "$LUA" >/dev/null 2>&1 && vms="$vms lua"

# time_vm <vm> <file>: echoes the best wall time in milliseconds, or "-".
time_vm() {
    vm=$1 file=$2
    case $vm in
        lj)         set -- "$LJ" "$file" ;;
        lj-int)     set -- env LJ_NOJIT=1 "$LJ" "$file" ;;
        luajit)     set -- "$LUAJIT" "$file" ;;
        luajit-int) set -- "$LUAJIT" "-j" "off" "$file" ;;
        lua)        set -- "$LUA" "$file" ;;
    esac
    best=""
    i=0
    while [ "$i" -lt "$RUNS" ]; do
        i=$((i + 1))
        start=$(date +%s%N)
        "$@" >/dev/null 2>&1 || { echo "-"; return; }
        end=$(date +%s%N)
        ms=$(( (end - start) / 1000000 ))
        [ -z "$best" ] || [ "$ms" -lt "$best" ] && best=$ms
    done
    echo "$best"
}

printf '%-12s' "benchmark"
for vm in $vms; do printf '%12s' "$vm"; done
printf '\n'

for f in benchmarks/*.lua; do
    name=$(basename "$f" .lua)
    printf '%-12s' "$name"
    for vm in $vms; do
        ms=$(time_vm "$vm" "$f")
        if [ "$ms" = "-" ]; then
            printf '%12s' "fail"
        else
            printf '%10sms' "$ms"
        fi
    done
    printf '\n'
done
