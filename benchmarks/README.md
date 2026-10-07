# bench — the lj benchmark suite

An lde package, so the whole comparison is one command:

```sh
lde -C ./benchmarks run
```

or from the lj tree, `just bench`.

## Why this is a package and not a shell script

The previous `benchmarks/run.sh` timed whole processes with bash's `date +%s%N`,
which on a benchmark that runs for one millisecond measures process startup and
scheduler noise, not the workload.  Every published ratio computed from a 1 ms
or 2 ms cell was dominated by that error: the table showed a `methods` column at
"1ms (1x)" next to "112ms (112.0x)" because those are the only values a
millisecond clock can produce at that scale.

This package measures **inside** the VM instead:

- the harness runs in the VM being compared, so `os.clock()` is
  microsecond-resolution in all three families (lj, LuaJIT, PUC Lua);
- each benchmark is run several times in one process, so process startup and
  first-call compilation are not billed to the workload;
- a warm-up run happens before the measured ones, so the JIT compiles its hot
  paths first;
- the best **and** the median are reported, because the best is the least
  noisy estimator of the workload and the median catches a bimodal result;
- every platform must print the same value for a benchmark, and a mismatch is
  reported, so a benchmark that silently diverges cannot pass as a speedup.

## Layout

```
benchmarks/
  lde.json              the package manifest
  src/init.lua          the entry point: options, orchestration, the table
  src/platforms.lua     which VMs to compare and how to start each one
  src/defs.lua          the benchmark list, and how a benchmark file is loaded
  src/harness.lua       the program that runs inside each VM under test
  src/benchmarks/*.lua  the workloads
```

`startup`/`src/harness.lua` runs in the VM under test and reports
`key<TAB>value` lines on stdout: `platform`, `version`, `bench`, `result`,
`warmup`, `runs`, `best`, `median`, or `error`.  Keeping the protocol to one
`key<TAB>value` per line is deliberate — the host driver then needs no JSON
parser, and every VM in the comparison has `string.gmatch`.

## Adding a benchmark

1. Add `src/benchmarks/<name>.lua`.  The file is a normal runnable program:
   put a leading comment block (starting each line with `--`) at the top and
   the workload below it.  The harness strips the comment block and wraps the
   rest in `function(n) ... end`, calling it `n` times, so the workload must be
   self-contained and must not depend on state left over from a previous call.
2. Add the name to `M.NAMES` in `src/defs.lua` (for a stable column order) and
   a one-line description to `M.NOTES`.
3. Print the result, so the cross-platform comparison can check it.  A
   benchmark that prints nothing cannot be checked for divergence.

`lde -C ./benchmarks run -- --list` shows the current set and which platforms
are available on this machine.

## Options

```
-n <k>            repetitions of the benchmark body per measured run (default 1)
-r <k>            measured runs; best and median are reported (default 7)
-w <k>            warm-up runs, discarded (default 1)
-p <a,b>          only these platforms
--baseline <p>    ratio column against this platform, not the row's fastest
--mem             also report peak RSS per platform (needs /usr/bin/time)
--list            list benchmarks and platforms, then exit
--json <file>     write the measurements as JSON
```

For a deep-loop benchmark, `-n 4` amortizes the harness's own loop overhead
over four runs of the body; that is worth doing before reading a ratio below
about 2x.

## Platforms

| name | what it runs |
|---|---|
| `lj` | the interpreter built in `../vm/target/lj`, JIT on |
| `lj-int` | the same binary with `LJ_NOJIT=1` |
| `luajit` | `luajit` from PATH |
| `luajit-int` | `luajit -j off` |
| `lua` | `lua` from PATH (5.4 here) |

A platform that is unavailable is reported and skipped, never silently
substituted.  `LJ_VM` (or `LJ`) overrides the lj interpreter path, which is how
the lj tree's own `just bench` points the suite at the build it just produced.
