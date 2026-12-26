#!/bin/sh
# Build and run the browser tests of packages: packages.sh <directory with their repositories> [browser...]
# These are the ones with JavaScript of their own: treble, wonderland, winit and curl-sys. Only the modules
# with it are taken, and utf8, which wonderland needs. Needs what build.sh needs.
set -eu
here=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
from=$1; shift
out=$(mktemp -d "${TMPDIR:-/tmp}/lj-packages.XXXXXX")
trap 'rm -rf "$out"' EXIT
mkdir -p "$out/app/utf8" "$out/app/treble/raw" "$out/app/wonderland/font" "$out/app/winit-web" "$out/app/curl-sys"
cp "$here/packages/main.lua" "$out/app"
cp "$from/treble/src/raw/web.lua" "$out/app/treble/raw"
cp "$from/wonderland/src/font/browser.lua" "$from/wonderland/src/font/utf8.lua" "$out/app/wonderland/font"
cp -r "$from"/utf8/src/* "$out/app/utf8"
cp "$from/winit/packages/winit-web/src/files.lua" "$out/app/winit-web"
cp "$from/curl-sys/src/web.lua" "$out/app/curl-sys"
"$here/../build.sh" "$out/app" "$out/web"
cd "$out" && node "$here/packages.mjs" "$out/web" "$@"
