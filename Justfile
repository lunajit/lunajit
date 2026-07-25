set shell := ["sh", "-c"]

vm := "vm/target/lj"

default: test

# Compile the C interpreter.
build:
    mkdir -p vm/target
    gcc -Wall -Wextra -std=c11 -O2 -o {{vm}} vm/vm.c -lm

# Compile with sanitizers, for debugging the interpreter.
debug:
    mkdir -p vm/target
    gcc -Wall -Wextra -std=c11 -g -O0 -fsanitize=address,undefined -o {{vm}} vm/vm.c -lm

# Run the whole test suite (compiler tests + the C VM through lde-test).
test: build
    lde test

# Run a single test file, e.g. `just test-one vm`.
test-one name: build
    lde test -- tests/{{name}}.test.lua

# Compile a .lua file to bytecode and run it on the C VM.
run file: build
    lde run -- run {{file}}

clean:
    rm -rf vm/target
