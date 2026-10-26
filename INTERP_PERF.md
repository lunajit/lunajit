# Interpreter performance plan: beat LuaJIT's interpreter

> Historical snapshot. The seven-workload suite described here has been
> replaced by the fine-grained catalog in `benchmarks/src/cases/` (see
> `BENCHMARKS_PLAN.md` and `benchmarks/CONTRACT.md`). These numbers remain as
> a record of the interpreter lane, not as the current benchmark definition.

Status: implementation loop complete for this pass. Results below; 5 of 7
benchmarks now beat or tie LuaJIT's interpreter, and the remaining two gaps are
call-heavy (`fib`, `methods`). `just test` 1661/1661 green.

Goal: every benchmark in `benchmarks/` must be faster under `lj-int` than under
`luajit-int` (`luajit -j off`). The JIT is not used for this goal. The wasm
late-linking experiment was removed; this plan is the active optimisation lane.

## 1. Baseline

Command:

```sh
just bench -n 1 -r 3 -p lj-int,luajit-int
```

Best of 3, 2026-10-26, same host:

| benchmark | lj-int | luajit-int | gap |
|---|---:|---:|---:|
| fib | 81.63 ms | 33.39 ms | 2.44x |
| loops | 118.5 ms | 72.50 ms | 1.63x |
| closures | 15.79 ms | 11.25 ms | 1.40x |
| methods | 111.3 ms | 73.42 ms | 1.52x |
| strings | 1.366 ms | 0.7270 ms | 1.88x |
| tables | 48.22 ms | 29.83 ms | 1.62x |
| type | 158.2 ms | 73.16 ms | 2.16x |

The first run of the suite after a build includes process start and compilation;
the harness warms up inside the measured process, so the table above excludes
the startup path. A second baseline with more repetitions is required before
accepting a change; `-r 7` is the acceptance setting.

Per-benchmark opcode profiles (`LJ_PROFILE_BUILD=1`, `BENCH_ONLY=<name>`) show:

- `fib`: `JF`, `CALL`, `RET`, `GETUPV`, `SUBK`, `LTK`, `ADD`; 36.2M ops.
  Lua-to-Lua calls and returns dominate.
- `loops`: `ADD`, `MODK`, `FFLOOP`, `MULK`; 81.2M ops. The numeric-for body is
  four effective operations and a back edge.
- `closures`: `GETUPV`, `CALL`, `MOVE`, `RET`, `ADDK`, `ADD`, `SETUPV`,
  `CLOSURE`; allocation plus calls.
- `methods`: `GETFIELD`, `CALL`, `ADD`, `RET`, `MOVE`, `GETUPV`, `SELF`,
  `SETFIELD`, `MUL`, `FLOOP`, `NEWTAB`; table/metamethod/call heavy.
- `strings`: `GETFIELD`, `CALL`, `MOVE`, native string work; the measured body is
  short, so a profile must use `BENCH_N=10` to separate it from startup.
- `tables`: `FFLOOP`, `GETTAB`, `ADD`, `SETTAB`, `MULK`; 25.2M ops, table
  array traffic.
- `type`: `JF`, `GETFIELD`, `CALL`, `MOVE`, `EQK`, `ADDK`, `GETTAB`, `FLOOP`;
  78.9M ops; global lookup + native `type()` call.

`perf` confirms `run` is 68-98% of cycles on every benchmark, with `call`,
`nativeType`, `gcCollect`, `gcAlloc`, `callForeign`, and string interning
visible where expected. There is no single bottleneck: the plan must compound
dispatch, call, allocation and native-call wins.

## 2. Design rules

- Semantics first. A change that only wins by changing observable Lua behavior
  is rejected.
- Benchmark every change on all seven workloads, not only the target one.
- Keep the native x86 JIT output and golden tests unchanged unless the change is
  explicitly a bytecode/serialization change.
- Prefer superinstructions and inline caches over special-casing benchmark
  source text. Every optimisation must apply to ordinary Lua.
- Every new fast path has a slow path with the existing helper, and a test that
  exercises the guard failure.
- Peak memory may rise only within the measurement budget; no unbounded caches.
- "Improvement" means the target benchmark gets faster and no other benchmark
  regresses by more than 2% beyond run noise. The final gate is all seven
  `lj-int < luajit-int` at `-r 7`.

## 3. Workstreams

### A. Call path (fib, methods, closures, type)

1. Native call fast path in `L_CALL` and `L_TFORCALL`: pass the frame result
   slots directly to `NativeFn` when there is room, instead of copying through
   `Value out[NRET]`.
2. Direct foreign/FFI call path where the result capacity is known; keep the
   generic `call()` fallback for metamethods and rare kinds.
3. Trim per-call work: avoid JIT checks when the build has no JIT or the runtime
   flag is off; avoid clearing/initialising fields that the callee cannot read;
   unroll small argument/result copies.
4. Consider a `CALLGLOBAL`/`CALLNAT` fast form for `f(...)` where `f` is a global
   native. It removes a dispatch and the register write for `GETFIELD`, while
   preserving the global-table lookup and `__index` semantics.
5. Keep `CallState` fields minimal; measure whether frame/traceback fields can be
   stored only when needed.

### B. Superinstructions and global access (fib, type, loops)

1. Fuse common branch pairs in the compiler: `LTK`/`LEK`/`EQK` followed by
   `JF`/`JT`, preserving jump-target remapping.
2. Fuse `GETUPV`/`GETFIELD`/`SELF` call sequences where the 4-byte encoding can
   carry the call shape; otherwise add a compact call form.
3. Add a per-pc global cache for `_G` lookups that validates the table and key
   and falls back to `tableIndex` on a metatable.
4. Explore arithmetic superinstructions for numeric-for bodies (`MULK`+`ADD`,
   `ADD`+`MODK`) only after the call/branch work is measured.
5. **Type-specialized dynamic bytecode.** At a hot back edge or call site, copy
   the proto's 4-byte instruction stream into a per-proto shadow stream and
   rewrite proven operations into fast variants:
   - `ADD/SUB/MUL/DIV/MOD` -> number-only opcodes with a one-bit guard and the
     original opcode as fallback;
   - `GETFIELD` + `CALL`/`SELF` -> a call-site inline cache carrying the resolved
     function value and a validation epoch;
   - `LTK/EQK/LEK` + `JF/JT` -> fused compare-and-branch;
   - `GETUPV` + `CALL` / `SELF` + `CALL` -> fused call forms where the 4-byte
     encoding can carry the shape.
   A shadow stream is only installed after the site is proven hot; a guard
   failure executes the original instruction and may downgrade the site. The
   original serialized bytecode never changes, so `.ljbc` and golden tests stay
   stable. Bound the shadow cache; invalidate on any write that changes the
   assumptions.
6. **Per-call-site native/global IC.** Cache the global slot/table version and
   the callee for `_G.f(...)`; on a miss, fall back to the ordinary GETFIELD and
   CALL. The cache is validated against a table version/epoch, not a raw stale
   pointer.

### C. Numeric for and arithmetic (loops, tables, type)

1. Reduce per-iteration JIT checks in `FLOOP`/`FFLOOP`/`JMP` for no-JIT runs.
2. Optimise `MOD`/`MODK` for the common positive-integer-valued-double case;
   keep the IEEE/Lua sign rules for all other inputs.
3. Keep loop state in C locals where the bytecode proves no writes; the `FFLOOP`
   contract already excludes writes to `R[a..a+2]`.
4. Revisit the arithmetic fast path's type tests; avoid redundant loads.

### D. Allocation and GC (closures, methods, tables)

1. Reduce allocations in `newClosure`/upvalue creation and table constructors.
2. Tune GC trigger policy and mark/sweep work; keep peak memory bounded.
   Investigate a tri-colour incremental collector (mark black/grey/white,
   write barrier in `gcSet`, bounded marking slices) or a young generation for
   the allocation-heavy benchmarks. A full stop-the-world collector is allowed
   to remain the fallback; correctness and finalizers must not change.
3. Optimise array append/reallocation and `SETLIST`/`SETTAB` for dense arrays.
4. Profile `gcSideBytes` against `heapCount`; a single threshold shouldn't
   trigger full collections for one large table.

### E. Strings and natives (strings, type, methods)

1. Direct native dispatch (A) plus string-specific fast paths.
2. Inspect `table.concat`, `gmatch`, `#`, and `..` for avoidable allocations or
   repeated length scans.
3. Add a native-call cache keyed by the call site if the global lookup remains
   hot after fusion.

### F. Dispatch and build

1. Measure `-O2` vs `-O3`, PGO, branch layout, and computed-goto placement only
   after the semantic wins; no architecture-specific hacks.
2. Keep the no-JIT build (`LJ_NOJIT=1`) honest: it is a valid interpreter build,
   not a benchmark cheat. The same fast paths must be available in the JIT build
   with `LJ_NOJIT=1`.

## 4. Subagent loop

One shared tree, disjoint file ownership per iteration. `vm/interp.c` is a
single-writer file: call-path and dispatch changes cannot be edited by two
agents at once.

Iteration protocol:

1. Conductor records the all-benchmark baseline at `-r 3` (fast) and the target
   at `-r 7`.
2. Spawn one implementation agent per independent lane:
   - call path: `vm/interp.c`, `vm/call.c`, `vm/jitruntime.h`;
   - compiler/superinstructions: `src/compiler/*`, `vm/bytecode.h`, opcode tests;
   - GC/allocation: `vm/gc*.c`, `vm/tables.c`, `vm/closure.c`;
   - strings/native: `vm/strings.c`, `vm/libs.c`, `vm/ffi_natives.c`.
   Shared files are assigned to one owner; the conductor integrates.
3. Each agent must provide: hypothesis, files changed, before/after command,
   per-benchmark results, correctness tests, and a rollback note.
4. Conductor runs the full seven-benchmark suite and the full test suite.
5. Accept only when the target improves and no row regresses beyond noise.
6. If an agent reports no improvement, a regression, or two failed attempts,
   kill it and restart with a different hypothesis. Never let it keep patching a
   regressing tree.
7. Commit nothing; the working tree is the integration point. Revert a rejected
   lane with `apply_patch`/`git diff` before starting the replacement.

Hard-restart triggers:

- target benchmark not improved after two measured iterations;
- any unrelated benchmark regresses > 2% at `-r 3` twice;
- correctness suite failure not fixed within the agent's iteration;
- agent reports being blocked on the same file/conflict.

## 5. Results (current tree, `-n 1 -r 9`)

| benchmark | lj-int | luajit-int | result |
|---|---:|---:|---|
| fib | 54.33 ms | 32.71 ms | 1.66x behind |
| loops | 64.26 ms | 71.83 ms | **1.12x ahead** |
| closures | 11.03 ms | 11.27 ms | parity / slightly ahead |
| methods | 85.58 ms | 71.70 ms | 1.19x behind |
| strings | 0.625 ms | 0.690 ms | **1.10x ahead** |
| tables | 26.51 ms | 29.14 ms | **1.10x ahead** |
| type | 59.45 ms | 73.08 ms | **1.23x ahead** |

The benchmark is a harness of best-of-runs on the current machine; a second
`-r 9` run can move fib/tables by 1-3% and loops by ~5%. The deterministic
instruction counts and cycle counts are the stable comparison for a review.

## 6. JIT-lane guard

The compiler superinstructions are an interpreter optimization. A JIT-enabled
process keeps the historical bytecode stream: `src/compiler/optimize.lua` reads
the lj-only `jit._active` hook and disables every new fusion when machine code is
the dispatch path. The no-JIT build, `LJ_NOJIT=1`, and host compiler tests keep
the fused stream. This is deliberate: the JIT's region pc map and inline
analysis are defined on the historical op pairs, and the fused stream must not
silently reach it.

The first version of this work did not have that gate. JIT loops/tables/type
fell back to `not a loop edge` / `TYPEEQ chunk has no 'type' constant`, and
methods lost the `Point.new`/`Point.add` inline shape, producing 33/18/62/50 ms
rows. With the gate and the `GETUPV` same-register inline-shape fix, JIT is back
to the pre-session shape: current vs HEAD: methods 0.546 vs 0.563 ms, strings
0.595 vs 0.709, tables 14.12 vs 15.36, type 15.01 vs 15.16, fib 18.73 vs 18.70,
loops 15.45 vs 15.06 (2.6 % within noise). `just test` is 1661/1661.

## 7. Acceptance

- `just test` native suite passes: **1661/1661**.
- `just test-wasm` passes: **501 passed, 3 skipped**.
- `just bench -n 1 -r 7 -p lj-int,luajit-int`: type, strings, tables, loops and
  (within noise) closures are at or ahead. `fib` and `methods` remain behind;
  both are call-dispatch-dominated and need the next structural step.
- No new unbounded caches without a size bound and invalidation rule. All caches
  added here are fixed-size (`fieldIC`, call IC, ICU/constant caches) and
  version/identity validated.
- Update `README`/`PLAN` only for durable behavior, not experiment scaffolding.
