#!/bin/sh
# Runs every benchmarks/*.lua on lj, LuaJIT, and PUC Lua, printing one row
# per benchmark: each VM's best wall time (of RUNS runs, white) with, in
# parens beside it, how much slower than the row's fastest it is as a
# decimal ratio — the fastest shows green 1x, the others green (close)
# through yellow to red (3x+ slower).  The jitted and unjitted (-int)
# variants of each platform are both shown; the header names are colored
# by platform — lj cyan, luajit blue, lua dark blue.
#
# Usage: benchmarks/run.sh [runs] [vm...]
#
# The trailing vm... arguments select which platforms to show (default:
# every installed one); pass e.g. `lj lj-int lua` to compare against PUC
# Lua without the jitted LuaJIT columns.
#
# Missing interpreters are skipped. Override the binaries with the
# LJ, LUAJIT, and LUA environment variables.

set -u
cd "$(dirname "$0")/.."

RUNS=${1:-3}
[ "$#" -gt 0 ] && shift
LJ=${LJ:-vm/target/lj}
LUAJIT=${LUAJIT:-luajit}
LUA=${LUA:-lua}

if [ ! -x "$LJ" ]; then
    echo "lj binary not found at $LJ — run 'just build' first" >&2
    exit 1
fi

RESET=$(printf "\033[0m")
BOLD=$(printf "\033[1m")
WHITE=$(printf "\033[37m")
GREEN=$(printf "\033[32m")
RED=$(printf "\033[31m")
CYAN=$(printf "\033[36m")          # lj
BLUE=$(printf "\033[34m")          # luajit
DBLUE=$(printf "\033[38;5;24m")    # lua — dark blue

# The installed platforms (jitted and unjitted variants), in display order.
# Explicit vm... arguments override the auto-detected list.
vms="lj lj-int"
if [ "$#" -gt 0 ]; then
    vms="$*"
else
    command -v "$LUAJIT" >/dev/null 2>&1 && vms="$vms luajit luajit-int"
    command -v "$LUA" >/dev/null 2>&1 && vms="$vms lua"
fi

# The table geometry: the benchmark column, then one 13-char column per
# platform, with " │ " separators (see the row and separator printers).
NAMEW=12
COLW=13

# color_of <vm>: the platform's column color (header names only).
color_of() {
    case $1 in
        lj|lj-int) printf "%s" "$CYAN" ;;
        luajit|luajit-int) printf "%s" "$BLUE" ;;
        lua) printf "%s" "$DBLUE" ;;
    esac
}

# grad <percent>: the 256-color gradient for "N% slower than the fastest":
# green at 0% through yellow at 100% to red at 200%+ (i.e. 1x, 2x, 3x).
grad() {
    awk -v p="$1" 'BEGIN {
        t = p / 200; if (t > 1) t = 1
        if (t < 0.5) { f = t * 2; r = 255 * f; g = 255 }
        else { f = (t - 0.5) * 2; r = 255; g = 255 - 255 * f }
        R = int(r / 51 + 0.5); G = int(g / 51 + 0.5)
        printf "\033[38;5;%dm", 16 + 36 * R + 6 * G
    }'
}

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

# center <width> <text>: prints text centered in `width` visible chars.
center() {
    w=$1 s=$2
    n=${#s}
    l=$(( (w - n) / 2 ))
    r=$(( w - n - l ))
    i=0; while [ "$i" -lt "$l" ]; do printf " "; i=$((i + 1)); done
    printf "%s" "$s"
    i=0; while [ "$i" -lt "$r" ]; do printf " "; i=$((i + 1)); done
}

# time_cell <time> <best> <width>: the time left-aligned in white, its
# parenthesized diff right-aligned in the same cell — green "1x" for the
# fastest, colored green to red for the rest.
time_cell() {
    t=$1 best=$2 w=$3
    if [ "$t" = "-" ]; then
        printf "%s" "$RED"
        center "$w" "-"
        printf "%s" "$RESET"
        return
    fi
    if [ "$t" = "$best" ]; then
        suffix="(1x)"
        scolor="$BOLD$GREEN"
    else
        r10=$(( t * 10 / best ))
        suffix="($((r10 / 10)).$((r10 % 10))x)"
        pct=$(( (t - best) * 100 / best ))
        scolor="$(grad "$pct")"
    fi
    printf "%s" "$WHITE${t}ms$RESET"
    n=$(( ${#t} + 2 + ${#suffix} ))
    i=$n; while [ "$i" -lt "$w" ]; do printf " "; i=$((i + 1)); done
    printf "%s" "$scolor$suffix$RESET"
}

# The header: the benchmark column, then one centered name per platform in
# its color, then a ─ line with ┼ at the column separators.
printf "%-12s" "benchmark"
for vm in $vms; do
    printf " │ "
    printf "%s" "$(color_of "$vm")"
    center $COLW "$vm"
    printf "%s" "$RESET"
done
printf "\n"
i=0; while [ "$i" -lt "$((NAMEW + 1))" ]; do printf "─"; i=$((i + 1)); done
for vm in $vms; do
    printf "┼"
    i=0; while [ "$i" -lt "$((COLW + 2))" ]; do printf "─"; i=$((i + 1)); done
done
printf "\n"

for f in benchmarks/*.lua; do
    name=$(basename "$f" .lua)
    # Times in platform order; "-" when a VM failed or is missing.
    times=""
    for vm in $vms; do
        times="$times $(time_vm "$vm" "$f")"
    done
    # The row's fastest time.
    best=""
    for t in $times; do
        if [ "$t" != "-" ]; then
            if [ -z "$best" ] || [ "$t" -lt "$best" ]; then best=$t; fi
        fi
    done
    printf "%-12s" "$name"
    set -- $times
    for vm in $vms; do
        t=$1; shift
        printf " │ "
        time_cell "$t" "$best" $COLW
    done
    printf "\n"
done
