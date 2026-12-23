#!/bin/sh
# Build and run the tests of the web host: host.sh [browser...]
# Needs what build.sh needs, and MINIAUDIO, a directory with miniaudio.h.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
out=$(mktemp -d "${TMPDIR:-/tmp}/lj-host.XXXXXX")
trap 'rm -rf "$out"' EXIT
CPATH=${MINIAUDIO:?} "$here/../build.sh" --js --lib audio="$here/miniaudio.c" "$here/app" "$out"
mkdir "$out/shots"
cd "$out" && node "$here/run.mjs" "$out" "$@"
