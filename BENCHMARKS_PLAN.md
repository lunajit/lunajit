# Benchmarks plan: fine-grained LuaJIT / Lua 5.4 / lj comparison

Status: proposal. This document plans a replacement for the current
`benchmarks/` package. It does not change benchmark code by itself.

The target is a reproducible, fine-grained benchmark suite in the spirit of
[LuaJIT-Benchmarks](https://gitspartv.github.io/LuaJIT-Benchmarks/), but with
automated measurement, instruction/code-size counts, historical runs, and an
interactive static site that shows each result next to the exact code sample
that produced it.

## 0. Verdict

Replace the seven whole-program workloads with a case catalog whose smallest
unit is one language or FFI operation, for example:

```lua
unpack(t)
unpack(t, 1, 2)
unpack(t, 2)
unpack(t, 2, 3)
t[1], t[2]
```

Each case is a runnable Lua file that returns metadata and one or more variants.
A runner compiles each variant on each runtime, validates its checksum, then
records:

- CPU/wall time per iteration or operation;
- retired instructions and cycles from `perf` (where available);
- static bytecode instruction count and bytes;
- JIT machine-code instruction count and bytes (where the runtime exposes it);
- JIT compile/region/trace/bail counts;
- peak RSS;
- the checksum and the exact source text.

The suite must compare four things explicitly, never conflate them:

1. `lj` JIT vs LuaJIT JIT (headline direct comparison).
2. `lj` interpreter vs LuaJIT interpreter (fair interpreter comparison).
3. `lj` JIT vs `lj` interpreter and LuaJIT JIT vs LuaJIT interpreter (JIT ROI).
4. Lua 5.4 as a language/stdlib baseline, only on the common subset; features
   Lua 5.4 does not have are typed unsupported, not zero.

The current suite is a useful smoke test but cannot answer the questions the
new suite asks. It measures seven coarse bodies, only in-process best/median
time, has no static metrics, no FFI/syntax/JIT cases, and its cross-platform
"results must agree" check is wrong for Lua 5.4 numeric, bit, PRNG, and
feature-availability differences.
It also stops the whole run at the first load failure, which hides every later
case.

## 1. Research inputs

Repo facts used here:

- Current harness: `benchmarks/src/harness.lua`, runner
  `benchmarks/src/init.lua`, platform table `benchmarks/src/platforms.lua`,
  case list `benchmarks/src/defs.lua`.
- Interpreter baseline and methodology: `INTERP_PERF.md`.
- `lj` bytecode: `src/compiler/opcodes.lua`, `src/compiler/disasm.lua`,
  `src/compiler/serialize.lua`; JIT code emission:
  `src/jit/codegen.lua`, `src/jit/emit/init.lua`, `src/jit/exec.lua`;
  hot thresholds: `vm/jithot.c` (`JIT_HOT=56`, `LJ_JIT_HOT`);
  profiler: `vm/prof.c`, `vm/prof.h` (`LJ_PROFILE`, `LJ_PROFILE_BUILD`).
- `lj` FFI: `src/stdlib/ffi.lua`, `vm/ffi_core.c`, `vm/ffi_natives.c`,
  `vm/cdata.c`, `vm/ctype.c`, `tests/ffi.test.lua`.
- `lj` JIT feature/restriction inventory: `src/jit/init.lua`,
  `src/jit/analysis/facts.lua`, `src/jit/analysis/support.lua`,
  `src/jit/expand.lua`, `tests/jit.test.lua`.
- `lj` syntax extensions: `src/compiler/parser.lua`, `src/compiler/expr.lua`,
  `src/compiler/stmt.lua`, `src/compiler/loop.lua`, `tests/vm.test.lua`,
  `tests/parser.test.lua`.

External references:

- [LuaJIT-Benchmarks site](https://gitspartv.github.io/LuaJIT-Benchmarks/) and
  [source](https://github.com/GitSparTV/LuaJIT-Benchmarks). The site is
  hand-authored: numbers, assembly, and annotations are literals in
  `generatehtml.lua`; only one case has a runnable harness. Borrow the case
  anatomy (predefines, ordered code variants, JIT-on/JIT-off/plain-Lua
  triangulation, static assembly evidence, a conclusion), not the authoring
  pipeline.
- [LuaJIT 3.0 syntax extensions issue](https://github.com/LuaJIT/LuaJIT/issues/1475)
  and [Mike Pall's executable conformance gist](https://gist.github.com/MikePall/a8372d92cb2e6380cf56e78f69ee70a4).
- [LuaJIT 2.1 extensions](https://luajit.org/extensions.html),
  [LuaJIT running/optimization flags](https://luajit.org/running.html),
  [FFI API](https://luajit.org/ext_ffi_api.html),
  [FFI semantics](https://luajit.org/ext_ffi_semantics.html),
  [LuaJIT status](https://luajit.org/status.html).
- [Lua 5.4 reference manual](https://www.lua.org/manual/5.4/manual.html),
  plus the 5.4 sources for strings, tables, GC, and constant folding.
- Real-world anchors: OpenResty, LÖVE, Neovim, Torch, Redis scripting,
  NodeMCU, luacheck/LuaRocks.

## 2. Findings that shape the design

These are not design preferences; they are observed or documented constraints.

1. **`lj` is not a Lua 5.4 implementation.** It is Lua 5.1 semantics with
   IEEE-754 doubles, no integer subtype, no coroutine/debug/utf8 libraries, no
   `_G`, no `collectgarbage`, and a reduced stdlib. Cases must declare
   requirements and be marked unsupported rather than failing.
2. **LuaJIT's new syntax is build-dependent.** Current 2.1 documentation
   backports most of the 3.0 syntax, but stock/older builds and this
   workstation's build differ. Never infer support from `jit.version`; compile
   a probe chunk for each feature.
3. **`lj`'s FFI is a different API from LuaJIT's.** `lj` has
   `ffi.lib`/`ffi.fn`/`ffi.struct`/ctype constructors; LuaJIT has
   `ffi.cdef`/`ffi.new`/`ffi.typeof`/`ffi.load`/`ffi.C`. The two cannot be
   compared by running one source file. Cases need per-runtime setup and code.
4. **`lj`'s FFI is narrower and has lossy integer paths.** It has no
   `ffi.cdef`, `ffi.new`, `ffi.C`, callbacks, varargs, unions/bitfields,
   `ffi.offsetof`/`ffi.alignof`, or struct-by-value arguments/returns; i64/u64
   and cdata arithmetic pass through `double`, so values above 2^53 are not
   exact. The suite must isolate those as conformance/performance cases, not
   assume LuaJIT-equivalent operations.
5. **`lj`'s JIT is a method/region compiler, not a trace compiler.** It
   compiles hot functions or numeric/backward-jump loop regions (at most two
   per proto), refuses generic-for, returns/jumps out of regions, dynamic
   calls, closures/varargs in regions, and various unsafe writes. LuaJIT
   records traces, guards, and side traces. Cases must target each engine's
   actual coverage.
6. **Syntax extensions are mostly front-end rewrites.** `+=`, `||`, `&&`, `??`,
   `?.`, `?:`, short lambdas, and `continue` lower to existing bytecode.
   Benchmarking them for raw speed is usually measuring noise; benchmark the
   lowering, bytecode equality, checksum parity, and JIT coverage. Mark
   semantic divergences before comparing timings.
7. **The syntax spec and `lj` diverge in observable ways.** Confirmed:
   compound assignment evaluates a non-local target twice in `lj` (LuaJIT's
   current backport evaluates it once); `??` and `?:` have different precedence;
   `?.` does not suppress later chain operations; safe calls force one result;
   `const` scope leaks through closures/parameters; bit operators are
   int64/`&63` in `lj` vs 32-bit `bit.*` in LuaJIT; `continue` accepts
   non-final/scope-jumping uses. These are correctness cases first.
8. **There is no single "all platforms" source tier.** Use three tiers:
   `portable51` (common Lua 5.1/LuaJIT/Lua 5.4/lj subset), `lj_native`
   (extensions; only runtimes that pass probes), and `ffi_<runtime>` (separate
   idiomatic implementations). Never hide a semantic mismatch behind a shim.

## 3. Goals and non-goals

### Goals

- A case catalog with one conceptual operation per case and multiple variants.
- Direct comparisons requested by this project:
  - `unpack(t)`, `unpack(t, 1, 2)`, `unpack(t, 2)`, `unpack(t, 2, 3)`,
    explicit indexing, `select`, and Lua 5.4 `table.unpack`.
  - `for i = 1, 1000000 do end` and nearby loop forms.
  - `+=`, `-=`, `*=`, `/=`, `..=`, bitwise compound forms vs long form.
  - `||`/`&&`/`!`/`!=` vs `or`/`and`/`not`/`~=`.
  - `|x| -> 5` vs `function(x) return 5 end` vs a predeclared local function.
  - `continue` vs inverted `if` and `goto`.
  - A dedicated FFI section covering call, marshalling, structs, arrays,
    pointers, memory, 64-bit values, and JIT interactions.
- Deterministic static metrics plus noisy but statistically summarized time.
- JSON-first output, with a static interactive frontend that displays code,
  results, ratios, instruction counts, and history.
- Version comparison: same suite, different runtime versions/builds and
  different `lj` commits.
- A migration that deletes the old coarse suite rather than maintaining two
  benchmark definitions forever.

### Non-goals

- Not a replacement for `just test`; correctness assertions in cases are
  checksums, not a test suite.
- Not a conformance implementation effort. Known `lj` divergences are recorded
  and surfaced; fixing them is separate work.
- Not a CI performance gate on shared GitHub runners. Those runners are too
  noisy. CI validates schema, smoke execution, and deterministic static
  metrics; performance runs on a quiet machine.
- Not a cross-runtime source-compatibility layer. Per-runtime code is allowed
  and must be visible in the site.
- Not a claim that fewer instructions always means faster code. Static counts
  and executed counts are separate metrics.

## 4. Metrics model

Every result carries a `status`; only `ok` rows may be compared.

| Metric | Definition | Source | Cross-platform? |
|---|---|---|---|
| `cpu_ns` | CPU time for one measured run | `os.clock()` inside the VM | Yes; primary for CPU-bound cases |
| `wall_ns` | Monotonic wall time | FFI `clock_gettime` on runtimes with FFI; otherwise not recorded | Secondary |
| `ns_per_unit` | `cpu_ns / units` | Derived | Yes |
| `instructions` | Retired user-mode instructions for the child process | `perf stat -e instructions:u` | Yes, Linux only |
| `instructions_per_unit` | Startup-subtracted instructions / units | Derived | Yes |
| `cycles` | Retired user cycles | `perf stat -e cycles:u` | Yes, Linux only |
| `cpi` | `cycles / instructions` | Derived | Diagnostic |
| `bytecode_ops` | Static bytecode instructions in the compiled case | `lj` compiler; `luac -l`; LuaJIT bytecode tools | Per runtime, not comparable as "speed" |
| `bytecode_bytes` | Static bytecode bytes | Serializer/`luac` | Per runtime |
| `mcode_insns` | Static machine instructions emitted | `lj` emitter counter; LuaJIT `-jdump` when available | Per runtime |
| `mcode_bytes` | Static machine-code bytes | `lj` emitter; LuaJIT `-jdump` | Per runtime |
| `vm_ops` | Executed opcode counts (interpreted + region-attributed) | `LJ_PROFILE_BUILD=1` + `LJ_PROFILE=1` | `lj` diagnostic only |
| `jit_compile_ms` | First-compile cost | JIT stats/profile | Diagnostic |
| `jit_bails` / `jit_aborts` | Guard failures / trace aborts | `lj` profile; LuaJIT `-jv` if available | Per runtime |
| `jit_traces` / `jit_regions` | Compiled units | LuaJIT/`lj` introspection | Per runtime |
| `peak_rss_kb` | Peak resident set | `/usr/bin/time -v`/`-f %M` or `getrusage` | Yes |
| `startup_ms` | Cold process to first result | Process-level timing | Yes |
| `compile_ms` | Parse+compile only | Loader timing | Per runtime |
| `units` | Work units in the measured run | Case metadata | Yes |

Rules:

- **Static `mcode_insns` is not executed instructions.** Label it "emitted
  machine instructions". `perf` is the executed count.
- **Bytecode instructions are not comparable between bytecode formats.** Use
  them to show lowering/code-size changes within a runtime, not "LuaJIT did
  12 ops and lj did 9, so lj is faster".
- **`perf` measures the whole child process.** Subtract a platform-specific
  `noop` baseline measured with the same environment; keep both raw and
  net values.
- **Time ratios require the same `units` definition and `case_version`.** If a
  case changes, history starts a new series.
- **Do not compare ratios across different units** (`call` vs `byte` vs
  `iteration`) without showing the unit.
- **Noise floor:** differences under 2% or with overlapping 95% confidence
  intervals are `noise`, not wins. Instruction counts are expected to be much
  more stable than time; still record variance.

## 5. Measurement protocol

### Per variant

1. Generate a self-contained script containing the case `setup` and one
   `bench(n)` function for the variant. No `require` beyond what the case
   declares.
2. Run it in a fresh process. Default isolation is one process per variant;
   `--isolation=case` is a quick local option and must be recorded.
3. Compile/load first; if loading fails, record `unsupported-syntax` and stop
   that cell only. Never abort the rest of the suite.
4. Calibrate `n` by doubling from `default_n` until one run reaches
   `target_ms` (default 100 ms), capped by `max_n`. Record the final `n`.
   Cross-platform comparisons normalize by `n`; the same `n` is not required.
5. Discard 2-3 warm-up runs. For JIT runtimes, warm-up must be long enough to
   cross the hot threshold and compile the case; record warm-up time and JIT
   events separately.
6. Run `reps` measured runs (default 9), in order. Record every sample, not
   only the median.
7. Capture the checksum from every run. A mismatch within a platform or across
   platforms is `result-mismatch`.
8. Run a separate cold-start measurement in a fresh process: one run with no
   warm-up, including startup and compile; do not mix it into the hot number.
9. If `--perf` is available, run a second fresh process under `perf stat` with
   the same `n` and environment. Record `instructions:u`/`cycles:u`; subtract
   the platform noop baseline.
10. If `--profile` is enabled, run a third fresh process with `LJ_PROFILE=1`
    (and `LJ_PROFILE_BUILD=1` for opcode counts) and capture stderr; this run
    is diagnostic, never timed.

### Correctness and anti-cheating

- Every variant returns a deterministic checksum. Consume values into a sink;
  never rely on an unused return that a JIT may sink or a compiler may fold.
- Use runtime inputs derived from `n` or a fixed seed, not compile-time
  constants, for arithmetic cases. Keep literal-only control variants to expose
  constant folding deliberately.
- No pointer addresses, table identities, or hash iteration order in the
  checksum. Use lengths, byte sums, integer/rounded sums, or explicit tables.
- For floating-point, compare with an explicit tolerance or a formatted
  checksum; do not require bit-identical libm results across platforms.
- For features with intentionally different semantics (Lua 5.4 integers, PRNG,
  bit width, `#` on holes), use a per-platform expected result and mark
  `semantic-mismatch` if the case is meant to compare them.
- Keep allocations reachable when the case measures allocation cost; use a
  separate "unused" variant when measuring boxing/sinking.

### Host control

- Linux x86-64 primary. Pin with `taskset -c` when available; record CPU model,
  governor, kernel, compiler, `perf_event_paranoid`, and whether turbo is on.
- Run platforms interleaved or in a seeded random order per repetition to
  cancel thermal drift. Keep the order in the JSON.
- Do not run a full measurement inside a busy shell, container, or CI runner.
  The suite records a `host_fingerprint` and refuses to mix runs with different
  fingerprints in history.
- macOS: use the same harness; `perf` is absent and `mcode` dumps may be
  unavailable, so those metrics are null. Use `time -l`/`getrusage` for RSS.

## 6. Platform matrix and probes

Initial platform set:

| id | runtime | mode | JIT | FFI | Notes |
|---|---|---|---|---|---|
| `lj-jit` | `vm/target/lj` | default | method/region | custom | Headline `lj` |
| `lj-int` | `vm/target/lj` | `LJ_NOJIT=1` | off | custom | Same binary, interpreter path |
| `luajit-jit` | `luajit` | default | trace | `ffi.cdef` | Version/build recorded |
| `luajit-int` | `luajit` | `-j off` | off | `ffi.cdef` | Interpreter comparison |
| `lua54` | `lua` 5.4 | interpreter | none | none | Common subset + 5.4-only cases |
| `lj-nojit-build` | `vm/target/lj-nojit` | build-time no JIT | off | custom | Optional stage-0 proxy |
| `luajit-backport` | explicit path | default | trace | `ffi.cdef` | Optional; only if provided, never silently substitutes stock |
| `lua51` | `lua5.1` | interpreter | none | none | Optional legacy baseline |

At startup, each platform runs a probe script and records:

- `_VERSION`, runtime version string, `jit.version`/`jit.version_num` if any,
  git commit and binary SHA-256.
- `load`/`loadstring`, `setfenv`, `_G`, `collectgarbage`, `coroutine`,
  `debug`, `utf8`, `package.loadlib`.
- Syntax probes compiled with `load` (each in a separate string, so one parse
  failure cannot hide later probes):
  - `//`, `//=`, `& | ~ << >> ~>>`, compound forms, `|| && ! !=`, `??`,
    `?.` (dot/index/call/method), `?:`, `continue`, `const`, short lambdas
    (`|| ->`, `|x| ->`, `|...| ->`, bare `x ->`), type annotations, decorators,
    record constructors, named varargs, `goto`.
- FFI probes: `ffi.lib`, `ffi.fn`, `ffi.struct`, `ffi.cast`, `ffi.array`,
  `ffi.sizeof`, `ffi.copy`, `ffi.fill`, `ffi.string`, `ffi.gc`, `ffi.addr`,
  `ffi.cdef`, `ffi.new`, `ffi.typeof`, `ffi.load`, `ffi.C`, `ffi.errno`,
  `ffi.offsetof`, `ffi.alignof`, `ffi.metatype`.
- JIT probes: `jit.compile`, `jit.status`, `jit.on/off`, `jit.util`,
  `jit.attach`, `jit.flush`, `jit.opt`; `LJ_PROFILE` behavior is recorded as
  a build capability, not inferred.
- `table.pack/unpack/move`, `string.pack/unpack`, `math.type`,
  `math.maxinteger`, `os.clock`, `io.write`, `os.date`, `io.popen`.

Case requirements are predicates over these probes, not hardcoded platform
names. Example: `requires = { ffi = "custom" }`, `requires = { syntax =
"compound" }`, `requires = { library = "coroutine" }`.

Current observed matrix (2026-10-26, this workstation; useful for initial
expectations, not a substitute for probes):

| Feature | `lj` | LuaJIT 2.1 build here | Lua 5.4.8 |
|---|---|---|---|
| numeric type | binary64 only | binary64 only | int64 + double |
| `//` / `//=` | yes (floor of doubles) | no | yes |
| `& \| ~ << >> ~>>` | yes, int64 -> double | yes, 32-bit `bit.*` semantics | yes, int64 |
| compound ops | yes | yes | no |
| `\|\|`/`&&`/`!`/`!=` | yes | yes | no |
| `??` / `?.` / `?:` | yes, partial | yes | no |
| `continue` | yes | yes | no |
| `const` | compile-time only | no in this build | `<const>` only |
| short lambdas | `\|\| ->`, `\|x\| ->` | yes | no |
| coroutine / debug / utf8 | no / no / no | yes / yes / no | yes / yes / yes |
| `collectgarbage` / `_G` | no / no | yes / yes | yes / yes |
| FFI | `ffi.lib`/`ffi.fn`/`ffi.struct` | `ffi.cdef`/`ffi.new`/`ffi.C` | none |
| `string.pack` / `table.move` | no / no | no / yes | yes / yes |
| JIT | method/region | trace | none |

Do not encode this table as a constant. The probe output is the source of
truth and is published in every run's metadata.

## 7. Case format and repository layout

### Layout

```text
benchmarks/
  lde.json
  README.md
  schema/
    catalog.schema.json
    run.schema.json
  src/
    init.lua                 # CLI, no benchmark logic
    config.lua               # defaults, paths, platform table
    probes.lua               # runtime capability probes
    catalog.lua              # discover/validate cases
    template.lua             # setup + bench(n) script generation
    runner.lua               # spawn, calibrate, warmup, measure
    perf.lua                 # perf stat wrapper/parser
    static.lua               # bytecode/mcode/code-size extraction
    stats.lua                # median/MAD/CI/ratios
    json.lua                 # deterministic JSON encode/decode-lite
    report.lua               # terminal table
    cases/
      vars/
      arith/
      loops/
      calls/
      closures/
      tables/
      strings/
      metatables/
      errors/
      startup/
      gc/
      jit/
      ffi/
      syntax/
      lua54/
    workloads/               # real-world, integration-level, separate tags
  web/                       # static site + generated data
    index.html
    app.js
    style.css
    data/                    # generated: cases.json, runs/, index.json, latest.json
  native/
    bench_ffi.c              # shared native fixture for FFI cases
  results/                   # local raw runs (gitignored); summaries archived
  tools/
    gen-catalog.lua
    validate.lua
    serve.lua
```

The old `benchmarks/src/benchmarks/*.lua`, `defs.lua`, `harness.lua`, and
`platforms.lua` are removed at cutover. `benchmarks/target/` remains generated.

### Case contract

A case is a Lua file returning a table. The runner evaluates metadata under the
host (`lde`/LuaJIT) and executes the generated body under each target.

```lua
return {
  id = "tables/unpack-range",       -- stable, never reused
  version = 1,                      -- bump when semantics/body change
  group = "tables",
  tags = { "core", "interpreter", "jit", "stdlib" },
  title = "unpack with explicit ranges",
  question = "What does a bounded unpack cost versus explicit indexing?",
  use_case = "JSON/array code that returns a known prefix of a tuple.",
  source_tier = "portable51",
  unit = "call",
  default_n = 200000,
  target_ms = 100,
  requires = { library = "unpack" },

  setup = [[
    local t = { 10, 20, 30, 40 }
    local unpack = unpack or table.unpack
  ]],

  variants = {
    {
      id = "all",
      label = "unpack(t)",
      code = [[
        local a, b, c, d = unpack(t)
        return a + b + c + d
      ]],
    },
    {
      id = "range-1-2",
      label = "unpack(t, 1, 2)",
      code = [[
        local a, b = unpack(t, 1, 2)
        return a + b
      ]],
    },
    {
      id = "range-2",
      label = "unpack(t, 2)",
      code = [[
        local a, b, c = unpack(t, 2)
        return a + b + c
      ]],
    },
    {
      id = "explicit",
      label = "t[1], t[2]",
      code = [[
        local a, b = t[1], t[2]
        return a + b
      ]],
    },
  },
}
```

Rules:

- `id` is immutable. A semantic change bumps `version`; the site never joins
  different versions into one history line.
- `code` is the exact measured body, displayed on the site. `setup` runs once
  per process and is displayed separately. Do not hide measured work in setup.
- The body returns one checksum value. The runner wraps it as
  `local function bench(n) <code> end`; `n` is in scope.
- If a variant mutates setup state, provide `reset = [[...]]`; the runner calls
  it before each run and never times it. Prefer self-contained bodies.
- If variants need different setup, put `setup` on the variant; it overrides
  the case setup.
- `platforms` overrides are explicit and visible:

```lua
platforms = {
  lua54 = {
    setup = [[ local unpack = table.unpack ]],
  },
  luajit = {
    code = [[ ... ]],
  },
}
```

- `requires` is a predicate table, not a platform list. The probe layer resolves
  it. A failed requirement is `unsupported-feature`, not an error.
- `expect` can be `"equal"` (default), a per-platform string/number, or
  `{ tolerance = 1e-9 }`. Use per-platform expectations only for genuine
  semantic differences; otherwise a mismatch is a bug.
- `known_divergence` may name a spec issue and expected behavior. It does not
  suppress the row; it labels it.
- `metrics` opts out of expensive dimensions, e.g. `{ perf = false }` for
  cases too short to measure reliably.
- `unit` must be one of `iteration`, `call`, `op`, `value`, `byte`, `object`.
  `units_per_n` (default 1) converts `n` to normalized units.

### Catalog generation

`tools/gen-catalog.lua` scans `src/cases/**/*.lua`, loads only the metadata
table, validates IDs and variants, and writes `web/data/cases.json`. The same
catalog is included in every run so the site can show code even if a case
crashed. `validate.lua` checks:

- unique IDs and group/tag spelling;
- at least one variant, unique variant IDs;
- `unit`/`default_n`/`target_ms` sane;
- `platforms` overrides use known platform IDs;
- every `requires` key is a known probe;
- no case body references a library it did not declare (best-effort static
  scan; runtime status is authoritative).

## 8. Benchmark taxonomy

The initial target is 100-130 cases, 350-500 variants. This is intentionally
more than the reference site's 20 cases; fine granularity is the point. Start
with the core and FFI groups, then add JIT/JIT-ablation and real-world
workloads.

Every row below is a case; the "variants" column lists the first slice, not a
hard limit. "Expected" is a hypothesis to test, not an acceptance criterion.

### 8.0 Comparison axes

| Axis | `lj` vs LuaJIT (direct) | Lua 5.4 baseline | Case groups |
|---|---|---|---|
| JIT architecture | method/region vs trace; region refusals vs NYI/guards | no JIT | `jit/*`, `loops/*`, `calls/*` |
| FFI | custom `ffi.lib` API vs `ffi.cdef` API; inline coverage and marshalling | no FFI | `ffi/*` |
| New syntax | both expose a build-dependent subset; `lj` adds `//`; semantics diverge | expanded-only for most forms | `syntax/*` |
| Numeric model | both binary64, but bit/int behavior differs | int64 + double | `arith/*`, `lua54/integer` |
| Strings/tables | Lua-implemented `lj` stdlib vs LuaJIT C runtime/fast paths | 5.4 intern/GC/table rules | `strings/*`, `tables/*` |
| Stdlib/compat | `lj` lacks coroutine/debug/utf8/`collectgarbage` | 5.4 has them | `lua54/*`, `coroutines/*` |
| Startup/code size | embedded images and region/mcode size vs LuaJIT traces/code cache | interpreter/`luac` | `startup/*`, `jit/code-size` |
| Memory/GC | arena mark-sweep, no `collectgarbage` knob vs LuaJIT incremental GC | incremental/generational | `gc/*`, `ffi/gc` |
| Real-world fit | native bindings, games, numeric, request handling | modern Lua features | `workloads/*` |

Cases may carry comparison tags (`lj-vs-luajit`, `lj-vs-lua54`,
`lj-vs-lj-int`) so the site can build those views without hardcoded group
lists.

### 8.1 Variables, dispatch, and constants

| Case | Variants | Isolates | Expected / use case |
|---|---|---|---|
| `vars/local-read` | local read, local copy, upvalue read, global read, table field, metatable field | register vs upvalue vs global vs table dispatch | Locals/upvalues ahead; guides hot-loop code in OpenResty/LÖVE |
| `vars/local-write` | local, upvalue, global, field, indexed field | store paths | Upvalue cache / field IC coverage |
| `vars/global-function-call` | `f()`, `local g=f; g()`, `t.f()`, `t:f()` | global lookup + call fusion | LuaJIT docs warn against over-localizing; test |
| `vars/constants` | literal, local constant, upvalue constant, `const` if available | constant folding/load | `lj` const folding; LuaJIT `-O-fold` |
| `vars/multiple-assign` | `a,b=b,a`, `a,b=1,2`, `local a,b=...` | register moves/parallel assignment | OO/game state swaps |
| `vars/vararg` | `select("#",...)`, pack, fixed `...` use, pass-through | vararg frame handling | Neovim/API wrappers, LuaJIT NYI edges |

### 8.2 Arithmetic, comparisons, and numeric model

| Case | Variants | Isolates | Expected / use case |
|---|---|---|---|
| `arith/add` | `a+b`, `a+1`, `1+a`, `a+=1`, constant | double add, constant forms, compound lowering | Numeric kernels |
| `arith/mul-div` | `a*b`, `a/b`, `a*2`, `a/2`, `a//b` | multiply/divide/floor-divide | Physics, scaling; `//` platform-gated |
| `arith/mod-pow` | `a%b`, `math.fmod`, `a^2`, `a*a`, `math.pow` | libm call vs operator; `%` sign | Hashing, wrapping |
| `arith/unm-not` | `-a`, `not a`, `a == nil`, `a ~= nil` | unary/compare lowering | Guards, defaults |
| `arith/compare` | `a<b`, `a<=b`, `a==b`, `a~=b`, integer vs float operands | compare/branch fusion | Loops, sorting |
| `arith/coercion` | number+string, string->number, `tonumber` | coercion fast paths | Config/JSON parsing |
| `arith/int-edges` | `2^31`, `2^53`, `2^63`, overflow/wrap, negative div/mod | numeric model boundaries | IDs, hashing, money; Lua 5.4-only exactness |
| `arith/bit-ops` | `a&b`, `a\|b`, `a~b`, `a<<k`, `a>>k`, `a~>>k`, 32-bit vs 64-bit | operator semantics and codegen | Bit flags, CRC, hashing |
| `arith/bit-lib` | `bit.band` etc. vs operators, safe values <2^31 | library call vs opcode | LuaJIT 2.1 code |
| `arith/bit-edge` | shifts 31/32/63/64, high bit, negative | masking/sign behavior | Conformance; not a speed win |
| `arith/math` | `abs`, `floor`, `ceil`, `sqrt`, `sin`, `cos`, `exp`, `log` | native math call path | LÖVE/Torch |

### 8.3 Loops

| Case | Variants | Isolates | Expected / use case |
|---|---|---|---|
| `loops/numeric-empty` | `for i=1,n do end`, `for i=1,n,1`, `for i=n,1,-1`, while, repeat | loop dispatch/control only; exact `n=1,000,000` requested | JIT loop region/trace; interpreter floor |
| `loops/numeric-body` | `s=s+i`, `s=s+(i*3)%7`, `s=s+i*i`, `if i%2==0 then s=s+i end` | arithmetic + branch in loop | Kernels, game update |
| `loops/numeric-step` | step 1/2/negative/float; `for i=1.0,n` | numeric-for type/step paths | DSP, grids |
| `loops/while` | empty, counter, condition-heavy, `break` | while/back-edge | State machines |
| `loops/repeat` | empty, counter, `until` condition | repeat/back-edge | Parsers |
| `loops/generic-ipairs` | `ipairs(t)`, numeric for, cached `#t`, `next` loop | generic-for cost vs numeric | Arrays; `lj` JIT refuses generic-for |
| `loops/generic-pairs` | `pairs(t)`, `next`, `__pairs` (gated) | hash iteration; metamethod | JSON/table processing |
| `loops/continue` | inverted `if`, `continue`, `goto label`; numeric/while/repeat/generic | control-flow lowering | Filtering; syntax group cross-ref |
| `loops/nested` | 2/3 levels, inner invariant, inner call | region nesting/loop optimizer | Matrix, image |
| `loops/break` | break first/early/late, nested break | branch/exit handling | Search |
| `loops/length` | `for i=1,#t`, cached `n`, `t.n`, `a[0]` | length lookup/hoisting | Arrays |

The empty-loop case is intentionally degenerate: a runtime may eliminate a
loop whose body has no observable effect. Report that as a result (and as a
`jit`/DCE finding), and keep a `sink` variant that accumulates `i` so loop
control is measured even when the empty form collapses. The requested exact
form `for i = 1, 1000000 do end` is the `n = 1000000` variant, not a
replacement for the sink variant.

### 8.4 Calls, returns, and closures

| Case | Variants | Isolates | Expected / use case |
|---|---|---|---|
| `calls/arity` | Lua->Lua 0,1,2,4,6 args; fixed vs vararg | call frame/argument copy | Methods, callbacks |
| `calls/results` | 0,1,2,multiple returns; discard/pack/select | return path | API adapters |
| `calls/tail` | tail call, non-tail recursion, `return f()` | tail-call path | State machines |
| `calls/recursion` | fib(24/28), mutual recursion, accumulator | call-heavy recursion | Classic LuaJIT benchmark |
| `calls/method` | `o:m()`, `o.m(o)`, `SELF`, colon on metatable | self/method dispatch | OO/game entities |
| `calls/indirect` | local, upvalue, global, table field, metatable field | call-site resolution/IC | Plugin dispatch |
| `calls/polymorphic` | 1 callee, 2 alternating, 4, megamorphic table | monomorphic vs polymorphic | Visitor/event systems |
| `calls/pcall` | successful pcall/xpcall, error, loop | protected-call overhead | Boundaries |
| `calls/__call` | table/function object, `__call` metamethod | metamethod call | Proxies |
| `closures/create` | per-iteration closure, cached closure, 1/2/4 upvalues | allocation/upvalue boxing | Callbacks, iterators |
| `closures/upvalue` | read, write, shared, per-closure, captured loop var | upvalue get/set | Stateful closures |

### 8.5 Tables

| Case | Variants | Isolates | Expected / use case |
|---|---|---|---|
| `tables/array-fill` | `{}` append, `table.new`/preallocated, literal, known size | growth/rehash | Arrays, buffers |
| `tables/array-read` | sequential, strided, reverse, random fixed permutation | cache/index path | Kernels |
| `tables/hash-string` | insert/lookup/delete, unique vs repeated keys | string hash/interning | JSON/maps |
| `tables/hash-int` | dense, sparse, 2^31/2^53 keys, float/int keys | numeric keys | IDs |
| `tables/mixed` | array+hash, holes, rehash, delete/reinsert | table shape transitions | Objects |
| `tables/length` | `#t` dense/holey/sparse, cached length | border algorithm | Arrays; Lua 5.4 differs |
| `tables/next-pairs` | `next`, `pairs`, `ipairs`, `__pairs` | iteration | Serialization |
| `tables/raw` | `t[k]` vs `rawget`, `t[k]=v` vs `rawset` | metamethod bypass | Proxies |
| `tables/unpack` | `unpack(t)`, `unpack(t,1,2)`, `unpack(t,2)`, `unpack(t,2,3)`, `unpack(t,0,1)`, explicit, `select`, `table.unpack` (5.4) | pack/unpack range/arity | Requested case; tuple APIs |
| `tables/unpack-min` | `math.min(unpack(t))`, `min(t[1],t[2])`, `min(unpack(t,1,4))` | tuple expansion vs direct | Vararg calls |
| `tables/insert-remove` | `t[#t+1]=v`, `table.insert`, `table.remove` last/first | append/shift | Queues |
| `tables/concat` | `table.concat` 10/1k/1M elements, separator | native concat | Serialization |
| `tables/sort` | `table.sort` numbers/strings, comparator closure, pre-sorted/reverse/random | sort algorithm/comparator calls | Data processing |
| `tables/move` | `table.move` overlapping/non-overlap (5.4/LuaJIT build) | copy loop | Buffers |
| `tables/metatable-index` | depth 1/2/4, table `__index`, function `__index` | property lookup | OO/inheritance |
| `tables/metatable-newindex` | table/function `__newindex`, raw write | write barrier/proxy | Validation |
| `tables/metatable-arith` | `__add`, `__sub`, `__mul`, `__concat`, `__eq`, `__lt` | metamethod dispatch | Vector/matrix types |
| `tables/weak` | weak keys/values, ephemeron (Lua 5.4/LuaJIT build) | GC/weak tables | Caches; LJ lacks `collectgarbage` |

### 8.6 Strings and patterns

| Case | Variants | Isolates | Expected / use case |
|---|---|---|---|
| `strings/concat` | 2, 10, 100 pieces; `..` chain; loop; `table.concat`; `string.format` | concat/interning vs builder | JSON/HTML/logs |
| `strings/interning` | equal short/long literals, dynamic equal, unique, table keys | interning/hash/equality | JSON/config |
| `strings/length-empty` | `#s == 0`, `s == ""`, `s:byte()==nil` | length/compare | Parsing |
| `strings/byte-char` | `string.byte` loop, `string.char`, `sub(i,i)` | per-byte access | Binary/image |
| `strings/sub` | prefix/suffix/middle, 1-byte, large | substring allocation | Tokenizers |
| `strings/find` | plain vs pattern, prefix, repeated, `string.find` with init/plain | search fast path | Routers/logs |
| `strings/match` | simple capture, alternation, anchors, repeated | pattern engine | Parsing |
| `strings/gmatch` | words/chars/patterns, iterator overhead | iterator allocation | Log parsing |
| `strings/gsub` | string/table/function replacement, count limit | substitution | Templating |
| `strings/format` | `%d`, `%f`, `%s`, mixed, width/precision | format path | Output |
| `strings/tostring-number` | `tostring`, `tonumber`, hex/binary | conversion | Config/JSON |
| `strings/compare` | equality, `<`, long common prefix, 40-byte boundary | interning/memcmp | Maps |
| `strings/split` | `gmatch`, `find` loop, FFI `u8*` (LJ/LuaJIT), table | tokenizer design | Access logs |

### 8.7 Objects, metatables, errors, and coroutines

| Case | Variants | Isolates | Expected / use case |
|---|---|---|---|
| `metatables/new` | `{}`, `setmetatable`, class `new`, pooled object | allocation + metatable | OO/games |
| `metatables/inherit` | depth 1/2/4, override, `super` pattern | lookup chain | UI/entities |
| `errors/pcall` | success, error string/table, nested pcall, loop | protected call cost | Boundaries |
| `errors/error` | `error` level 0/1/2, `assert`, custom object | throw path | Validation |
| `coroutines/create` | create/resume/yield, generator, producer/consumer, close (5.4) | coroutine stack | Neovim/OpenResty; `lj` unsupported |

### 8.8 Startup, compile, GC, and allocation

| Case | Variants | Isolates | Expected / use case |
|---|---|---|---|
| `startup/empty` | empty script, one print, require stdlib | process startup | CLI/serverless |
| `startup/load-source` | 1k/10k/100k-line source, parse+compile | compiler throughput | Build tools |
| `startup/load-bytecode` | `.ljbc`/LuaJIT bytecode vs source | load path | Embedded |
| `startup/jit-bundle` | `LJ_EMBED_RAW` variants (`stdlib,compiler,jit`, none) | bundle inflate/read | CLI cold start |
| `gc/table-churn` | short-lived tables per iteration, pooled | allocator/GC | Parsers/games |
| `gc/closure-churn` | closures per iteration, cached | upvalue/alloc | Callbacks |
| `gc/string-churn` | unique short/long strings | intern table/GC | Logs |
| `gc/large-array` | 1k/100k/1M array, fill/read | array growth/RSS | Data processing |
| `gc/finalizers` | `ffi.gc` cdata, many, rearm (LJ/LuaJIT) | finalizer queue | Native resources; no `__gc` in LJ |

### 8.9 JIT behavior (LuaJIT vs lj direct)

| Case | Variants | Isolates | Expected / use case |
|---|---|---|---|
| `jit/threshold` | same loop with `n` around 1, 50, 56, 100, 1e3, 1e6; `LJ_JIT_HOT` sweep | cold vs hot, compile cost | Short request handlers |
| `jit/loop-simple` | numeric for with 1/2/4 arithmetic ops, sink consumed | region/trace quality | Kernels |
| `jit/loop-branch` | one branch, branch inside/outside, predictable/unpredictable | guards/side exits | Filtering |
| `jit/loop-exit` | break early, return inside loop, jump out | region refusal/bail | Search |
| `jit/nested-loop` | 2/3 levels, inner invariant | loop optimizer/nesting | Matrix |
| `jit/function-compile` | hot function call, recursion, method | whole-function vs trace | Call-heavy code |
| `jit/generic-for` | `ipairs`/`pairs`/`next` | LuaJIT NYI vs lj refusal | JSON/table loops |
| `jit/vararg` | fixed/dynamic vararg, pack, `...` | trace/region coverage | API wrappers |
| `jit/closure` | closure creation/call inside loop | region refusal vs trace | Callbacks |
| `jit/table-shape` | stable, add field, change field type, rehash | shape guards | Objects/config |
| `jit/monomorphic` | one table shape/callee | fast path | OO |
| `jit/polymorphic` | 2/4 alternating shapes/callees | guards/IC | Visitor |
| `jit/megamorphic` | many shapes/callees | fallback cost | Generic code |
| `jit/ffi-call` | hot FFI call loop, consumed result | inline FFI path | Native bindings |
| `jit/ffi-fallback` | unresolved callee, >8 args, >1 result, wrong type periodically | fallback/guard | API limits |
| `jit/bail` | periodic type change, shape change, guard failure | bail/blacklist | Robustness |
| `jit/on-off` | `jit.on/off`, per-function off | compiled vs interpreted | Ablation |
| `jit/code-size` | static `mcode_bytes`/`mcode_insns` per case | code quality | Code cache |
| `jit/lua-inline` | `Point.new`/`Point:add` shape, constructor, method | LJ Lua inlining/devirt | OO/games |

### 8.10 FFI (dedicated, highest-priority discriminator)

The FFI section gets its own native fixture so both runtimes call identical C
code:

`benchmarks/native/bench_ffi.c`, built into `benchmarks/target/bench_ffi.so`
with `cc -O2 -fPIC -shared`:

```c
int32_t  bf_add_i32(int32_t a, int32_t b);
uint64_t bf_add_u64(uint64_t a, uint64_t b);
double   bf_add_f64(double a, double b);
void     bf_noop(void);
int32_t  bf_sum_i32(const int32_t *p, size_t n);
double   bf_dot_f64(const double *a, const double *b, size_t n);
size_t   bf_strlen(const char *s);
void    *bf_memcpy(void *dst, const void *src, size_t n);
int32_t  bf_pair_sum_ptr(const struct bf_pair *p);
double   bf_pair_dot_ptr(const struct bf_pair *a, const struct bf_pair *b);
/* LuaJIT-only by-value/callback symbols; lj marks unsupported. */
int32_t  bf_pair_sum_val(struct bf_pair p);
int32_t  bf_apply(int32_t (*fn)(int32_t), int32_t x);
```

`lj` binds with `ffi.lib("bench_ffi", { ... })` and `ffi.fn`; LuaJIT binds with
`ffi.cdef`/`ffi.load`. Both use the same `.so`. Lua 5.4 has no FFI and is
`unsupported-feature` for this group, with a pure-Lua/table baseline where
meaningful.

| Case | Variants | Isolates | Notes |
|---|---|---|---|
| `ffi/bind` | bind once, bind per run, `lib:bind` vs predeclared, cache function | binding/signature parse | Setup must be hoisted; separate cold case |
| `ffi/call-i32` | 1/2/3/6 int args, consumed vs unused | argument marshalling, return boxing | SysV 6-int cap |
| `ffi/call-f64` | 1/2/4/8 double args, mixed int/double | FP register marshalling | SysV 8-FP cap |
| `ffi/call-return` | void, i32, u64, f64, bool, ptr, str | return class conversion | i64/u64 lossy in `lj` >2^53 |
| `ffi/call-arity` | 0..8 args via fixture | marshal scaling/caps | 7-8 int only on non-SysV |
| `ffi/call-local` | `lib.f(x)`, `local f=lib.f; f(x)`, field lookup each time | devirtualization/guard | LuaJIT docs: cache namespace |
| `ffi/call-poly` | one callee, alternate two, wrong type every 64th call | inline guard/fallback | JIT interaction |
| `ffi/struct-create` | ctor per iteration, reused, zero vs init, size 8/16/64/512/4096 | cdata allocation/zeroing | GC/RSS |
| `ffi/struct-field` | read/write scalar, pointer field, nested struct, 2/8/16/64 fields | field scan/offset | `lj` linear field scan; LuaJIT constant offset |
| `ffi/struct-nested` | nested read, nested write, copy semantics | copy vs reference | `lj` nested reads copy |
| `ffi/struct-arg` | pointer arg vs by-value (LuaJIT only) | aggregate ABI/decay | `lj` struct args decay to ptr |
| `ffi/array` | `ffi.new("T[?]")` vs `malloc`+cast vs `ffi.array`; 16/4k/1M | allocation/bounds check | `lj` wrapper is a table/metamethod |
| `ffi/index-read` | u8, i32, f64 pointer; wrapper; table; 0/1/2 indices | index path/JIT fast path | `lj` JIT only specializes `u8*` GETTAB |
| `ffi/index-write` | u8, i32, pointer, wrapper, table | store path | No JIT cdata write fast path found in `lj` |
| `ffi/pointer-arith` | `p+i`, `p[i]`, `q=q+1`, cast round-trip | cdata allocation/scale | `lj` allocates cdata per op |
| `ffi/ctype-cost` | `ffi.ptr(T)` hoisted vs in loop; `ffi.cast` per iteration | ctype allocation | `lj` allocates fresh ctype |
| `ffi/memory` | `ffi.copy`/`ffi.fill`/`memcpy`/`memset`; 8/64/4096/1M | intrinsic vs C call | Source/dest pointer variants |
| `ffi/string` | `ffi.string(p,n)`, `ffi.string(p)`, `ffi.cast("char*",s)`, `tostring` | copy/strlen/interning | NUL safety |
| `ffi/64bit` | cast/round-trip u64, add, compare, `tonumber`; values 2^31/2^53/2^63 | exactness/lossiness | Conformance + speed; not a fair win |
| `ffi/gc` | cdata kept, dropped, `ffi.gc` armed/disarmed, many allocations | finalizer queue/RSS | No `collectgarbage` in `lj` |
| `ffi/callback` | callback vs pull loop, many callbacks | C->Lua transition | LuaJIT only; documented slow |
| `ffi/vararg` | 0/1/2 extra args, `%d`/`%.2f` | vararg ABI | LuaJIT only; `lj` rejects |
| `ffi/real-memcpy` | 64 B / 4 KiB / 1 MiB copy loop | bulk memory throughput | Parsers, codecs |
| `ffi/real-dot` | dot product over 1k/1M doubles | numeric + memory | Torch/image |
| `ffi/real-strlen` | many short/long strings | C call + string conversion | Logs/parsing |

FFI rules:

- Never compare `ffi.new("T[?]")` to `ffi.array` as if they were the same
  operation; label the latter "bounds-checked wrapper".
- Use the same fixture and data sizes. For `lj`, avoid values above 2^53 except
  in the explicit 64-bit fidelity cases.
- Hoist `ffi.ptr(T)` and binding setup; measure cold binding separately.
- For JIT-on/off, run `lj-jit` vs `lj-int` and `luajit-jit` vs `luajit-int`.
- If a signature is unsupported, record `unsupported-feature`; do not silently
  pass through a different type.

### 8.11 Syntax extensions and conformance

These cases are primarily `static/bytecode` and `conformance`; timing is only
reported when both sides pass checksum and semantics.

| Case | New form | Equivalent | Expected status / metric |
|---|---|---|---|
| `syntax/compound-local` | `x += i` | `x = x + i` | Byte-identical or near; likely noise |
| `syntax/compound-upvalue` | `u += i` in closure | `u = u + i` | Value parity; upvalue store |
| `syntax/compound-field` | `t.k.v += i` | `local q=t.k; q.v=q.v+i` | `lj` evaluates base twice -> conformance case |
| `syntax/compound-index` | `t[f()] += 1` | `local k=f(); t[k]=t[k]+1` | Evaluation count; `lj` currently 2 calls, spec 1 |
| `syntax/compound-multi` | `a,b += 1` | syntax error per spec | `lj` accepts -> `semantic-mismatch` |
| `syntax/customary` | `a && b \|\| !c`, `a != b` | `a and b or not c`, `a ~= b` | Byte-identical; truth-table checks |
| `syntax/shortfunc` | `map(t, \|x\| -> x*2)` | `map(t, function(x) return x*2 end)` | Byte-identical; closure cost |
| `syntax/shortfunc0` | `\|\| -> i` | `function() return i end` | Byte-identical |
| `syntax/lambda-block` | `\|x\| -> do return x+1 end` | function body | Value parity |
| `syntax/continue-for` | `if skip(i) then continue end work(i)` | inverted `if not skip(i) then work(i) end`; `goto` | Value parity; bytecode difference |
| `syntax/continue-while` | same in while | inverted if / goto | Value parity |
| `syntax/continue-repeat` | same in repeat | inverted if / goto | Value parity; scope error case |
| `syntax/continue-generic` | same in generic for | inverted if / goto | `lj` supports; JIT may refuse |
| `syntax/const` | `const K=7; s+=K` | `local K=7; s+=K` | Folding/`ADDK`; scope conformance |
| `syntax/coalesce` | `v = a ?? d` | `if a ~= nil then v=a else v=d end` | Parenthesize; precedence conformance |
| `syntax/safenav` | `v = a?.b?.c` | nested `if a~=nil ...` | Nil only; chain suppression conformance |
| `syntax/safecall` | `v = f?.(i)` | `if f then v=f(i) end` | Single result; multiple-return conformance |
| `syntax/ternary` | `v = c ? a : b` | `if c then v=a else v=b end` | Precedence conformance |
| `syntax/floordiv` | `q = a // b` | `q = math.floor(a/b)` | Nonzero floats; Lua 5.4 integer semantics separate |
| `syntax/bit` | `x = (x ~ (x >> 3)) & M` | `bit.band(bit.bxor(x, bit.rshift(x,3)), M)` | Safe <2^31 values only; separate edge cases |
| `syntax/annotations` | `local x: number = 1` | `local x = 1` | Parse-only; byte-identical |
| `syntax/decorator` | `@memoize function f` | `local f = memoize(function ... end)` | Byte-identical; `lj`-only |
| `syntax/record` | `Point {x=1,y=2}` | table constructor at call | `NEWREC` vs table; `lj`-only |

Rules:

- Compile each side with `load`/`loadstring` on each platform; parse failure is
  `unsupported-syntax`.
- Compare disassembly hashes for "byte-identical" claims. If not identical,
  report the instruction diff, not a time ratio.
- For `compound-field`/`compound-index`, run the side-effecting conformance
  case first. A speed comparison is meaningless while evaluation count differs.
- Keep separate platform code for Lua 5.4 (expanded only), LuaJIT backport, and
  `lj`. The site shows a support matrix: `native`, `expanded-only`,
  `semantic-mismatch`, `unsupported`.
- Never compute `native/expanded` when either side is unsupported or
  mismatched.

### 8.12 Lua 5.4-only and semantic-gap cases

These are not "LuaJIT vs lj" speed cases unless a common implementation exists.
They show what the engines cannot express and where a shim would change the
question.

| Case | Variants | Why |
|---|---|---|
| `lua54/integer` | int/float arithmetic, `//`, `%`, overflow, 2^63 edges | Only Lua 5.4 has an integer subtype |
| `lua54/bitwise64` | 64-bit masks/shifts, negative, high bit | LuaJIT 2.1 operators are 32-bit; `lj` int64->double lossy |
| `lua54/utf8` | decode/iterate/encode, invalid bytes | `lj`/LuaJIT build here lack `utf8` |
| `lua54/pack` | `string.pack/unpack` fixed/varint-like formats | `lj` lacks; LuaJIT lacks; Lua 5.4 only |
| `lua54/close` | `<close>`, `<const>`, error unwinding | Lua 5.4 only |
| `lua54/coroutine-close` | create/resume/yield/close | `lj` has no coroutines |
| `lua54/generational-gc` | churn under incremental/generational | Lua 5.4 only; LuaJIT/`lj` no mode |
| `lua54/table-move` | overlapping/non-overlap | LuaJIT build here has `table.move`; `lj` lacks |
| `lua54/pairs-len` | `__pairs`, table `__len` | LuaJIT default may bypass; `lj` has partial |

For these, expected results are platform-specific. Do not use them in the
"all platforms agreed" check.

### 8.13 Real-world workloads (separate tag, not the core)

These are integration sanity checks and prioritization aids. They are 100-300
lines, deterministic, and print a checksum. Keep them out of the fine-grained
headline table; show them in a separate tab.

| Workload | Dominant operations | Predictive cases | Why it matters |
|---|---|---|---|
| `workloads/ffi-particle` | SoA double arrays, FFI calls, numeric loop | `ffi/*`, `loops/numeric-body` | Torch/image/native bindings |
| `workloads/http-router-json` | string parse, table lookup, methods, JSON encode | `strings/*`, `tables/*`, `methods` | OpenResty/Kong |
| `workloads/love-particles` | object tables, methods, per-frame churn | `metatables/*`, `gc/table-churn` | LÖVE games |
| `workloads/image-blur` | nested loops, byte access, output buffer | `loops/nested`, `strings/byte-char`, `ffi/array` | Image processing |
| `workloads/jacobi` | numeric loops, flat arrays, doubles | `loops/numeric-body`, `ffi/real-dot` | Scientific |
| `workloads/access-log` | patterns, `gmatch`, hash counts, sort | `strings/*`, `tables/sort` | Logs/observability |
| `workloads/lsp-edit` | line tables, string edits, closures | `strings/sub`, `tables/insert-remove` | Neovim |
| `workloads/sensor-rules` | ring buffers, preallocated tables, strings | `loops/*`, `gc/*` | Embedded/interpreter-only |
| `workloads/redis-ratelimit` | hash/string keys, counters, table shim | `tables/hash-*`, `calls/*` | Redis scripting |
| `workloads/corpus-scan` | startup, lex/parse, strings, tables | `startup/*`, `strings/*` | CLI tools |

Run these only when `--workloads` is requested; they are slower and less
diagnostic. Report them as workloads, never as a single aggregate score.

## 9. Harness design

### Runner flow

```text
discover cases
  -> probe platforms (cached in run metadata)
  -> generate catalog
  -> for each case/variant/platform:
       requirement check -> unsupported status (skip)
       generate script (setup + bench(n))
       cold run (fresh process)
       calibrate n
       warmup
       measured reps
       checksum validation
       optional perf run
       optional profile run
       static metrics (cache per case/variant/platform)
  -> summarize
  -> write run.json + catalog + environment
  -> update index/latest
```

### Process command

Each child gets only environment variables and a script path. Do not pass
configuration as script arguments: LuaJIT drops the script name, Lua 5.4 keeps
it, and `lj` passes no arguments to the chunk (the current harness documents
this). Use `BENCH_*` environment variables.

The child protocol is one `key<TAB>value` line per record, so any Lua can parse
it without JSON:

```text
platform<TAB>lj-jit
bench<TAB>tables/unpack-range/all
n<TAB>200000
run<TAB>0.123456
warmup<TAB>0.456789
result<TAB>100
error<TAB>...
```

The runner parses and converts to JSON. Keep the protocol stable; add fields
with optional keys.

### Static metrics extraction

`lj`:

- Bytecode: use `src/compiler` through a host-side tool or the existing
  `dis` path; count `Proto.opCount` recursively and serialize the listing.
  The compiler's `Proto` exposes `opCount`; `disasm` prints nested protos.
- Machine code: add a small, non-invasive counter to the assembler/emitter.
  `src/jit/exec.lua` already has `#code`; `src/jit/emit/init.lua` emits through
  `m`. Record `{ code_bytes = #code, mcode_insns = <emitter count> }` in a
  weak-keyed table and expose `jit.stats(fn)` or `jit.codeinfo(fn)`. Do not
  change the `Jit` struct layout; the current layout is a VM contract.
  Validate the emitter count against `objdump -d` for the golden-code corpus
  before trusting it; record both counts in the first implementation run.
- Executed ops: add `just build-profile` with `-DLJ_PROFILE_BUILD=1`; run the
  case once with `LJ_PROFILE=1`, parse the report. Keep this out of the timed
  run.
- JIT stats: `LJ_PROFILE=1` on a normal build gives compile/call/bail/helper
  counts; parse stderr. `jit.stats(fn)` can expose calls/bails and code size.
- Hot threshold: `JIT_HOT=56`; `LJ_JIT_HOT` override; record it.

LuaJIT:

- Bytecode: `luajit -bl`/`-b` and `jit.util` when the installed build includes
  the `jit.*` modules. If not, record `null`; do not fake a count. The current
  workstation's `luajit -bl` reports "jit.* modules not installed", so the
  runner must handle absence.
- Machine code: `luajit -jdump=+...` when `jit.dump` is available; parse the
  mcode instruction count/bytes. Otherwise `null`.
- JIT events: `-jv` or `jit.attach` when available; otherwise `null`.
- Optimization ablation: `-O-fold`, `-O-cse`, `-O-dce`, `-O-fwd`, `-O-dse`,
  `-O-narrow`, `-O-loop`, `-O-abc`, `-O-sink`, `-O-fuse`, `-Ofma` as separate
  JIT diagnostic platforms/runs. Do not mix them into the headline platform.

Lua 5.4:

- Bytecode: `luac -l -l` parse; count nested functions. `luac` must be the
  matching 5.4 tool.
- No mcode/JIT.
- No `perf` issue; same Linux wrapper works.

### Statistics

For each `(case, variant, platform, metric)`:

- Keep all raw samples in run order.
- Compute `median`, `best`, `mean`, `sd`, `mad`, and a 95% confidence interval
  (bootstrap or normal; bootstrap is robust and dependency-free).
- Mark `outlier` if a sample is outside `median +/- 3*MAD` and report it.
- Use the median for headline; `best` is secondary for legacy comparison.
- Ratios:
  - `speedup = baseline / value` (higher is faster).
  - `relative_cost = value / baseline` (lower is faster).
  - Always label which direction.
  - Use geometric means for group summaries; never sum milliseconds across
    different cases.
- Significance: static counts are exact; time is `noise` if the 95% CI
  overlaps or the difference is <2%. The site shows the CI, not just a point.
- Missing data is `null`, not zero.

## 10. JSON data model

Four artifacts, all versioned:

1. `web/data/cases.json` — catalog and code samples (generated from cases).
2. `web/data/runs/<run-id>.json` — raw results for one run.
3. `web/data/index.json` — run summaries for history/version selection.
4. `web/data/latest.json` — pointer/copy for the default view.

### `cases.json`

```json
{
  "schema": 1,
  "generated_at": "2026-10-26T12:00:00Z",
  "cases": [
    {
      "id": "tables/unpack-range",
      "version": 1,
      "group": "tables",
      "tags": ["core", "interpreter", "jit", "stdlib"],
      "title": "unpack with explicit ranges",
      "question": "What does a bounded unpack cost versus explicit indexing?",
      "use_case": "JSON/array code that returns a known prefix of a tuple.",
      "source_tier": "portable51",
      "unit": "call",
      "variants": [
        {
          "id": "range-1-2",
          "label": "unpack(t, 1, 2)",
          "requires": {"library": "unpack"},
          "code": "local a, b = unpack(t, 1, 2)\nreturn a + b",
          "setup": "local t = {10,20,30,40}",
          "platforms": {"lua54": {"setup": "local unpack = table.unpack"}}
        }
      ]
    }
  ]
}
```

### `run.json`

```json
{
  "schema": 1,
  "run_id": "20261026T120000Z-a1b2c3d",
  "started_at": "2026-10-26T12:00:00Z",
  "finished_at": "2026-10-26T12:34:56Z",
  "git": {"commit": "a1b2c3d", "dirty": false, "branch": "main"},
  "host": {
    "os": "linux", "arch": "x86_64", "kernel": "7.2.0",
    "cpu": "Intel ...", "governor": "performance", "turbo": true,
    "perf_event_paranoid": 2, "fingerprint": "..."
  },
  "config": {
    "target_ms": 100, "reps": 9, "warmup": 3,
    "isolation": "variant", "perf": true, "profile": false,
    "order": "seeded", "seed": 12345
  },
  "platforms": [
    {
      "id": "lj-jit", "runtime": "lj", "version": "0.1.0",
      "mode": "jit", "git_commit": "a1b2c3d",
      "binary_sha256": "...",
      "command": "vm/target/lj",
      "env": {},
      "features": {
        "jit": true, "ffi": "custom", "coroutine": false,
        "utf8": false, "collectgarbage": false,
        "syntax": {"compound": true, "floordiv": true, "safe_nav": true}
      }
    }
  ],
  "results": [
    {
      "case": "tables/unpack-range",
      "case_version": 1,
      "variant": "range-1-2",
      "platform": "lj-jit",
      "status": "ok",
      "n": 200000,
      "units": 200000,
      "unit": "call",
      "samples_ns": [123456, 121000, 122800],
      "cpu_ns": {"median": 121000, "best": 121000, "mad": 900, "ci95": [120000, 123000]},
      "ns_per_unit": 0.605,
      "instructions": {"raw": 12345678, "net": 12000000, "per_unit": 60.0},
      "cycles": {"raw": 23456789, "net": 23000000, "per_unit": 115.0},
      "bytecode": {"ops": 8, "bytes": 32, "sha256": "..."},
      "mcode": {"insns": 42, "bytes": 180},
      "jit": {"compiled": true, "bails": 0, "regions": 1},
      "peak_rss_kb": 12345,
      "result": "100",
      "notes": []
    }
  ]
}
```

### Status vocabulary

| Status | Meaning | Comparable? |
|---|---|---|
| `ok` | Ran, checksum matched, metrics valid | Yes |
| `unsupported-syntax` | Probe/load failed for this platform | No |
| `unsupported-feature` | Required library/API/JIT feature absent | No |
| `unsupported-platform` | Runtime not available / wrong architecture | No |
| `semantic-mismatch` | Both ran but observable behavior differs | No timing claim |
| `result-mismatch` | Checksums differ unexpectedly | No |
| `timeout` | Exceeded per-case limit | No |
| `crash` | Child died | No |
| `invalid-metric` | Missing/invalid measurement | No |
| `known-divergence` | Expected, documented difference | No timing claim unless both behavior and checksum match |

The site renders these as text/icons, not zero-height bars.

## 11. Frontend

### Architecture

- Static site in `benchmarks/web/`.
- No build step and no npm. Plain HTML, CSS, and ES modules.
- No CDN, external fonts, or network calls. The site loads relative JSON files
  and renders inline SVG.
- Works from GitHub Pages; `just bench-serve` starts a local static server for
  development (any simple HTTP server; `python3 -m http.server` is acceptable
  for local use).
- Data is generated by the runner; the site never computes benchmark numbers
  beyond formatting and ratio display.

### Routes / views

Use hash routing so it works on static hosting:

| Route | View |
|---|---|
| `#/overview` | Filterable case x platform heatmap/table, group summary, status counts |
| `#/case/<id>` | Code samples, per-variant metrics, static counts, distributions, history, notes |
| `#/compare` | Select two runs/platforms; delta table; changed cases; significance |
| `#/history` | Run list with commit/version/host; trend charts |
| `#/methodology` | Metric definitions, protocol, caveats, schema links, raw JSON |

### Overview

- Search by case ID/title/use case.
- Filters: group, tags (`core`, `ffi`, `syntax`, `jit`, `workload`, `lua54`),
  platform, status.
- Metric selector: `ns/unit` (default), `instructions/unit`, `cycles/unit`,
  `bytecode_ops`, `mcode_bytes`, `peak_rss`.
- Baseline selector: fastest, `luajit-jit`, `lj-jit`, `lj-int`, `lua54`, or a
  previous run.
- Table with one row per case/variant and one column per platform. Each cell
  shows the value, ratio, and a small confidence marker. Status cells are
  text, not fake numbers.
- Inline bars/heat colors are allowed only as a secondary encoding; the
  numeric value and status text remain in the cell.
- Sorting by any metric; group headers; sticky header; pagination or
  virtualization for 500+ rows.
- "Copy permalink" includes filters, platforms, metric, baseline, run ID.

### Case detail

- Header: title, group, tags, question, use case, case version, source tier.
- Code panel:
  - Tabs per variant; each shows the exact measured body and setup.
  - Platform override tabs when `platforms` differs.
  - Copy button; line numbers; no syntax highlighting dependency (a small Lua
    tokenizer is optional; plain `<pre>` is acceptable).
  - Show static bytecode listing and, when available, JIT mcode/asm diff in a
    collapsible panel. Do not show a fake assembly diff if the count is null.
- Results panel:
  - Table of platforms for the selected metric, with median, CI, ratio,
    instructions, cycles, static counts, status.
  - One horizontal bar chart of `ns/unit` across variants, normalized to the
    fastest variant per platform (or raw with log scale). Do not duplicate the
    table as a second identical table.
  - Per-platform sample dot strip or box plot for the selected variant; raw
    samples are in a collapsible table.
  - Direct LJ vs LuaJIT comparison card: ratio, CI, JIT on/off, instruction
    delta, status.
- History: sparkline/line chart for the current case/variant, one line per
  platform series; only join runs with the same `case_version`; annotate case
  version changes and runtime commits.
- "Why this matters" and "caveats" from case metadata.
- Raw JSON link for the cell/run.

### Compare / history

- Select two or more runs; show:
  - runtime versions, commits, host fingerprints;
  - per-case delta with CI and significance;
  - cases added/removed/version-changed;
  - regressions/improvements sorted by magnitude, with static-instruction
    deltas;
  - export CSV/JSON.
- Refuse to compare different host fingerprints by default; show a warning and
  require an explicit "compare anyway" toggle.
- Refuse to compare different case versions; show "case changed" instead of a
  misleading delta.

### Data loading and validation

- `app.js` fetches `data/latest.json` and `data/index.json`; case detail lazily
  fetches the selected run.
- If `schema` is unknown, show a clear error and fall back to raw JSON.
- If a run is incomplete, mark missing rows `null`/status; never fill with zero.
- All formatting is locale-independent (`.` decimal, fixed units).
- Accessibility: semantic table headers, visible focus, keyboard navigation,
  color-independent status, reduced-motion support, responsive layout.
- Dark/light follows `prefers-color-scheme`; no background images.

### Publishing

- Main branch holds code, schema, and the catalog generator. Do not commit
  large raw result sets to `main`.
- `gh-pages` (or a `site-data` branch) holds generated `data/` and the site.
- `just bench-publish` builds a publishable directory from a run and pushes it.
- `index.json` retains all run summaries; raw run JSON is retained for the last
  N runs (default 50) and pruned to keep the branch small. Summaries remain for
  long-term trend lines.
- GitHub Actions may deploy the site from a dedicated/self-hosted runner. Do
  not publish benchmark numbers from shared runners without marking them as
  non-comparable (`host.comparable=false`).

## 12. Migration

### Phase 0: freeze and archive

- Record a final baseline of the old seven workloads on the reference host.
- Save the raw old JSON and `INTERP_PERF.md` numbers under
  `benchmarks/results/legacy/` (or link them from the plan).
- Do not delete old code until the new smoke suite runs.

### Phase 1: harness core

Deliverables:

- `benchmarks/src/{config,probes,catalog,template,runner,stats,json,report}.lua`.
- Schema files; catalog generator; mock platform scripts for tests.
- `just bench --list`, `just bench --quick --platforms lj,lua54`.
- Typed statuses; per-cell failure isolation; no more `break` on load failure.
- Deterministic JSON encoder (sorted keys, fixed number formatting).

Verification:

- A synthetic case with known sleep/spin results produces expected calibration,
  median, ratio, and statuses.
- A failing/unsupported cell does not stop later cells.
- JSON validates against the schema.

### Phase 2: core cases

- Implement the common-subset groups in this order: loops, arithmetic, vars,
  calls, closures, tables, strings, metatables, errors, startup/GC.
- Add the requested `unpack` and empty-loop cases first.
- Run `lj-jit`, `lj-int`, `luajit-jit`, `luajit-int`, `lua54` on the common
  subset; compare with the old seven workloads as a sanity check.
- Add `perf` and static bytecode metrics; `LJ_PROFILE=1` diagnostics.

### Phase 3: FFI

- Add the native fixture and build recipe.
- Implement FFI cases with per-runtime setup and capability gates.
- Validate that the same fixture is loaded by both runtimes.
- Mark Lua 5.4 and unsupported API cells; never silently skip.

### Phase 4: syntax and conformance

- Implement syntax pairs and the conformance checks.
- Run the executable gist probes as a separate `conformance` suite (not timed),
  with the current LuaJIT syntax build and `lj`.
- Publish the support matrix and known divergences; do not let a semantic
  mismatch produce a speed ratio.

### Phase 5: JIT and static metrics

- Add the `lj` assembler instruction counter and `jit.codeinfo`/`jit.stats`.
- Add `just build-profile`; parse `LJ_PROFILE` output.
- Add JIT threshold/bail/polymorphism cases and LuaJIT optimization ablation
  runs where the build supports them.
- Add `mcode`/bytecode columns to the site.

### Phase 6: site and history

- Implement the static site and local server.
- Generate `cases.json`, `run.json`, `index.json`, `latest.json`.
- Add the publish workflow and retention policy.
- Verify keyboard accessibility, mobile layout, and all status renderings.

### Phase 7: cutover

- Delete the old `benchmarks/src/benchmarks/*.lua`, `defs.lua`, `harness.lua`,
  and `platforms.lua`.
- Replace the `Justfile` benchmark recipes and update `README.md`,
  `INTERP_PERF.md`, and `PLAN.md` references.
- Keep the old numbers as archived data, not executable benchmarks.
- Run `just test`, `just bench --quick`, and the full suite once on the
  reference host before declaring the migration done.

## 13. Justfile / commands

Proposed interface (names can change during implementation):

```sh
just bench --list
just bench --quick                  # tiny subset, smoke, ~1-2 min
just bench                          # default core suite, 5 platforms
just bench --full                   # core + FFI + syntax + JIT + workloads
just bench --only loops/ --platforms lj-jit,luajit-jit
just bench --reps 15 --target-ms 200
just bench --perf                    # add instructions/cycles
just bench --profile                 # add LJ profile diagnostics
just bench --record                  # write a run + update latest
just bench --compare <run-a> <run-b>
just bench-list                      # keep old name as an alias
just bench-site                      # build static site from latest
just bench-serve                     # local preview
just bench-publish                   # publish gh-pages data/site
just bench-test                      # harness/schema tests
just build-profile                   # LJ_PROFILE_BUILD=1 binary
```

`just bench` should not require `perf` or a JIT-capable target; those metrics
are optional and recorded as `null` when unavailable.

## 14. Testing and acceptance criteria

### Harness tests (no timing assertions)

- Catalog discovery: stable order, duplicate IDs rejected, unknown requirement
  rejected.
- Template generation: setup + body compiles on each supported platform; body
  sees `n`; `reset` runs but is not timed.
- Probe behavior: syntax/FFI/library probes return the expected booleans for
  mock runtimes.
- Status handling: load failure, runtime error, timeout, crash, checksum
  mismatch, unsupported feature; each is isolated and serialized.
- Calibration: doubling, caps, zero/negative time, target reached.
- Statistics: median/best/MAD/CI/ratio with known fixtures; no division by
  zero; noise classification.
- JSON: deterministic output, escaping, nulls, schema validation, round trip.
- Static extraction: known source -> expected bytecode count for `lj` and
  Lua 5.4; LuaJIT absence -> `null`, not error.
- Site data join: catalog + run results produce every row, including missing
  statuses.

### Performance acceptance

- On the reference host, `just bench --quick` completes in <= 3 minutes.
- Default core suite completes in <= 90 minutes; full with workloads
  <= 4 hours. These are targets to measure, not assumptions; record the actual
  wall time in metadata and adjust the default subset if needed.
- Every `(case, variant, platform)` has a status; no silent gaps.
- For common-subset cases, checksums agree across `lj`, LuaJIT, and Lua 5.4
  unless the case declares `semantic-mismatch`.
- Static `bytecode_ops`/`mcode_bytes` are reproducible across runs (same
  binary/source).
- `perf` instructions per unit are stable enough to detect a >5% codegen
  regression; time is reported with CI.
- The site renders latest and at least two historical runs, filters, case
  detail, code samples, and compare view.
- `just test` remains green; the benchmark suite does not add flaky timing to
  the normal test suite.

### Regression policy

- PRs: smoke/schema only; no performance gate on shared runners.
- Dedicated runs: compare same `case_version`, same host fingerprint, same
  config. A regression is a >5% median time increase with non-overlapping CI or
  a >2% instruction-per-unit increase for the same runtime. Static code-size
  changes are reviewed, not automatically failed.
- Never compare across CPU models, governor settings, or LuaJIT builds with
  different optimization flags.

## 15. Risks and mitigations

| Risk | Mitigation |
|---|---|
| JIT warm-up/compile dominates small cases | Separate cold and hot; calibrate; record warm-up/JIT compile; use fresh processes |
| Dead-code elimination / constant folding | Runtime inputs, sink/checksum, unused-result variants explicitly labeled |
| Cross-runtime semantic differences | `semantic-mismatch` status; per-platform expectations; separate tiers |
| FFI APIs are not equivalent | Per-runtime setup/code; same native fixture; unsupported cells; no shim ratios |
| `lj` lacks libraries (`coroutine`, `debug`, `utf8`, `collectgarbage`) | Probe and skip; do not add fake shims to timing cases |
| `perf` unavailable/restricted | Optional; `null`; raw time still recorded; no fake instruction counts |
| Static mcode/bytecode tools missing | Capability probe; `null`; add small `lj` instrumentation; do not parse guesses |
| Noisy host/CI | Host fingerprint; dedicated runs; CI smoke only; significance/noise floor |
| ASLR/pointers/iteration order in checksums | Checksum lengths/sums/explicit values; no addresses |
| GC differences | GC on by default; allocation cases separate; `lj` has no `collectgarbage`, so measure RSS/churn |
| Code cache/blacklisting from repeated cases | One process per variant by default; fresh Lua state |
| Benchmark gaming | Review cases against real workloads; keep bodies visible; no benchmark-specific VM hooks |
| Data drift/site size | Case versions; latest + summaries; prune raw runs; schema validation |
| Site depends on network/fonts | No CDN; system fonts; relative JSON; static hosting |
| Syntax divergence makes timing meaningless | Conformance gate before timing; `known-divergence` label; fix separately |

## 16. Open questions

These do not block Phase 1; decide before the related phase.

1. **LuaJIT backport platform.** Should `luajit-backport` be a first-class
   platform in every run, or an opt-in diagnostic? Recommendation: opt-in until
   the build is pinned and reproducible; stock `luajit` remains the headline.
2. **Lua 5.4 FFI baseline.** Should FFI cases include a Lua 5.4 C module
   baseline? Recommendation: no for the first version; mark `unsupported` and
   add a separate C-module comparison later if needed, because it changes the
   API and build requirements.
3. **Conformance fixes.** Should `lj`'s compound evaluation count/precedence
   divergences be fixed before the syntax group is compared? Recommendation:
   benchmark them now as conformance cases; do not publish speed ratios until
   fixed.
4. **Workload retention.** How many real-world workloads are worth maintaining?
   Recommendation: 6-8, not 10-12, and only those with a clear feature anchor.
5. **Historical depth.** How many raw runs to keep on the site? Recommendation:
   summaries indefinitely; raw JSON for the last 50 runs; archive older raw
   runs by release.

## 17. Definition of done

- The old seven-workload suite is deleted; `just bench` runs the new suite.
- At least 100 cases / 350 variants exist, including every explicitly requested
  comparison: unpack ranges, empty numeric for, compound/customary/short
  lambda/continue, and the dedicated FFI section.
- Every case has code samples, requirements, a unit, and a checksum.
- Every platform cell has a typed status; unsupported and mismatched cells are
  visible, not omitted.
- Time, `perf` instructions/cycles, bytecode ops/bytes, and (where available)
  mcode insns/bytes, JIT stats, and RSS are recorded.
- `just bench --quick` and `just test` pass on a clean checkout.
- The static site loads latest + history, filters/sorts, shows code alongside
  results, and compares two runs/versions.
- A fresh run can be published and compared to the previous run with
  significance and case-version guards.
- The methodology and caveats are linked from the site and the repo docs.
