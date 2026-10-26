#!/bin/sh
# Run a chunk under wasmtime against the interpreter-only wasm build, and
# report the module's imports when wasm-tools is available.
#
# Usage: vm/smoke-wasm.sh [chunk.lua|chunk.ljbc]
#
# A .lua chunk is compiled to .ljbc first (the host compiler, not the wasm
# binary), then the precompiled chunk is run: that is the stage-0 acceptance
# path, and it does not need the embedded compiler at run time.
#
# Environment:
#   WASM       module to run (default vm/target/lj.wasm)
#   WASMTIME   wasmtime binary (default /tmp/wasmtime/wasmtime)
#   LDE        package runner used to compile a .lua input (default lde)
set -eu

cd "$(dirname "$0")/.."

WASM=${WASM:-vm/target/lj.wasm}
WASMTIME=${WASMTIME:-/tmp/wasmtime/wasmtime}
LDE=${LDE:-lde}

[ -f "$WASM" ] || { echo "smoke-wasm: no module at $WASM (run vm/build-wasm.sh)" >&2; exit 1; }
[ -x "$WASMTIME" ] || { echo "smoke-wasm: no wasmtime at $WASMTIME (set WASMTIME)" >&2; exit 1; }

if [ $# -gt 0 ]; then
	CHUNK=$1
else
	CHUNK=vm/target/wasm-smoke.lua
	printf 'print("wasm ok", 1 + 2, ("abc"):upper())\n' > "$CHUNK"
fi

case $CHUNK in
*.lua)
	LJ_TARGET_OS=wasi LJ_TARGET_ARCH=wasm32 "$LDE" run -- compile "$CHUNK" >/dev/null
	BC=${CHUNK%.lua}.ljbc
	;;
*)
	BC=$CHUNK
	;;
esac

# The chunk's directory must be preopened, because the VM opens the file by
# path.  wasmtime maps a host directory to the same guest path.
DIR=$(dirname "$BC")
chmod u+w "$DIR" 2>/dev/null || true

if command -v wasm-tools >/dev/null 2>&1; then
	wasm-tools validate "$WASM"
	echo "== imports =="
	wasm-tools print "$WASM" | grep -E '^ *\(import ' || true
	echo "== run =="
fi

# The module uses setjmp/longjmp lowered over the standard exception-handling
# proposal (wasi-sdk's SjLj), so exceptions must be enabled on the engine.
"$WASMTIME" run -W exceptions=y --dir="$DIR" -- "$WASM" "$BC"
