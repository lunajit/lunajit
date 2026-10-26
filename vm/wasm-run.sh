#!/bin/sh
# Run the wasm32-wasip1 VM as an LJ_VM target for lde-test.
#
# Unlike smoke-wasm.sh this wrapper accepts the same "-" stdin path and
# arbitrary guest arguments the native VM accepts, preopens the project
# directory, and exposes one deterministic environment variable for FFI tests.
#
#   LJ_VM="$PWD/vm/wasm-run.sh" lde test -- tests/ffi.test.lua
set -eu
cd "$(dirname "$0")/.."
WASM=${WASM:-vm/target/lj.wasm}
WASMTIME=${WASMTIME:-/tmp/wasmtime/wasmtime}
case "$WASM" in
/*) ;;
*) WASM="$PWD/$WASM" ;;
esac
[ -f "$WASM" ] || { echo "wasm-run: no module at $WASM (run just build-wasm)" >&2; exit 1; }
[ -x "$WASMTIME" ] || { echo "wasm-run: no wasmtime at $WASMTIME (set WASMTIME)" >&2; exit 1; }
exec "$WASMTIME" run -W exceptions=y --dir=. \
    --env=LJ_WASM_TEST=1 "$WASM" "$@"
