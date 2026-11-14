# Benchmark implementation contract

This file is the interface between the runner, case authors, and the website.
Read `BENCHMARKS_PLAN.md` for rationale. Do not change this contract without
updating the runner and site together.

## Ownership

- Runner owner: `benchmarks/src/init.lua`, `config.lua`, `probes.lua`,
  `catalog.lua`, `template.lua`, `runner.lua`, `perf.lua`, `static.lua`,
  `json.lua`, `stats.lua`, `report.lua`, `platforms.lua`.
- Case owners: `benchmarks/src/cases/**` only.
- FFI owner: `benchmarks/src/cases/ffi/**` and `benchmarks/native/**`.
- Site owner: `benchmarks/web/**`.
- Shared `Justfile`, `README.md`, `benchmarks/lde.json`: parent only unless
  assigned.

## Platform IDs

| id | runtime | mode | command |
|---|---|---|---|
| `lj` | this repo's `vm/target/lj` | default | `LJ_VM` override, else repo path |
| `lj-rbo` | same binary | RBO tier | `LJ_TIER=1` |
| `lj-int` | same binary | interpreter | `LJ_TIER=0` |
| `luajit` | `luajit` | JIT/trace | `luajit` |
| `luajit-int` | `luajit -j off` | interpreter | `luajit -j off` |
| `lua` | `lua` | interpreter | `lua` (5.4) |

Case `platforms` overrides use these exact keys.

## Case file

Path: `benchmarks/src/cases/<group>/<name>.lua`. It returns one table and must
parse under Lua 5.1/LuaJIT (the host). New syntax may appear only inside long
strings.

```lua
return {
  id = "tables/unpack-range",       -- globally unique, immutable
  version = 1,                      -- bump when code/meaning changes
  group = "tables",
  tags = { "core", "stdlib" },      -- site filters
  title = "unpack with explicit ranges",
  question = "What does a bounded unpack cost versus explicit indexing?",
  use_case = "JSON/array code that returns a known prefix of a tuple.",
  source_tier = "portable51",       -- portable51 | lj_native | ffi | lua54
  unit = "call",                    -- iteration | call | op | value | byte | object
  units_per_n = 1,                  -- units = n * units_per_n
  default_n = 100000,               -- calibration start
  target_ms = 60,                   -- calibrate to at least this
  max_n = 100000000,
  setup = [[
    local t = { 10, 20, 30, 40 }
    local unpack = unpack or table.unpack
  ]],
  variants = {
    {
      id = "range-1-2",             -- unique within case
      label = "unpack(t, 1, 2)",
      code = [[
        local a, b = unpack(t, 1, 2)
        return a + b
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

- `code` is the exact measured body. It must return one checksum value. The
  runner wraps it as `local function bench(n) <code> end` after `setup`.
- `n` is in scope in `code`; `units = n * units_per_n`.
- `setup` runs once per child process, before warm-up. Never hide measured work
  in setup.
- Variant-level `setup` overrides the case setup. Variant-level `reset` is
  called before each warm-up/measured run and is not timed.
- Variant-level `default_n`, `max_n`, and `target_ms` override the case values.
  Use this for a variant that must stay at a small iteration count (for
  example, repeated binding).
- `platforms` override resolution: exact platform id first, then the base kind
  (`lj-rbo`/`lj-int` fall back to `lj`, `luajit-int` falls back to `luajit`).
  Exact overrides win.

- `platforms` override shape:

```lua
platforms = {
  lua = { setup = [[ local unpack = table.unpack ]] },
  luajit = { code = [[ ... ]] },
}
```

- `requires` is a list of strings. The runner checks them against the probe
  table and marks the cell `unsupported-feature` if any is false:

```lua
requires = { "syntax.compound", "library.unpack", "ffi", "jit" }
```

Known keys:

- `syntax.compound`, `syntax.floordiv`, `syntax.customary` (`|| && ! !=`),
  `syntax.coalesce`, `syntax.safe_nav`, `syntax.ternary`, `syntax.continue`,
  `syntax.const`, `syntax.shortfunc`, `syntax.bit`.
- `library.unpack`, `library.table_unpack`, `library.table_pack`,
  `library.table_move`, `library.string_pack`, `library.coroutine`,
  `library.utf8`, `library.debug`, `library.collectgarbage`, `library.bit`.
- `ffi`, `ffi.cdef`, `ffi.callback`, `ffi.vararg`.
- `lj`, `jit`, `jit.trace`.

Unknown requirements are a catalog error.

- If a variant is deliberately a conformance check rather than a speed
  comparison, set `conformance = true` and optionally `known_divergence =
  "reason"`. The site displays that.
- Do not include pointer addresses, iteration order, or object identities in
  checksums.

## Child protocol

The runner generates one self-contained script per `(case, variant, platform)`
and sets environment variables only. It must not rely on `package.path`.

Input: `BENCH_N`, `BENCH_REPS`, `BENCH_WARMUP`, `BENCH_MODE` (`calibrate` or
`measure`), `BENCH_PLATFORM`, `BENCH_ROOT` (absolute repo root), and
`BENCH_FFI_LIB` (absolute path to `benchmarks/target/bench_ffi.so` when built).

Output, one record per line:

```text
SAMPLE<TAB><milliseconds>
RESULT<TAB><checksum>
WARMUP<TAB><milliseconds>
ERROR<TAB><message>
```

The runner reads stdout and treats stderr as diagnostic. Every `RESULT` must be
identical for all samples in one child; otherwise the cell is
`result-mismatch`.

## JSON data

The runner writes under `benchmarks/web/data/`:

- `cases.json`: `{ schema: 1, generated_at, cases: [...] }` with the case
  metadata and code strings, no measurements.
- `runs/<run-id>.json`: `{ schema, run_id, started_at, finished_at, git, host,
  config, platforms, results }`.
- `index.json`: `{ schema, runs: [{ id, started_at, host, platforms,
  counts }] }`, newest first.
- `latest.json`: copy of the newest run (or a pointer object with `run_id`).

A result row:

```json
{
  "case": "tables/unpack-range",
  "case_version": 1,
  "variant": "range-1-2",
  "platform": "lj",
  "status": "ok",
  "unit": "call",
  "n": 100000,
  "units": 100000,
  "samples_ms": [1.2, 1.1, 1.3],
  "time_ms": {"median": 1.2, "best": 1.1, "mad": 0.07, "ci95": [1.1, 1.3]},
  "per_unit": 0.000012,
  "perf": {"instructions": 123, "cycles": 456, "instructions_per_unit": 0.00123},
  "static": {"bytecode_ops": 8, "bytecode_bytes": 32, "mcode_insns": null, "mcode_bytes": null},
  "result": "100",
  "notes": []
}
```

Statuses: `ok`, `unsupported-syntax`, `unsupported-feature`,
`unsupported-platform`, `semantic-mismatch`, `result-mismatch`, `timeout`,
`crash`, `invalid-metric`, `known-divergence`.

The site must render every status as text; never convert it to a zero timing.

## Site

`benchmarks/web/index.html`, `app.js`, `style.css`, no build step, no CDN. Load
`data/latest.json`, `data/cases.json`, `data/index.json` relatively. Hash routes:
`#/overview`, `#/case/<id>`, `#/compare`, `#/method`. The site joins measurements
to code by `(case, variant, platform)`. It must work from GitHub Pages.

Design: minimal dark, slightly darker than the LuaJIT site; system sans, mono
for code; one restrained blue accent; thin borders; no large gradients. Match
lde.sh's minimal density and typographic restraint, not its exact palette.

## Quick test commands

```sh
just build
lde -C ./benchmarks run -- --list
lde -C ./benchmarks run -- --quick --platforms lj,lua
lde -C ./benchmarks run -- --only tables/unpack --platforms lj,luajit,lua
```

Case authors should at minimum execute their snippets manually on `lj`,
`luajit`, and `lua` (with `table.unpack` adaptations) and ensure the returned
checksums match where the case claims portable semantics.
