set shell := ["sh", "-c"]

vm := "vm/target/lj"

default: test

# Compile the Lua standard library and the compiler into C headers.
stdlib:
    lde run -- embed vm/stdlib.h
    lde run -- embed-compiler vm/compiler.h
    lde run -- embed-jit vm/jit.h

# Compile the C interpreter.
# libdl for ffi's dlopen (glibc only; folded into libc elsewhere).
dl := if os() == "linux" { "-ldl" } else { "" }

# -Wno-array-bounds: gcc false-positives on NaN-boxing's bit-masked pointers.
build: stdlib
    mkdir -p vm/target
    # Whole-program optimization lets the compiler inline the interpreter's
    # hot table and call paths across translation units.
    gcc -Wall -Wextra -Wno-array-bounds -std=c11 -O3 -flto -o {{vm}} vm/*.c -lm {{dl}}

# Compile with sanitizers, for debugging the interpreter.
debug: stdlib
    mkdir -p vm/target
    # -fno-sanitize=function: callJit calls raw machine code, which has no CFI cookie.
    clang -Wall -Wextra -std=c11 -g -O1 -fsanitize=address,undefined -fno-sanitize=function -o {{vm}} vm/*.c -lm {{dl}}

# Run the whole test suite (compiler tests + the C VM through lde-test).
test: build
    lde test

# Run a single test file, e.g. `just test-one vm`.
test-one name: build
    lde test -- tests/{{name}}.test.lua

# Compile a .lua file to bytecode and run it on the C VM.
run file: build
    lde run -- run {{file}}

# Run the benchmark suite (lj vs luajit vs lua).
bench: build
    benchmarks/run.sh

clean:
    rm -rf vm/target
