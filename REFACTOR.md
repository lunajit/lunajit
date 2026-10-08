# Refactor brief — lj

lj is a Lua VM: a C bytecode interpreter (`vm/`), a Lua compiler (`src/compiler/`),
a Lua-side method JIT (`src/jit/` + `src/asm/`), and a Lua standard library
(`src/stdlib/`).

The objective of the project is: **the most braindead-simple C Lua interpreter
possible.** Everything should be able to JIT-compile, and that is where the
performance comes from. GC is allowed to be a little complicated, because
performance depends on it, but it must stay modular and separate from
everything else.

This is a **pure refactor**. Behaviour must not change. 1146 tests must pass
before and after.

## Rules

1. **Delete slop comments.** This codebase is buried in essay comments that
   narrate history, quote benchmark numbers, justify past decisions and
   explain what an earlier version did. Delete all of that. Keep a comment only
   when it states a fact a competent reader cannot recover from the code in a
   few seconds (a hardware or ABI constraint, an invariant two files share, a
   non-obvious correctness argument). One or two lines maximum. Never add new
   commentary, never write a comment that restates the code.
2. **Every local, parameter and function gets a self-explanatory camelCase
   name.** `u32`, `s32`, `pb`, `rs`, `nc`, `sb`, `slen`, `i32ct`, `tmp`, `x`,
   `val`, `t2` are not names. Use the domain word: `bytesRead`, `classRanges`,
   `stringBytes`, `toSigned32`. Keep public API names exactly as they are
   (`string.gsub`, `ffi.cast`, `Proto:emit`, ...). In C, keep the existing
   lowerCamelCase convention that `vm/` already uses (`tabGet`, `newStr`,
   `gcAlloc`, `openLists`).
3. **Deduplicate.** Collapse copy-pasted blocks into one helper. If the same
   logic appears twice, it becomes a function. If a lookup table in one module
   restates a table in another, make one derive from the other.
4. **Split big files.** A file over ~400 lines should become two or more files
   with one clear responsibility each.
5. **Do not change behaviour.** Same results, same error message text (tests
   assert on it), same performance characteristics. Do not add features, do not
   "fix" anything. If you find a real bug, leave it and report it.
6. **Lua 5.1 only.** The Lua here also runs on the lj VM itself, which is a
   small Lua. No `goto` unless the file already uses it, no `//`, no integer
   `&`/`|`. `require("bit")` and `require("ffi")` are available.
7. **Do not commit.** Leave changes in the working tree.

## Verifying

```sh
just test    # must end with: Tests:  1146 passed, 1146 total
```

`just test` rebuilds everything, so run it after each significant step. For a
fast parse check on a Lua file: `luajit -e 'assert(loadfile("PATH"))'`.

## Reporting

Report the before/after line count for every file you touched, the exact final
`just test` line, and any bug you found but deliberately did not change.
