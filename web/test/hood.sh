#!/bin/sh
# Build and run the browser tests of hood-webgpu: hood.sh <hood> <winit> [browser]
# Needs what build.sh needs.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
out=$(mktemp -d "${TMPDIR:-/tmp}/lj-hood.XXXXXX")
trap 'rm -rf "$out"' EXIT
h=$1/packages w=$2/packages
"$here/../build.sh" --package hood="$h/hood/src" --package hood-core="$h/hood-core/src" \
  --package hood-webgpu="$h/hood-webgpu/src" --package winit="$w/winit/src" \
  --package winit-web="$w/winit-web/src" "$h/hood-webgpu/tests/browser" "$out"
node "$here/print.mjs" "$out" ${3:-software} ${4:-}
