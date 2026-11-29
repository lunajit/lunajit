# lj plan: C tail-call interpreter + self-hosted tracing JIT

This file drives the work. Every phase ends with `just build && just test` green
and a benchmark gate. Agents implement one slice at a time against the specs
below; when a spec says "as LuaJIT", the reference source is
`/home/once/Projects/Personal/luajit/src` (read it, do not copy its structure
wholesale, do not copy DynASM or any `.dasc`).

## Goals (binding)

1. **Speed.** Interpreter within 1.15× of `luajit -joff` (geomean, `lj-int` vs
   `luajit-int`), no case worse than 1.6×. JIT within 1.10× of `luajit`
   (geomean, `lj` vs `luajit`), no case worse than 2×.
2. **Self-hosted.** C holds the interpreter, GC, trace entry/exit, FFI call and
   callback plumbing, and natives Lua cannot express. Compiler, stdlib, trace
   recorder, IR, optimizer, register allocator and x86-64 encoder are Lua.
3. **No assembly.** No `.s`, no inline `asm`, no DynASM. Machine code is bytes
   emitted by `src/jit/x64.lua` at runtime.
4. **Smaller.** Tracked `vm/` + `src/` ≤ 19,000 lines (today 17.7k with the
   tiers being deleted). Binary ≤ 220 KB stripped, images compressed.
5. **Platform.** x86-64 SysV (Linux, macOS) is the only JIT target. The
   interpreter builds with clang ≥ 19 (needs `musttail` + `preserve_none`);
   other compilers are unsupported.
6. **No `debug` library, no LuaJIT `jit.*` library, no coroutines** (lj has none
   today; adding them is out of scope).
7. **FFI** is re-entrant (callbacks from any C call, including C calls made by
   compiled traces) and follows the value-struct model in §FFI.

## Removed outright (Phase 0)

- RBO tier: `src/opt/`, all RBO opcodes (`flags.rbo`, `flags.wide`), `Rbo`,
  `Proto.{cfb,hot,recompiles,rbo,rboOld,hint feedback bits}`, `Frame.{inrbo,
  framesize,rbo}`, `GState.{optHook,optLog,optState,tier,hot,hot2,tierBusy,
  tierPaused,feedback,intrFns}`, `PF_NOOPT`, `PF_NOLATCH`, `verifyRbo`,
  `ljRboIntrinsic`, `loadOptBundle`, `vm.{code,hints,k,cfb,proto,rbo,install,
  onhot,log}` natives, `LJ_TIER/LJ_HOT/LJ_HOT2` env vars.
- Method JIT: `src/jit/*` (keep `x64.lua` encoder *only* as a starting point,
  moved to `src/trace/x64.lua`), `vm/jit.c` (its mmap chunk code moves to
  `vm/trace.c`), `ljRtCall*`, `ljRtEnter`, `JIT_ENTER/LATCH*` macros.
- Tests: `tests/tiers.test.lua`, `tests/jit.test.lua`, the RBO case in
  `tests/security/bytecode.test.lua:348`; `tests/jit_x64.test.lua` moves with
  the encoder. Benchmarks: platform `lj-rbo`; `lj-int` becomes `LJ_JIT=0`.
- `LJ_REWRITE_PLAN.md` (superseded by this file).

## Architecture

```
bytecode ──► C interpreter (tail-call handlers, quickening, ICs)
                 │ hot loop / hot exit
                 ▼
           recorder (Lua) ──► IR (Lua, SSA) ──► fold/CSE/DCE/narrow/loop/sink (Lua)
                                                     │
                                                     ▼
                           backward linear-scan regalloc + x64 encoder (Lua)
                                                     │ bytes + snapshot blob
                                                     ▼
                       vm/trace.c: mcode area, entry, exit restore, patching
```

### Values (unchanged)
NaN-boxed `Value` as today (`vm/lj.h:30-62`). Numbers are doubles; traces
narrow to int32 internally. 64-bit integers are boxed cdata (sinking removes the
box in traces).

### Interpreter (`vm/interp.c`, ≤ 1,500 lines)

**Dispatch.** Each opcode is a separate function:

```c
#define LJ_HANDLER __attribute__((preserve_none))
typedef LJ_HANDLER void Handler(Value *base, const uint32_t *pc,
                                const Value *k, const Handler *const *disp,
                                uint32_t ins);
#define NEXT() do { uint32_t i_ = *pc; \
    __attribute__((musttail)) return disp[i_ & 0xFF](base, pc + 1, k, disp, i_); } while (0)
```

- `base`, `pc`, `k`, `disp`, `ins` are pinned in registers by `preserve_none`
  (r12, r13, r14, r15, rdi). Verified: clang 22 compiles a handler to a
  straight load/op/store/indirect-jmp with no spills.
- `disp` is an argument so recording can swap tables (below) and nested
  interpreter runs (callbacks, metamethods via `callRec`) get their own.
- Every slow path is a separate `__attribute__((cold, noinline))` C function
  taking the state it needs; handlers stay a few instructions. The frame
  (`G.frame`) and `G` are reached through the global, not pinned.
- `interpRun(Frame*)` is the C entry: it computes base/pc/k and calls the first
  handler; the handler for `RET*` of the entry frame `return`s normally (no
  `musttail`), which unwinds to `interpRun`.
- Errors keep `longjmp` via `G.errJmp`.

**Frames.** `Frame{Closure *cl; const uint32_t *pc; Value *base, *func;
int32_t nres;}` in `G.frames` (unchanged model, fields trimmed). `SAVEPC` writes
`G.frame->pc` only before calls into C that can raise or reenter.

**Quickening.** Handlers rewrite their own instruction word in place
(`pc[-1] = (pc[-1] & ~0xFF) | OP_X`). `src/ops.lua` gains a `base=` field for
each quickened op; the loader rejects quickened ops in images; the recorder
maps `op → base[op]` before recording. Initial set:
- `ADDVV/SUBVV/MULVV/DIVVV` (+VK, KV) → `*_N` (both numbers; on miss revert to
  the generic op and mark the instruction generic-forever via a bit in
  `Proto.hint`).
- `TGETV/TSETV` → `TGETA/TSETA` (table, number key in array part).
- `TGETS/TSETS/GGET/GSET/SELF` keep the existing hash-slot hint in
  `Proto.hint` (slot index; check `idx <= hmask && node[idx].key == key`).
- `CALL` → `CALLLUA` when the callee was a Lua closure (guard `kind==O_CLO`).
- `FORI/FORL` → no change (already numeric).
Add a quickened op only with a benchmark showing a win; delete it otherwise.

**Hot counting.** `LOOP`, `FORL`, `ITERL` and function entry (`FUNCF`, a
prologue op the compiler emits at pc 0 of every proto) decrement
`G.hotcount[(pc >> 2) & 63]` (uint16, reset to `LJ_HOTLOOP=56` /
`LJ_HOTCALL=112`). On zero: `traceHot(pc)` (C) → calls the recorder start hook.
With `LJ_JIT=0` the counters are never armed (handlers skip by a flag in
`G.jitOn` checked only when the counter hits zero).

**Blacklisting.** On repeated aborts the recorder patches the loop op to its
`I*` form (`IFORL`, `ILOOP`, `IITERL`, `IFUNCF`) which never counts, exactly as
LuaJIT's penalty cache (`lj_trace.c:penalty_pc`).

**Trace entry.** `JFORL/JLOOP/JITERL/JFUNCF a=…, d=traceno` replace the loop op
once a trace exists; the handler calls `traceEnter(traceno, base)` (C) which
returns the next `pc` and `base` (from the exit restore) and continues
dispatch.

### Recorder (Lua, `src/trace/record.lua`, ≤ 1,800 lines)

- Start: `traceHot` calls Lua `TRACE.start(proto, pcIndex)` via `callRec`.
  Recording sets `G.recording = 1` and the interpreter installs `recDisp` as the
  dispatch table for the *current* run: every entry is `L_REC`, which calls the
  Lua hook `TRACE.ins(pcIndex, opword)` (through `callRec`, which runs with the
  normal table so the recorder itself is never recorded) and then dispatches
  `normalDisp[op]`. The hook returns a code: continue, stop (trace complete),
  abort.
- Reading runtime state: natives in a private `vm` table (passed to the trace
  bundle, never global): `vm.slot(i)` (value of `base[i]` of the recorded
  frame), `vm.depth()`, `vm.frame(n)` (closure, pc), `vm.k(proto, i)`,
  `vm.ins(proto, pc)`, `vm.tinfo(t)` (asize, hmask, meta), `vm.hslot(t, key)`
  (node index or -1), `vm.upval(closure, i)`, `vm.addr(obj)` (lightuserdata-free
  integer address as a double for IR constants).
- Semantics per bytecode follow `lj_record.c` (`lj_record_ins`): slot cache
  `J.base[]` mapping slots to IR refs, type specialization by guards on loads,
  `rec_call`/`rec_ret` inline Lua calls (frames become virtual; snapshots carry
  them), `rec_for`, `rec_idx` (array vs hash vs metamethod), `rec_mm_*`.
- Fast functions: `src/trace/ff.lua` records the C natives that matter
  (`type`, `rawget/rawset/rawequal/rawlen`, `select`, `next`/`pairs`/`ipairs`,
  `math.*`, `string.byte/sub/len/char`, `setmetatable/getmetatable`, `unpack`,
  `tonumber/tostring` on numbers). Lua stdlib functions are recorded through
  like any Lua code — this is the self-hosting payoff. Any other native → abort.
- Abort reasons are integers with a name table; `LJ_JITLOG=1` prints
  start/stop/abort/exit lines (one per event) to stderr.
- Limits: 4000 IR ins, 500 snapshots, 100 frame depth, 1 trace per loop pc
  (+ side traces).

### IR (Lua, `src/trace/ir.lua`, ≤ 500 lines)

- Struct-of-arrays in Lua tables: `op[]`, `t[]` (type), `a[]`, `b[]`,
  `prev[]` (CSE chain), `reg[]`, `spill[]`. Refs ≥ `REF_BIAS=0x8000` are
  instructions; refs < `REF_BIAS` are constants (interned per trace).
- Types: `NIL FALSE TRUE STR TAB FUNC CDATA NUM INT PTR I64 U64`; flag `GUARD`.
- Ops (exactly this set; add only with a recorded need):
  - guards/compare: `LT GE LE GT ULT UGE ULE UGT EQ NE ABC RETF`
  - arith: `ADD SUB MUL DIV MOD POW NEG ABS FPMATH(floor/ceil/sqrt/…) MIN MAX
    ADDOV SUBOV MULOV CONV TOBIT TOSTR STRTO`
  - bit: `BNOT BAND BOR BXOR BSHL BSHR BSAR BROL BROR BSWAP`
  - memory: `SLOAD SSTORE ULOAD FLOAD ALOAD HLOAD XLOAD AREF HREFK HREF
    NEWREF UREFO UREFC FREF STRREF ASTORE HSTORE USTORE FSTORE XSTORE TBAR
    OBAR` (`SSTORE` writes a value to a frame stack slot: before a helper that
    reads live registers through the Lua stack, such as closure capture or
    upvalue close)`
  - alloc: `TNEW TDUP CNEW CNEWI SNEW`
  - calls: `CALLN CALLL CALLS CALLXS` (pure / loads / side effects / FFI)
  - misc: `LOOP PHI NOP BASE KGC KNUM KINT KPTR KNULL KPRI KSLOT`
- Snapshots: `{pc, nslots, frames[] = {closureRef, pc, baseOffset},
  entries[] = {slot, ref}}`, stored as flat Lua arrays.

### Optimizer (Lua, `src/trace/opt/*.lua`, ≤ 1,800 lines)

Order and reference:
1. `fold.lua` — FOLD on emission (constant folding, algebraic identities,
   load forwarding, `CONV` narrowing hooks). Rules are a Lua table keyed by
   `op .. "/" .. leftop .. "/" .. rightop` with `"any"` wildcards, like
   `lj_opt_fold.c` but only rules with a measured hit.
2. CSE via `prev[]` chains, inside FOLD.
3. `mem.lua` — alias analysis and store→load forwarding for `ALOAD/HLOAD/
   ULOAD/FLOAD/XLOAD` (`lj_opt_mem.c`): same base+key → forward; different
   constant keys → no alias; value structs (§FFI) never alias C memory.
4. `narrow.lua` — integer narrowing of FOR indices, array indices, and
   `ADD/SUB` with int operands + overflow guard (`lj_opt_narrow.c`).
5. `loop.lua` — copy-substitution loop optimization: after the first iteration
   emit `LOOP`, re-emit the body through FOLD/CSE substituting the
   first-iteration refs, add `PHI`s for loop-carried values
   (`lj_opt_loop.c`). This hoists every invariant.
6. `dce.lua` — mark from snapshots + side effects, sweep to `NOP`.
7. `sink.lua` (Phase 4) — allocation and store sinking (`lj_opt_sink.c`,
   including the LuaJIT PR #652 improvement: sink allocations referenced only
   by other sunk stores or snapshots).

### Backend (Lua, `src/trace/asm.lua` + `src/trace/x64.lua`, ≤ 2,000 lines)

- **Backwards single pass**, as `lj_asm.c`: walk IR from the last instruction
  to the first, emit machine code backwards into a byte buffer, allocate a
  register on first (backwards) use, free at definition, spill to an 8-byte
  slot when out of registers. Constants rematerialize instead of spilling.
- Registers: GPR `rax rcx rdx rbx rsi rdi r8–r15` minus `rsp`; `r14` pinned to
  `BASE` (Lua stack base of the trace's entry frame); XMM0–15 for numbers.
- **Trace ABI.** Entry from C: `uint32_t trace(Value *base)` (SysV). Every
  trace runs in one shared native frame (see "Trace ABI" below): the entry
  prologue saves `rbx rbp r12–r15`, sets `r14 = rdi`, reserves the fixed
  256-slot spill area; trace-to-trace transfers are plain `jmp`s to another
  trace's body. Loop traces jump back to the `LOOP` label. Exit stub `n`: store
  all 16 GPRs and 16 XMMs to `G.exitState` (absolute address, constant), `mov
  eax, n`, epilogue, `ret`. C then calls `traceRestore(trace, n)`.
- **Calls from traces** to C helpers use the SysV ABI. Rule: before any call
  that can allocate, raise, or call back (CALLL/CALLS/CALLXS/TNEW/…), every
  live value holding a GC reference is in a spill slot (the conservative
  C-stack scan in `vm/gc.c:markCStack` then sees it); `G.top` is set to
  `BASE + trace max slot`, and `G.nframes`/`G.frames` are materialized for
  frames the trace has entered virtually (`SYNCFRAMES` emitted only before
  such calls).
- Encoder (`x64.lua`) covers only instructions the backend emits; each
  instruction has a golden-bytes test in `tests/trace_x64.test.lua`.

### Trace runtime (C, `vm/trace.c`, ≤ 700 lines)

- Machine code area: `mmap` 1 MiB chunks, write as RW, flip to RX per trace
  (`mprotect`); trace jumps/patches use rel32, so the area is one contiguous
  reservation of 64 MiB (`MAP_NORESERVE`).
- Traces live in a C array `G.traces[LJ_MAXTRACE=4096]` of malloc'd `Trace`
  structs (not GC objects): mcode ptr/size, snapshot blob + per-snapshot
  offsets, exit counters, `Value consts[]` (marked through a GC mark hook),
  start proto/pc, original loop opcode, parent trace/exit for side traces.

#### Trace ABI (normative; `asm.lua` and `vm/trace.c` are written against it)
- Entry: C calls `uint32_t trace(Value *base)` (SysV). Prologue `push rbx, rbp,
  r12, r13, r14, r15; sub rsp, 2056; mov r14, rdi` (8 mod 16, so rsp is
  16-aligned at calls). The spill area is **fixed for every trace** (256
  slots, 2048 bytes; the extra 8 bytes are alignment). `r14` = BASE for the
  whole trace. All traces share this frame: a trace-to-trace transfer (an exit
  patched to a side trace, or a LINK into a loop trace) is a plain `jmp` to the
  target's *body* — no epilogue/prologue runs, and the spill-slot offsets are
  the same in parent and child. A trace that needs more than 256 slots aborts
  `nyi:spill`. The last exit unwinds the one frame with the common epilogue.
  A root trace's C entry is at mcode offset 0; a side trace whose parent exit
  is entered directly starts at offset 0 with its body (inheritance head).
- In registers: NUM in XMM, INT in GPR (int32), TAB/STR/FUNC/PTR/CDATA as raw
  unboxed pointers in GPR; NIL/FALSE/TRUE have no register.
- Guards jump to exit stub n → common exit: save 16 GPRs and 16 XMMs into
  `struct ExitState { uint64_t gpr[16]; uint64_t xmm[16]; uint64_t spill;
  uint32_t exitno; }` (absolute address; gpr index = x86 register number),
  `spill` = rsp at body level, `exitno` = n; call the C exit handler
  `uint32_t traceExit(ExitState*)` with an aligned stack **while the trace
  frame is still live** (spill slots readable, GC sees them), then epilogue
  and `ret` with the handler's return value.
- Snapshot blob: `uint32_t` words; per snapshot `pcIndex, nframes, nentries`,
  then frames `closureConst, pc, baseOffset`, then entries
  `slot << 16 | kind << 12 | loc`. kinds: 0 CONST (loc = consts index),
  1 PRI (loc 0 nil / 1 false / 2 true), 2 GPR_PTR (box as object), 3 GPR_INT
  (int32 → double), 4 XMM_NUM, 5 SPILL_PTR, 6 SPILL_INT, 7 SPILL_NUM
  (loc = spill index, address `spill + 8*loc`), 8 SUNK (Phase 4). GPR/XMM loc
  = register number. `pcIndex` is the instruction the interpreter executes
  next. `traceExit` writes the slots to `base[]` (base = saved r14), rebuilds
  `G.frames` from the frame list, sets `G.top`, stores the pc into the frame.
- `asm.assemble(J, ctx) -> {code=string, loop=offset|nil, consts={…},
  snap={uint32…}, nexit=n}` or `nil, reason`; ctx = `{layout=, exitState=,
  exitHandler=, helpers={name→address}}`; code is position independent
  (external addresses via `movabs`). Addresses travel as `{hi, lo}` 32-bit
  halves.
- Loop entry: the trace starts at the loop body (the target the loop op jumps
  to). The loop op is patched to its `J*` form (`JFORL`, `JLOOP`, `JITERL`)
  with `d = traceno`; the J-handler runs the original loop semantics and, when
  it would jump back, calls `traceEnter(traceno, base)` which runs the trace
  and resumes the interpreter at the restored frame/pc.
- Side traces: each exit has a counter; at `LJ_HOTEXIT=10` the recorder starts
  a side trace from that snapshot. The side trace **inherits** the parent
  snapshot's live values exactly as `lj_snap_replay` does: for each snapshot
  entry the recorder emits one plain `SLOAD` at the trace head flagged
  `J.inherit[ref] = {kind, loc}` (a constant entry becomes a constant ref); the
  kind/location is the parent's location at the exit — GPR, XMM or a spill
  slot of the shared frame. Slots absent from the snapshot are SLOADed from
  the Lua stack on first use as before. The backend starts those values at the
  parent's locations: after allocation, its head shuffles each inherited value
  from the parent register/spill slot to the location the side trace chose
  (parallel-copy order; a cycle is broken with `r10`/`r11`, `xmm14`/`xmm15` or
  a fresh spill slot), then the body runs. The side trace's own snapshots name
  the side trace's locations, and its entry snapshot writes every inherited
  slot back (the parent's restore stores are skipped on a direct transfer).
  When installed, the parent exit's 5-byte stub prefix is patched to
  `jmp side_body` — no stub, no stores, no C call. Only an exit snapshot with
  more than one frame (which a direct transfer cannot express) keeps the C
  fallback stub: it saves ExitState, calls `traceExitToSide` (which restores
  the snapshot and returns BASE), unwinds the parent frame and enters the side
  trace through its normal prologue.
- A LINK stores the final snapshot's slots (boxed) to the Lua stack and
  tail-jumps to the target loop trace's body; the target's pre-roll SLOADs
  reload them.
- Side recording through uncompiled loop ops: in side mode a `FORL`/`LOOP`/
  `ITERL` that is not patched to a `J*` op is recorded as an ordinary branch —
  `FORL` emits its index add and range guard (exit resumes after the loop op,
  the leaving path; a recording that actually leaves aborts `forleave`),
  `ITERL` re-reads the control and guards its class so a nil control exits
  back to the ITERL itself, `LOOP` has no semantics. A patched `J*` op still
  links to its trace. `FORI` is recorded normally, so a nested loop's setup
  runs in the side trace before the J-op link.
- Flush: `traceFlushAll()` on mcode area full; never while a trace is on the C
  stack (`G.traceDepth`).

### FFI (`vm/ffi.c` ≤ 1,300 lines; `src/stdlib/ffi.lua`; LuaJIT compat unchanged)

Native API stays the default; `LJ_COMPAT=luajit` keeps `ffi.cdef` etc.

1. **Two aggregate kinds.**
   - `ffi.cstruct{…}` / `ffi.cdef` structs, `ffi.array(T, n)`: **C layout**,
     addressable, `sizeof/alignof/offsetof` defined, can be passed to C by
     pointer and retained by C. Today's `CData`/`CDataRef` semantics.
   - `ffi.struct{…}`: **value struct**. Typed fields, reference semantics like a
     table (mutable, identity), but **no address, no guaranteed layout, no
     `sizeof`/`offsetof`, no VLAs**. Stored compactly as `O_VSTRUCT` (header +
     fields as raw scalars). Passing one to a C function by value marshals into
     a C-layout temp; by pointer copies in and back out around the call, and C
     must not retain it. Because they can't be addressed by C, the JIT never
     considers them aliased by `XSTORE`, forwards every field load, and sinks
     them when they don't escape — no allocation and no memory traffic for
     temporary vectors/points in loops.
   - VLA syntax `T[?]` exists only in the LuaJIT compat layer (maps to
     `ffi.array`).
2. **Callbacks.** `ffi.callback(fnType, luaFunction)` returns a C function
   pointer from a fixed pool of 128 C trampolines per return class
   (integer/void and double), generated by macro in `vm/ffi.c`. Each
   trampoline has the signature `(uint64_t×6, double×8)` (same trick as
   today's calls: SysV puts integer and float args in disjoint registers), and
   calls `cbDispatch(slot, ints, doubles)` which converts args by `fnType` and
   runs the Lua function through `callRec`. Stack-passed args are rejected at
   `ffi.callback` time (same limit as calls). `ffi.freecallback(ptr)` returns
   the slot.
3. **Re-entrancy rules.** A callback may run while: the interpreter is inside an
   FFI call, a trace is inside a `CALLXS`, or another callback is active (any
   depth up to `LJ_MAXFRAMES`). Guarantees:
   - Callbacks push frames at `G.nframes`/`G.top`; FFI call sites (interpreter
     and trace `SYNCFRAMES`) make those correct before the call.
   - A Lua error inside a callback never `longjmp`s across foreign C frames: the
     trampoline catches it (`setjmp` in `cbDispatch`), returns zero, and the
     error is rethrown when the outermost FFI call returns to Lua.
   - Traces are not flushed while `G.traceDepth > 0`; recording may start inside
     a callback (it uses its own interpreter run and dispatch table).
4. **JIT.** `CALLXS` compiles direct calls (constant function pointer, args in
   registers per SysV); `CNEW/CNEWI` sink; `XLOAD/XSTORE` with constant
   offsets; 64-bit integer arithmetic on `I64/U64` IR types with boxes sunk.

### Build and images

- `just build` uses clang with `-O2 -fomit-frame-pointer -fno-plt`; the
  interpreter TU gets `-fno-stack-protector`. Cold C (`lib.c`, `ffi.c`, `load.c`,
  `string.c`) builds with `-Os`.
- Images: `STDLIB`, `COMPILER`, `TRACE` (loaded on first hot loop, only when
  `LJ_JIT != 0`). Debug info stripped (`debug=false`). Images are compressed
  with a small LZ77 (decoder ≤ 120 lines C in `vm/load.c`, encoder in Lua in
  `src/init.lua`); decompression happens on first load of each image.

### LOC budget (hard ceiling; `git ls-files vm src | grep -E '\.(c|h|lua)$' | xargs wc -l`)

| area | budget |
|---|---|
| `vm/` | ≤ 7,200 |
| `src/compiler` | ≤ 3,700 |
| `src/stdlib` | ≤ 3,000 |
| `src/trace` | ≤ 6,500 |
| `src/init.lua` + `src/ops.lua` | ≤ 600 |
| **total** | **≤ 21,000** |

## Phases

Each phase: implement → `just build && just test` → `just bench` gate where
listed → commit. Benchmarks: `just bench --platforms lj-int,luajit-int` and
`just bench --platforms lj,luajit`.

### Phase 0 — Demolition
Delete everything in "Removed outright". Interpreter keeps computed goto for
now. Gate: tests green; `lj` == `lj-int` behaviour.

### Phase 1 — Tail-call interpreter
Convert `interpLoop` to per-op `preserve_none`/`musttail` handlers (spec
above), move slow paths out of line, trim `Frame`, switch the build to clang,
add `FUNCF` prologue op (no-op until Phase 3). Then quickening and ICs (only
those with measured wins). Gate: `lj-int`/`luajit-int` geomean ≤ 1.15, no case
> 1.6×.

### Phase 2 — Trace pipeline MVP (numeric loops)
`vm/trace.c` (mcode, entry, exit, restore, `O_TRACE`), recording dispatch,
`record.lua` for arithmetic/compare/FOR/LOOP/MOV/K*/UGET/GGET/TGETV/TGETS
(array + HREFK)/TSETV, `ir.lua`, `fold.lua` (constants + CSE only), `dce.lua`,
`asm.lua` + `x64.lua`. Root loop traces only, no side traces, no calls.
Gate: whole suite green with `LJ_HOTLOOP=1` (every loop traced) and default;
`loops/*` and `arith/*` benches run traced (`LJ_JITLOG=1` shows no aborts).

### Phase 3 — Optimizations and coverage
`narrow.lua`, `mem.lua`, `loop.lua`; side traces + exit patching; calls and
returns (virtual frames, `RETF`, up/down-recursion as `lj_record.c`); `FUNCF`
root traces; fast functions (`ff.lua`); metamethods (`__index/__newindex`
tables and functions, arithmetic MMs); `ITERN`/`pairs`/`next`; strings
(`SNEW`, `STRREF`, concat via `CALLL`). Gate: `lj`/`luajit` geomean ≤ 1.3.

### Phase 4 — Sinking and FFI
`sink.lua`; FFI value structs (`O_VSTRUCT`), callbacks and re-entrancy rules,
`CALLXS`, `XLOAD/XSTORE`, `CNEW` sinking, I64/U64. Gate: `ffi/*` and
`gc/*` cases ≤ 1.3× LuaJIT; new tests `tests/ffi_callback.test.lua`
(nested callbacks, callback from a traced FFI call, error in callback,
GC during callback) green, also under `just test-gcstress`.

### Phase 5 — Tuning to the gates
Profile the worst cases (`perf record`, `LJ_JITLOG=1`), fix in the order:
aborts → exits → codegen. Images compressed; size gate. Final gates: Goals §1
and §4.

## Status

| phase | state | measured |
|---|---|---|
| 0 demolition | done | 13.0k lines after removal |
| 1 tail-call interpreter | done (+ tuning) | full set `lj-int/luajit-int` 1.045 before tuning; quick set 1.14 → 1.065 |
| 2 trace MVP | done | numeric/table loops traced; 0 JIT mismatches over the catalog |
| 3 opt + coverage | loop/narrow/mem done; calls, tables, side traces, fast functions in progress | full `lj/luajit` 1.85 (1.60 excl. ffi) before coverage work |
| 4 sinking + FFI | FFI value structs, callbacks, re-entrancy done; JIT: CALLXS, cdata XLOAD/XSTORE, I64/U64, constructors, ffi.copy/fill/string, callback guard | struct/union aggregate *field* views and value-struct pointer params abort to the interpreter (correctness first); sink pending |
| 5 tuning | pattern matcher: strings `lj-int/luajit-int` 1.04 → 0.96 | |

Call recording: loop and side traces inline Lua calls (frames, returns, vararg
layouts, multi-frame exits) and record upvalues and closures.  Function-entry
root traces are opt-in (`LJ_HOTCALL=1`): a root trace that calls another Lua
function can still leave the restored frame list inconsistent, so they stay
disabled by default until that is fixed.  Closure creation and `UCLO` are
recorded only in the trace's start frame (an inlined callee has no interpreter
frame slots to bind or close); a captured local written after `FNEW` and before
`UCLO` in the same iteration is not mirrored into the open cell.

## Agent rules
- One phase slice per agent; the slice names its files. Do not edit files
  outside the slice except to fix a compile error they cause.
- Read the referenced LuaJIT file for the mechanism, then write the minimal lj
  version. No speculative generality, no feature flags beyond those listed.
- Never weaken or delete a test to get green unless this plan lists it for
  deletion. A failing test is investigated: reproduce with the smallest Lua
  snippet, fix the cause.
- If stuck on the same failure after three attempts, stop and report the
  minimal repro, what was tried, and the hypothesis.
- Run `just build && just test` before reporting done; report the bench numbers
  when the phase has a gate.
