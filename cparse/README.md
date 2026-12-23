# C declaration parser for the FFI

`cparse.lua` parses the C declarations and types given to the FFI library. It runs
on a private thread, see `../src/compile/private.c`, and reaches the C type table only
through the primitives in `../src/ffi/cparse.c`. `make privatebc` in `../src` embeds
it as bytecode, `make checkbc` compares the committed bytecode with the source.

The chunk creates one instance of the parser, which is the function
`parse(source, multi, kwhidden, nparams, params)`:

- `multi` true: the declarations of an `ffi.cdef`. Otherwise one abstract type,
  whose id is returned.
- `kwhidden`: an earlier declaration has a name which is spelled like a keyword.
- `params`: array of the `nparams` arguments for `$`. Numbers are converted to
  integers.
- `throw(message)` raises an error without the position of the caller. `throw(n)`
  is for argument n, which is not a type parameter.

x86 calling conventions, the 4 byte alignment limit of x86/SysV and iOS, and
big-endian bit fields are not there.

## What lj_cparse() does

- It stops the GC while the parser runs. A finalizer could add types otherwise.
- After an error it drops the new types. Changes to older ones stay.
- It caches the ids of strings for single types. A string is added if parsing it
  again would give the same id: only existing types were used or interned. Every
  new name, every completed type and every error clears the cache. Types that
  create an element on every parse (functions, struct bodies) are never cached.

## Tests

`luajit ../compiler/check.lua <luajit> <reference> <script>` runs a script with two
LuaJITs that have `ffi.typeinfo` and compares what it prints.

- `edge.lua`: directed cases for the parser.
- `private.lua`: what programs could see of the parser and the cache.
- `sh fuzz.sh <luajit> <reference> valid|invalid first last`: fuzzer, by seed.
- `gather.lua`, `corpus.lua`: collect and compare existing declarations.
- `bench.lua`: speed. Run it with each LuaJIT.
