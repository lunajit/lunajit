#!/bin/sh
# Build and run the browser tests of winit-web: winit.sh <winit> [browser]
# Needs what build.sh needs.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
out=$(mktemp -d "${TMPDIR:-/tmp}/lj-winit.XXXXXX")
trap 'rm -rf "$out"' EXIT
w=$1/packages
"$here/../build.sh" --package winit="$w/winit/src" --package winit-web="$w/winit-web/src" \
  "$w/winit-web/tests/browser" "$out"
node "$here/winit.mjs" "$out" ${2:-software}
