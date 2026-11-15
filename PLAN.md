# lj rewrite plan: smaller codebase, three-tier execution

## Context

The user wants a full analysis of lj and a repo-root `PLAN.md` for a rewrite with two goals: **far fewer lines of code**, and **LuaJIT-level speed in most cases**. The interpreter must be tiny C, not hand-tuned, and must beat PUC-Rio Lua 5.4.

**Execution of this approval:** write this document verbatim to `./PLAN.md` at the repo root. Everything below `## Findings` is the content PLAN.md carries. The rewrite then follows PLAN.md phase by phase.

Owner direction (binding; PLAN.md must keep it verbatim in spirit):
1. Keep the interpreter fast but simple; no assembly. Most hot code should end up in compiled form, so most of the effort goes into the optimizing tiers.
2. The JIT is a simple **method JIT** that only goes after the biggest wins; no tracing JIT.
3. Self-hosted: C holds only the bytecode VM, the GC, and the natives that cannot be written in Lua. The stdlib, compiler, optimizer and JIT are Lua, to keep the audited C surface small.
4. The JIT is written in lj itself, so it speeds up its own runtime.
5. Support neither a `debug` library nor LuaJIT's `jit` library.
6. **RBO (runtime bytecode optimization)** is a tier that rewrites hot bytecode into specialized, unsafe micro-op bytecode. It emits no machine code and is present on **every** platform. Tier path: Interpreter → RBO → JIT (machine code; x86-64 SysV only).
7. The GC must beat LuaJIT 2.1's (non-generational incremental mark-sweep) and stay small.
8. Any number of opcodes and specialized or fused bytecodes is allowed.
9. Platforms: x86-64 SysV (Linux, macOS) is the only maintained target. Other platforms work only to the extent the portable C compiles; there are no per-platform units, lanes or CI.
10. FFI: keep both surfaces. The native API is the default, and it should be simpler. The LuaJIT API (`ffi.cdef`, …) is reachable only through a compat switch.
11. Keep all lj syntax extensions as compile-time rewrites. Drop the `NEWREC` opcode: a struct constructor call becomes an ordinary `__call` with a table.

## Findings

### Size (tracked `.c/.h/.lua`, excluding `target/`)

| area | files | LOC | notes |
|---|---|---|---|
| `vm/` C | 50 | 12,149 | `interp.c` 1752, `cdata.c` 1028, `libs.c` 688, `gc_mark.c` 685, `bytecode.c` 623 |
| `src/compiler` | 19 | 6,063 | `optimize.lua` 1409 (peephole fusion only), `parser.lua` 1020 |
| `src/jit` + `src/asm` | 33 | 8,238 | `luainline` (analysis+emit) 1037 lines match a single `p:add(q):dot(q)` idiom |
| `src/stdlib` | 18 | 4,086 | `ffi_cdef` 1506 + `ffi_compat` 391 = 46% |
| `src/init.lua`, `platform.lua`, `util.lua` | 3 | 779 | 10-target matrix, 2 implemented |
| **total** | | **31,315** | plus `tests/` 25.7k, `benchmarks/` 7.6k, `FFI_PLAN.md` 2.2k |

### Performance (benchmarks/web/data/runs/20261027T183343Z.json, commit 018ddf5)

| comparison | result |
|---|---|
| lj (JIT) vs LuaJIT, geomean of per-unit time | **2.73× slower**; 39/239 variants within 10% |
| lj-int vs Lua 5.4 | geomean 0.91 (slightly faster), but slower on 65/157 variants |
| worst lj/LuaJIT | `syntax/compound/field-effect` 27×, `ffi/64bit/tonumber` 34×, `ffi/call/return-ptr` 26×, `ffi/array/alloc-raw` 23×, `ffi/struct/nested-read` 22×, `loops/generic/closure-iter` 20×, `jit/generic-for/ipairs` 15×, `tables/hash/lookup-miss` 8×, `strings/byte/full-scan` 9× |
| worst lj-int/Lua 5.4 | `strings/pattern/match-capture` 3.4×, `tables/unpack/select` 2.5×, bit ops 1.6–2.0×, compares 1.4–1.6× |

### Root causes (with code evidence)

**Interpreter (`vm/interp.c`)**
- Every frame is a fixed 256-slot window (`REGS`, `vm/value.h:14`). Each call bumps `stackTop += REGS`, clears every register (`interp.c:852-856`), and copies arguments into the new frame. `R[0]` is spent on the globals table.
- A call stores roughly 12 `CallState` fields plus an `ErrFrame` and two `openLists[]` cells (`interp.c:836-872`). The `TFORCALL` handler duplicates this whole block (`:926-961`).
- Comparisons write a boolean register and then `JF` tests it (`CMPLT` macro `:672`). There is no fused compare-and-branch.
- Nearly every handler pays `curEf->ip = i` (a traceback store per op). `profExec` is part of `NEXT()` (`:580`).
- `BITOP` calls the out-of-line `cdataToI64` twice even when both operands are plain numbers (`:645`).
- 82 opcodes, 42 of them fusions. Several only exist for specific benchmark shapes: `MULKMODADDLOOP`, `MULSETTABLOOP`, `FIELDADD`, `NEWTAB2`, `TYPEEQ` (`vm/bytecode.h:45-93`). The opcode numbering is hand-mirrored in 4 places (`bytecode.h`, `src/compiler/opcodes.lua`, `src/jit/opcode.lua`, `vm/prof.c`).
- The field IC is a global 4096-entry direct-mapped table keyed by pc (`fieldIC`, 64 KiB, bigger than L1).
- `getmeta` has no metamethod-absence cache, so every metatable probe is a hash lookup.

**JIT (`src/jit`, `vm/jit*.c`)**
- The Lua JIT reads VM structs through raw offsets hard-coded in Lua (`reflect.lua`; Proto 16/20/…/104, Table 20/24/32/40/112). Any struct edit silently miscompiles.
- Compiled code runs in its own C-stack frame (`R[r]` at `[rbp-(40+8*(r+1))]`). Every generic call goes through `jitRtCall`, which copies arguments into C arrays (`vm/jitcall.c:229`). Bailouts copy the whole register file (`jitRtResume` → `runResume`). Regions copy registers in and out and need `jitRtRegionCaptured`/`Refresh` upvalue patches.
- There is no register allocation: every op stores a boxed result. Type facts reset at every jump target (`emit/ops.lua` `numericReg`).
- `GETFIELD` calls `newStr` (allocate + hash + intern) on **every execution**, because constant keys are raw bytes in the code page (`emit/tables.lua`, `loadKeyConst`).
- Functions that contain a generic `for` never compile, because `TFORCALL`/`JNIL` are rejected (`src/jit/init.lua:37-41`).
- About 30 `LJ_NO*` bisection env knobs, plus 1037 lines of `luainline` written for one idiom, plus four overlapping specializations (devirt, metaFast, seal, sink).

**GC (`vm/gc.c`, `vm/gc_mark.c`)**
- Stop-the-world, non-generational, no barrier (`gcSet` is a plain store).
- Every collection marks up to 1M stack slots and scans the C stack word by word. Membership is tested through a per-block bitmap plus a hash.

**FFI (`vm/ffi*.c`, `vm/cdata.c`, `src/stdlib/ffi*.lua`)**
- Each call builds a 2328-byte `CallArgs`, then `ffiSplitArgs` re-splits it (`vm/ffi.h:61`, `ffi_core.c:121-210`).
- There are 5 ABI units. On x86-64 Linux only `ffi_sysv64.c` (106 lines) is reachable.
- Struct field access is a linear scan with no IC (`cdata.c:443-453`).
- The compat front-end re-computes the C layout in Lua and then asserts it matches the VM (`ffi_cdef.lua:459-548`).

**Compiler (`src/compiler`)**
- Single-pass AST codegen with no expression descriptors, so comparisons materialize booleans.
- `optimize.lua` (1409 lines, 19 env knobs) emits superinstructions, and those are turned off whenever the JIT is active (`optimize.lua:398-425`). As a result, the interpreter and the JIT run different bytecode.

**Tests:** 64 files. At least 13 pin implementation details: bytecode hashes, opcode numbers, JIT code hashes, write spans, fusion names.

## Target architecture

```mermaid
flowchart LR
  SRC[source] --> C[compiler Lua] --> BC[baseline bytecode]
  BC --> I[T0 interpreter C<br/>quickening + feedback]
  I -- hot >= LJ_HOT --> R[T1 RBO Lua optimizer<br/>typed micro-op bytecode]
  R --> I2[same C dispatch loop<br/>runs RBO code]
  I2 -- hot >= LJ_HOT2 --> J[T2 JIT Lua<br/>x86-64 SysV only]
  J --> M[machine code<br/>same frames as interpreter]
  I2 -- guard fail: deopt via pc map --> I
  M -- guard fail: return to RBO pc --> I2
```

### Core invariants (the source of simplicity)
- **One frame layout for every tier.** Interpreter, RBO code and machine code all keep Lua registers in the shared Lua stack at `base[r]`. Machine code may *cache* numbers in XMM registers, but every write also stores to the stack slot (write-through). That makes deopt a pc switch, lets the GC scan the stack precisely, and means a `longjmp` needs no JIT bookkeeping.
- **RBO code is the JIT's input IR.** All analysis (type inference, guard hoisting, specialization, inlining) is written once in `src/opt`. The JIT only translates installed RBO micro-ops to x86-64 templates and adds write-through XMM caching in innermost loops.
- **Deopt chain.** A failing guard in machine code returns to the interpreter *at the same RBO pc*. The interpreter re-runs that guard, which fails again, and deopts to baseline through `rbo->map`. There is exactly one deopt mechanism.
- **One opcode table.** `src/ops.lua` defines every opcode, its operand modes and flags. The C header `vm/target/ops.h` is generated from it, and the verifier, disassembler, optimizer and JIT all read it.
- **No hard-coded layouts in Lua.** The VM exports `vm.layout` (built from `offsetof`) and `vm.rt` (helper addresses) to the optimizer/JIT image only.

### Values and objects (`vm/lj.h`)
- Keep NaN-boxing exactly as in `vm/value.h:25-104` (`QNAN`, `SIGN`, `NIL/FALSE/TRUE`, `NUM_CANON_NAN`). All numbers are doubles, with no integer subtype.
- GC header: `typedef struct { uint8_t kind, mark, flags, extra; uint32_t aux; } GCHead;` (8 bytes). There is no `gcNext`, because pages enumerate their objects. `flags` bit `GCF_REMEMBERED`.
- Kinds: `O_FREE=0, O_STR, O_TAB, O_CLO, O_NAT, O_PRO, O_UPV, O_FFN, O_CT, O_CD, O_CDV`. `O_FREE` must stay 0 so that a zeroed slot is a free slot.
- `Str { GCHead; uint32_t len, hash; char data[]; }`: bytes are inline, and allocation is size-classed up to 256 B, beyond which the large-object path is used. Hash: 64-bit multiply-mix over 8-byte `memcpy` words plus tail bytes, folded to 32 bits. This replaces the byte-at-a-time FNV in `vm/strings.c`.
- `Table { GCHead; uint8_t tflags /*TB_SEALED=1,TB_FROZEN=2*/, mmabsent; uint32_t asize, acap, hmask, hcount; Value *arr; Node *node; struct Table *meta; }`, with `Node { Value key, val; }` using open addressing and linear probing as today (`vm/tables.h:53`).
  - `mmabsent` caches metamethod absence on a metatable. Bits: `MMB_INDEX=1, MMB_NEWINDEX=2, MMB_CALL=4, MMB_EQ=8, MMB_LEN=16, MMB_ARITH=32, MMB_CONCAT=64, MMB_CMP=128`.
  - The cache is reset to 0 whenever a string key starting with `__` is stored into that table.
- `Proto { GCHead; uint8_t numparams, isvararg, framesize, pflags; uint16_t nupvals; uint32_t nk, ncode, ncallsites; int16_t *uvdesc; Value *k; uint32_t *code, *hint, *lines, *cols; Str *name; Value *cfb; int32_t hot; uint8_t recompiles; struct Rbo *rbo, *rboOld; }`.
  - `pflags`: `PF_NOOPT=1` (never optimize again), `PF_HASFNEW=2`.
  - `cfb` is call-site feedback: one `Value` per call site. It holds `NIL` until first observed, then the callee, and becomes `FALSE` when polymorphic.
- `Rbo { uint32_t *code, *hint; uint32_t ncode; uint32_t *map /*rbo pc -> baseline pc | inline info*/; Value *xk; uint32_t nxk; uint8_t framesize; uint32_t deopts; uint32_t nosr; uint32_t *osr /*pairs basePc,rboPc*/; void *mcode; void **mosr /*per osr entry, machine address or NULL*/; struct Rbo *prev; }`.
- `Closure { GCHead; Proto *p; Upval *uv[]; }`. `Upval { GCHead; Value *v; Value closed; struct Upval *next; }`: open upvalues sit in **one** list `G.openupval`, sorted by stack address descending, as in PUC Lua.
- `Frame { Closure *cl; const uint32_t *pc; Value *base; int32_t nres; uint8_t inrbo; }`. Frames live in their own array `G.frames[LJ_MAXFRAMES=65536]`, separate from the value stack `G.stack[LJ_STACK=1<<20]`.

### Baseline ISA (`src/ops.lua`)
Instructions are 32-bit: `op:8 a:8 b:8 c:8` or `op:8 a:8 d:16`. Jumps encode `d - 0x8000`, relative to the next instruction. Constants: `d` is a 16-bit K index, `c` is 8-bit. The compiler falls back to the register form when an index exceeds 8 bits.

| group | ops |
|---|---|
| move/const | `MOV a d`, `KGET a d` (any K), `KSHORT a d` (int16), `KPRI a d` (0 nil 1 false 2 true), `KNIL a d` (R[a..d]=nil) |
| unary | `NOT`, `UNM`, `LEN`, `BNOT` (`a d`) |
| arith | `ADDVV SUBVV MULVV DIVVV MODVV POWVV IDIVVV` (`a b c`); `ADDVK SUBVK MULVK DIVVK MODVK POWVK IDIVVK` (c = number K); `SUBKV DIVKV` (b = number K). Commutative K-left forms are swapped to VK by the compiler. |
| bit | `BANDVV BORVV BXORVV SHLVV SHRVV SARVV` and `…VK`. The number→int64 conversion is inlined for plain numbers; cdata goes to the slow path. |
| concat | `CAT a b c`: R[a] = R[b] .. … .. R[c], concatenating the whole range in one allocation |
| compare+branch | `ISLT ISGE ISLE ISGT ISEQV ISNEV` (`a d` regs), `ISEQK ISNEK` (d = str/num K), `ISEQP ISNEP` (d primitive), `ISLTK ISGEK ISLEK ISGTK` (d = num K), `IST ISF` (`d`), `ISTC ISFC` (`a d`: copy R[d] to R[a] and test). Each is always followed by `JMP`: when the condition holds the JMP is taken, otherwise it is skipped. |
| jumps/loops | `JMP a d`, `LOOP a d` (while/repeat header: hot count + OSR point only), `FORI a d`, `FORL a d` (R[a] idx, R[a+1] limit, R[a+2] step, R[a+3] visible), `ISNEXT a d`, `ITERC a b c`, `ITERL a d` (LuaJIT generic-for layout: R[a-3] f, R[a-2] s, R[a-1] ctrl, visible from R[a]) |
| tables | `TNEW a b c` (b array hint, c log2 hash hint), `GGET a d`, `GSET a d`, `TGETV TGETS TGETI` (`a b c`: R[a]=R[b][R[c] / K[c] str / c int]), `TSETV TSETS TSETI` (`a b c`: R[b][…]=R[a]), `SELF a b c`, `SETLIST a b c` (R[a][K[c]+i]=R[a+1+i], b-1 values, 0 = to top) |
| upvalues/closures | `UGET a d`, `USET a d`, `UCLO a`, `FNEW a d` |
| calls | `CALL a b c` (args R[a+1..], b-1 count / 0 = to top; results at R[a..], c-1 / 0 = multret), `CALLT a b`, `RET a d`, `RET0`, `RET1 a`, `VARG a b`, `VARGT a` (named `...xs` table with `.n`) |
| runtime-only (rejected in images) | `ITERN a b c` (next over table, ctrl = internal index), `ITERI a b c` (ipairs) |

`ISNEXT` runs once per loop entry. If `R[a-3] == G.nextFn && isTable(R[a-2]) && isNil(R[a-1])`, it rewrites its target `ITERC` in place to `ITERN`. If `R[a-3] == G.ipairsAux`, it rewrites it to `ITERI`. In both cases it then jumps to the target. The rewrite is permanent; on a later mismatch, ITERN/ITERI run the generic ITERC path for that execution.

### T0 interpreter (`vm/interp.c`, target ≤ 1,100 lines)
- Computed-goto dispatch over `uint32_t` words. `NEXT` = `ins=*pc++; a=(ins>>8)&255; goto *disp[ins&255]`. There is no profiling hook.
- **Arguments in place:** the callee base is `&R[a+1]`, so there is no argument copy. Only `R[nargs..numparams-1]` are nil-filled. Vararg functions move their fixed params above the actuals (PUC 5.1 scheme). Results are copied to `R[a..]`.
- `SAVEPC()` (`G.frame->pc = pc`) runs only inside out-of-line slow paths and before calls. Tracebacks read `Frame.pc` and `Proto.lines/cols`, and the message format stays `file:line:col: message`.
- **Inline caches through `p->hint[pc]`** (one `uint32_t` per instruction):
  - low 24 bits = IC payload; high 8 bits = observed result-type mask `T_NIL=1,T_BOOL=2,T_NUM=4,T_STR=8,T_TAB=16,T_FUN=32,T_NAT=64,T_CD=128`.
  - `TGETS/TSETS/GGET/GSET/SELF`: payload = node slot + 1. Hit test: `slot <= t->hmask && t->node[slot].key == K`. On a cdata receiver the payload is `0x800000 | (field+1)`, with the hit test `fieldIndex < ct->nfields && ct->fields[i].name == key`.
  - Type bits are recorded only when missing (`if (!(h & tb)) hint[pc] = h | tb;`) for `TGET*`, `GGET`, `UGET`, `VARG`, `ITERC`/`ITERN`/`ITERI` results and fixed-1-result `CALL`.
  - Arithmetic and compare ops set `0x80000000`, "saw non-number", **only in their slow path**.
- **Call feedback:** at load time `load.c` numbers the `CALL`/`CALLT`/`ITERC` sites into the CALL hint payload and allocates `p->cfb[ncallsites]`. CALL then does `if (cfb[i] != fn) cfb[i] = isNil(cfb[i]) ? fn : FALSE;`.
- **Tiering:** function entry, `FORL`, `ITERL` and `LOOP` do `if (--p->hot <= 0) tierUp(...)`. `tierUp` resets `p->hot` to the next threshold.
  - With an `Rbo`, function entry starts in `rbo->code` (`Frame.inrbo=1`), and back-edges OSR through `rbo->osr`.
  - With `rbo->mcode`, function entry calls machine code, and back-edges in RBO code OSR through `rbo->mosr`.
- Errors keep `setjmp/longjmp` (`vm/error.c` pattern). `pcall` saves the frame index and top, and on error closes upvalues above the saved base.
- C recursion only happens for natives, metamethods and `pcall`. The `LJ_MAX_CCALL` limit keeps its current value from `vm/call.h`.

### T1 RBO (`src/opt/*.lua` + RBO handlers in `vm/interp.c`)
Micro-ops are flagged `rbo=true` in `src/ops.lua`. The image verifier rejects them; only `vm.install` accepts them.

| class | micro-ops |
|---|---|
| guards (fail → deopt via `rbo->map`) | `GNUM a`, `GNUM2 a b c` (three regs; `b=c=a` allowed), `GSTR a`, `GTAB a`, `GNOMT a` (table without metatable), `GVAL a d` (R[a] identical to XK[d]), `GFUN a d` (closure whose proto == proto of XK[d]), `GCT a d` (cdata with ctype == XK[d]) |
| unchecked numeric | `FADD FSUB FMUL FDIV FMOD FPOW` (`a b c`), `FADDK FSUBK FMULK FDIVK FMODK FSUBKV FDIVKV`, `FUNM`, `FLT FGE FLE FGT FEQ FNE` + `…K` (paired with JMP) |
| typed tables | `TGETA a b c`/`TSETA` (known table, number key, array-part fast path, generic slow path), `TGETH`/`TSETH` (known table, string K, hint IC), `CDGET a b c`/`CDSET` (known ctype, XK[c] = field descriptor {offset,type}) |
| calls | `CALLL a b c` (callee proven closure), `INTR a b c` (c = intrinsic id, args laid out as in CALL) |
| fused (2-word allowed) | `GCALL` = GGET+CALL on the same `a`, `TGETH2` = chained `TGETH` through `a`, `MOV2` |

Intrinsic ids, matched by native/FFun identity through `vm.natives`:
`0 string.byte(s,i)`, `1 math.floor`, `2 math.ceil`, `3 math.sqrt`, `4 math.abs`, `5 math.min (2 args)`, `6 math.max (2 args)`, `7 type`, `8 string.sub(s,i,j)`, `9 select('#',…)`.

Optimizer pipeline (`src/opt/init.lua` drives these in order):
1. `decode.lua`: read `vm.code/vm.hints/vm.k/vm.proto/vm.cfb` into `{op,a,b,c,d}` arrays. Build basic blocks and natural loops; headers are targets of `FORL/ITERL` back-edges and `LOOP` ops.
2. `types.lua`: forward dataflow over registers with an 8-bit type-mask lattice (join = OR). Seeds are KGET/KSHORT/KPRI constants, `FORI` slots (NUM), and loads whose hint mask is exactly one bit (speculate, insert a guard after the load). Arithmetic/compare ops whose hint lacks the non-number bit speculate NUM operands, inserting `GNUM`/`GNUM2` before the op. Params start as ANY.
3. `hoist.lua`: in innermost-first order, move guards on registers that the loop never writes, or only writes with NUM-producing ops while guarded NUM at entry, into a **preheader** placed before the loop body. Delete the in-loop duplicates. The preheader maps to the baseline loop-body-start pc, and `osr` records `(baseline body-start pc → preheader rbo pc)`.
4. `lower.lua`: rewrite ops by proven types (NUM arith → F-ops; TAB+string-K → TGETH/TSETH; TAB+NUM key → TGETA/TSETA; monomorphic `cfb` closure → `GFUN`+`CALLL`; known intrinsic → `GVAL`+`INTR`; cdata hint with a single ctype → `GCT`+`CDGET/CDSET`). Every other op is copied verbatim; baseline ops remain valid inside RBO code.
5. `inline.lua` (Phase 7): inline a monomorphic `CALLL` callee when it has no `CALL/CALLT/FNEW/VARG/VARGT/USET/UCLO`, is non-vararg, has ≤ 40 ops and has exactly fixed results. The callee's register r becomes caller register `a+1+r`, which is exactly where a real call's frame would sit. `RET` becomes `MOV`s into `R[a..]` plus a `JMP`. Callee guards map with inline info (`map` high bits: `1<<31 | calleePc<<8 | a`), and deopt reconstructs the callee `Frame` at `base+a+1`. One level only; `Rbo.framesize = max(caller, a+1+callee.framesize)`.
6. `fuse.lua`: exactly the three patterns above. A new pattern is accepted only with a catalog benchmark showing ≥5% gain and no variant regressing by more than 2%.
7. `emit.lua`: encode words and fill `map` (one entry per RBO instruction: the baseline pc whose pre-state equals this instruction's pre-state), `xk`, `osr`, `framesize`. Then call `vm.install(fn, code, map, xk, osr, framesize)`.

Install rules in C (`vm/lib.c` `nativeVmInstall`):
- Run the generic verifier with RBO ops allowed, plus `map` entries < `ncode` and xk indexes < `nxk`.
- A previous `Rbo` moves to `rboOld` (a `prev` chain) and is freed only when the proto is swept, because live frames may still point into it.

Deopt: a guard failure does `rbo->deopts++` and switches the frame to baseline at `map[pc]`, reconstructing the frame first if it is an inline entry. When `deopts > 32`, the interpreter clears `p->rbo` (keeping it on `rboOld`) and increments `recompiles`. It then sets `p->hot = threshold << recompiles`; after 3 recompiles it sets `PF_NOOPT`.

### T2 JIT (`src/jit/*.lua` + `vm/jit.c`, x86-64 SysV only, `#if LJ_JIT`)

#### JIT contract (normative: the templates and `vm/jit.c` are written against it)

R1. `LJ_JIT` is 1 only on x86-64 SysV (Linux, macOS); elsewhere `main.c` clamps `LJ_TIER` to 1. `vm.jit` is true iff `LJ_JIT` and the runtime tier is 2.

R2. The compilation unit is a closure with an installed `Rbo`. The second hot counter is `Proto.hot`: tier 1 re-arms it to `LJ_HOT2` (default 2000) after a successful install and every RBO back-edge counts it down (`LOOP`, `FORL`, `ITERL` while the frame runs RBO code). `PF_NOLATCH` (`pflags` bit 3) means "a back-edge has nothing to do"; it is set when the Rbo is installed below tier 2 and by the tier-2 attempt, so an interpreted RBO back-edge is one flag test.

R3. When the counter reaches 0 the latch calls `tierUp(p, pc)`; with `p->rbo` installed, `LJ_JIT`, tier 2, no `mcode`, no `nojit` and no hook already running (`G.tierBusy`), `tierUp` calls the hook registered with `vm.onjit(handler)` once, under the tier-1 discipline: `setjmp` around `callBound`, `G.tierBusy = 1`, `G.top`/`G.frame`/`G.nframes`/`G.callDepth`/scratch restored, `G.feedback` cleared. `handler(fn)` receives the closure, reads its Rbo, emits code and calls `vm.mcode`; it may call `vm.log(s)` for a decline reason.

R4. After the attempt `Proto.hot = 1 << 30` and `PF_NOLATCH` is set, so the counter never fires again for that Rbo and `Rbo.mcode != NULL` implies the attempt is finished. A failure also sets `rbo->nojit` (never retried; the frames keep running RBO code). `LJ_JITLOG` prints `jit ok` / `jit fail <chunk>:<line> [error | no hook | reason]` once; `<chunk>:<line>` are `Proto.name` and `Proto.lines[at]`.

R5. Inputs: `vm.rbo(fn)` (phase-5 shape: `code`, `map`, `hint`, `xk` 1-based so Lua index i is `XK[i]`, `osr` flat pairs, `framesize`, `deopts`, `prev`), `vm.k(fn)` (`K[1..nk]`) and `vm.proto(fn)`. Values are never embedded in machine code: K and XK operands are loaded from `Proto.k`/`Rbo.xk` at run time (both are GC roots).

R6. `vm.layout` is a name -> number table built from `offsetof`/`sizeof` and integer constants, so no Lua module hard-codes a layout number. Units are bytes except `LJ_MAXFRAMES`, kinds, flags and enum values. Keys published: `Value.size`, `LJ_MAXFRAMES`, `TB_SEALED`, `TB_FROZEN`, `PF_NOOPT`, `PF_NOLATCH`, `O_FREE`, `O_STR`, `O_TAB`, `O_CLO`, `O_CD`, `O_CDV`, `A_ADD`..`A_POW`, `CMP_LT`..`CMP_NE`, `BIT_BAND`..`BIT_SAR`, `GCHead.kind/.mark`, `Str.len/.data`, `Table.tflags/.asize/.acap/.hmask/.arr/.node/.meta`, `Node.key/.val/.size`, `Closure.p/.uv`, `Proto.numparams/.isvararg/.framesize/.pflags/.k/.rbo`, `Rbo.code/.hint/.framesize/.mcode/.xk`, `Frame.cl/.pc/.base/.func/.nres/.inrbo/.framesize/.rbo/.size`, `Upval.v/.closed`, `G.stack`, `G.stackend` (byte offset of `stack[0]` from `&G` and of its one-past-end), `G.top`, `G.frames`, `G.nframes`, `G.frame`, `G.globals`, `G.nextFn`, `G.ipairsAux`, `G.intrFns`. The seven NaN-boxed patterns (`Value.qnan`, `.sign`, `.objtag`, `.payl`, `.nil`, `.false`, `.true`) are 16-digit lowercase hex strings because they cannot be Lua numbers; every other value is a number. `X.size` is `sizeof(X)` where published (`Node`, `Frame`), and `GCHead.*` are offsets inside every object.

R7. `vm.rt` is a name -> address table; every address is the absolute virtual address of the C symbol as a Lua number, so a template emits `mov rax, imm64; call rax`. Calls use the SysV C ABI (integer/pointer args rdi, rsi, rdx, rcx, r8, r9; doubles in xmm0/xmm1; `Value` is integer-class). Entries and signatures: `arith` `Value arithSlow(Proto*, uint32_t i, int kind, Value, Value)` (kind `A_*`), `bit` `Value bitSlow(Proto*, uint32_t, int op, Value, Value)` (op `BIT_*`), `bitResult` `Value bitResult(Value, Value, int64_t)` (boxes an inline-computed bit result), `cmp` `int cmpSlow(int op, Value, Value)` (`CMP_*`), `concat` `Value concatRange(Proto*, uint32_t hint, Value *base, uint32_t b, uint32_t c)`, `len` `Value lenValue(Value)`, `getIndex`/`setIndex` `Value getIndex(Value t, Value k)` / `void setIndex(Value, Value, Value)`, `getStr`/`setStr` `Value getStrHintSlow(Proto*, uint32_t *hint, uint32_t i, Value t, Value key)` / `void setStrHintSlow(Proto*, uint32_t *hint, uint32_t i, Value t, Value key, Value v)`, `mod` `double modDouble(double, double)`, `pow` `double pow(double, double)`, `toNum` `double toNum(Value, const char *what)`, `fori` `int ljRtFori(Value *base, uint32_t a)` (coerces `R[a..a+2]`, stores `R[a+3]`, 1 when the loop runs), `unm` `Value ljRtUnm(Value)`, `setList` `void ljRtSetList(GState*, Value *base, uint32_t a, uint32_t c, int n)`, `varg` `void ljRtVarg(GState*, Value *base, uint32_t a, uint32_t b)` (`b = 0` sets `G.top`), `itern`/`iteri` `int ljRtItern(GState*, Value *base, uint32_t a)` (0 = not the specialized shape and nothing written, 1 = stepped with a pair, 2 = iteration ended; ITERI's `getIndex` may raise), `checkTab` `Table *checkTab(Value, const char *what)`, `newTab` `Table *newTablePrealloc(uint32_t arrayHint, uint32_t hashHint)`, `fnew` `void ljRtFnew(GState*, Value *base, uint32_t a, Proto*)`, `barrier` `void gcBarrier(GCHead *parent, Value child)`, `closeUp` `void closeUpvals(Value *level)`, `intr` `int ljRboIntrinsic(int id, Value *args, int nargs, Value *ret)`, `typeName` `Value *ljObjTypeName`, `typeStrs` `Value *ljTypeStrs`, `call` `int ljRtCall(GState*, Value *base, int a, int b, int c)`, `callPrep` `void *ljRtCallPrep(GState*, Value *base, int a, int b, int c)` (pushes a compiled callee, returns its entry), `callPost` `int ljRtCallPost(GState*, Value *base, int a, int c, int status)` (completes a call that returned `status`, resumes on -1), `resume` `int ljRtResumeTop(GState*)` (interprets the top frame to completion), `epoch` `uint8_t *gcEpoch`. `tierUp` and `rboDeopt` are deliberately absent: machine code never tiers up and never deopts.

R8. Pinned registers on entry to a body: `rbx` = base, `r12` = `&G`, `r13` = `Frame->rbo->xk`, `r14` = `Frame*` (== `G.frame`), `r15` = `Value.objtag`. Callee-saved: `rbx`, `rbp`, `r12`–`r15`; `rbp` is never used. `rax`, `rcx`, `rdx`, `rsi`, `rdi`, `r8`–`r11` and every xmm register are scratch (all xmm are caller-saved in the C ABI), so after a helper call a body reloads the cache entries it will use. rsp is 16-byte aligned at every `call` inside a body.

R9. SAVEPC in machine code stores the address of the current RBO word in `Frame.pc` (`Rbo.code + 4*rpc`), i.e. "the instruction to (re)execute", before any helper that can raise and before an exit.

R10. Return protocol, `eax`: `n >= 0` means the frame returned `n` results, already written to `Frame.func` (== `base[-1]` for a non-vararg frame) with upvalues at or above `base` closed; `-1` means exit with `Frame.pc` naming the RBO word to resume, the frame still live and top. Any other negative value is a bug.

R11. Frames: a CALL template may do PLAN's compiled call itself (prove closure -> `Proto.rbo` -> `Rbo.mcode`, check `G.nframes` and `G.stackend`, fill missing parameters, write `Frame`, call the entry) or let `callPrep` push it; everything else goes to `ljRtCall`; an exited callee goes to `callPost`, never propagated, so a body never returns with a callee frame live. `G.nframes`, `G.frame` and `G.top` must end in the interpreter's convention. Because nested compiled calls consume C stack, entering machine code bounds the nesting: the per-function prologue exits to the interpreter once `G.nframes` reaches 4096, and the interpreter's `LJ_MAXFRAMES` check then raises `stack overflow`.

R12. Write-through: a register value always lives in `base[r]`; an XMM cache is an additional copy and every write stores both. XMM caches hold numbers only. A body leaves `G.top` in the interpreter's convention and never invents one at an exit; `resume` does not touch it.

R13. Barriers: a store of a `Value` into an object or array slot checks `obj->mark == *epoch` and calls `barrier` before the store; a store of a string key into a table also keeps the `mmabsent`/`mmindex` invariants (`vm/table.c`).

R14. Executable memory: 1 MiB `mmap` chunks, PROT_READ|PROT_WRITE, each function page-aligned and its pages `mprotect`ed RX right after the copy, never freed; when the total reaches 64 MiB `vm.mcode` returns false, `"jit code limit"`.

R15. `vm.enter(bytes)` copies a 1..4096-byte position-independent stub into executable memory and registers it: `int enter(GState *g, Value *base, void *addr)` sets the pinned registers from `g`, `base` and `addr`, calls `addr` and returns its `eax`. C enters machine code only through it (`ljRtEnter(addr, base)`); a compiled caller does the same setup inline.

R16. `vm.mcode(fn, bytes, osrOffsets)` -> `true` | `false, err`: `fn` is a closure with a current Rbo, `bytes` is 1..1 MiB of position-independent code, `osrOffsets` has exactly `rbo->nosr` elements, each a 0-based offset into `bytes` or nil/false for "no machine entry" (`mosr[i] = NULL`, that loop stays interpreted). On success it sets `rbo->mcode` and `rbo->mosr` and returns true without switching the current frame; on any failure it returns false, err and leaves the Rbo untouched.

R17. Dispatch into machine code happens at exactly two places. (a) Function entry: a frame pushed for a proto whose Rbo has `mcode` starts at `rbo->mcode` with `base = Frame.base`; this happens inside `pushFrame`'s tiered branch, which tier 0 never takes, so an interpreted call pays nothing for it, and if the callee returns at once `popJitReturn` pops it, pads to its `nres` and leaves the caller's `Frame.pc` past the call word. (b) Back-edge: at a taken `LOOP`/`FORL`/`ITERL` whose target's `map[target]` equals `osr[2i]` for some i with `mosr[i] != NULL`, at `mosr[i]`; `mosr[i]` must be the translation of `osr[2i+1]` (the preheader) with every register in the stack and no cache, because back-edges skip the preheader while a baseline OSR after a deopt does not.

R18. After an entry returns, `eax >= 0` finishes the frame exactly as `finishFrame` does and `eax = -1` continues the interpreter's dispatch at `Frame.pc` in the same frame. Exits happen at a failed guard (`GNUM`, `GNUM2`, `GSTR`, `GTAB`, `GNOMT`, `GVAL`, `GFUN`, `GCT`, `CALLL`'s closure check, `INTR`'s identity check), and at the ops that need the interpreter's frame machinery: `CALLT` and `VARGT` (and `SETLIST` with `b = 0` if a template does not read `G.top` itself). A guard exit resumes at the same RBO pc, so the interpreter's guard handler performs the deopt through `map`; machine code never reads `map`. `CAT` calls `rt.concat` and a non-number `BIT` operand calls `rt.bit`; neither exits.

R19. A Lua error (longjmp) needs no JIT bookkeeping: frames, the value stack and `G.top` are the interpreter's, every live `Value` is in the Lua stack, and the protected call restores `nframes`/`frame`/`top`. GC needs nothing from the JIT for the same reason: no `Value` lives only in a GPR across a helper that can allocate, and XMM caches hold doubles.

#### Implementation notes
- Templates: one per RBO micro-op and one per baseline op. Generic ops do an inline type-check fast path and then call the `vm.rt` slow paths; `INTR` templates for ids 1..7 are inline (`roundsd`, `sqrtsd`, `minsd`/`maxsd`, byte load) and `intr` covers 0, 8, 9.
- Calls: the compiled-call fast path is the one in R11; natives, FFuns, interpreted closures, `__call`, `b = 0` and varargs use `ljRtCall`.
- String-key IC: `TGETH`/`TSETH`/`TGETS`/`TSETS`/`GGET`/`GSET`/`SELF`/`GCALL` read `Rbo.hint[rpc]` at run time, require `slot != 0`, `node != 0`, `slot - 1 <= hmask`, `node.key == K` and `node.val != nil` (a tombstone takes the helper), reject non-table receivers, and take `setStr` for `__index` so `mmindex` stays right; a slot is a hint, never a fact.
- Write-through XMM cache: inside each innermost loop, registers used only by F-ops/`FORL` and not captured by any nested `FNEW` (`uvdesc`) get xmm6–15 (first 10 by use count), loaded in the preheader; every write stores to the stack too, and a helper call or a callee can invalidate the slots a cache mirrors.
- `GFUN`+`CALLL`: `CALLL` already carries the closure proof inline, so the `GFUN` guard is only worth emitting when the identity is reused (the phase-7 inlined body).

### GC (`vm/gc.c`, target ≤ 550 lines)
- **Pages:** 64 KiB, aligned (`posix_memalign`), one size class per page. Classes: 16, 32, 48, 64, 80, 96, 112, 128, 160, 192, 224, 256 bytes. Objects > 256 B are malloc'd large objects, tracked in an address-sorted array.
  - Page header: `{uint8_t cls; uint8_t young; uint16_t slot; uint32_t nslots, nfree; void *free; struct Page *nextSweep;}`.
  - Page registry: an open-addressing hash of `addr>>16`.
- **Generational, sticky mark bits:** `mark == G.epoch` means marked/old; new objects get `mark = 0`.
  - Minor GC keeps the epoch, marks from roots plus the remembered set, and queues only pages with `young=1` for sweeping.
  - Major GC flips `G.epoch ^= 3` (1↔2), marks everything, and queues all pages.
  - Before any GC starts, `gcSweepAll()` finishes pending sweeps; this prevents stale-epoch garbage from looking marked.
- **Lazy sweep:** the allocator pops a queued page and sweeps it. Dead slots are those with `kind != O_FREE && mark != epoch`: free their side buffers, set `kind = O_FREE`, and push them onto the free list.
- **Barrier** `gcBarrier(GCHead *parent, Value child)`: when `parent->mark == epoch`, `child` is an unmarked object, and the parent is not yet remembered, set `GCF_REMEMBERED` and push the parent. Call sites: every table store path in `table.c`, `setmetatable`, `USET` on a closed upvalue, cdata `fin` store, and JIT/RBO `TSETA/TSETH`.
- **Roots:**
  - *Precise:* `G.stack[0..G.top)`, frames' closures, `G.globals`, the registry/interned constant arrays, `G.openupval`, the hook functions, `vm.natives`.
  - *Conservative:* the C stack only, plus registers via `setjmp`, resolved through the page registry and the large-object array. Interior pointers map to their slot start. This keeps natives free of manual root bookkeeping: `gcPushRoot/gcPopRoot` are deleted.
- After marking:
  - purge unmarked strings from the intern table;
  - resurrect unmarked cdata that have finalizers, then run their finalizers under `pcall` once the GC completes, ignoring errors.
- **Triggers:** `G.debt` counts bytes, side buffers included. Minor when `debt > max(1 MiB, live/4)`; major when `live > 2 × liveAfterLastMajor`. `collectgarbage("collect")` forces a major; `"count"` returns KiB.
- `-DLJ_GC_STRESS=1` runs a major GC on every allocation; keep the `build-gcstress` recipe.

### FFI (`vm/ffi.c` ≤ 1,200 lines; `src/stdlib/ffi.lua`; `src/stdlib/luajit/{cdef,ffi}.lua`)
**Portable call.** One C function `ffiCall(FFun*, Value *args, int n, Value *ret)`:
- Classify arguments into ≤ 6 integer and ≤ 8 floating slots, then call through a function pointer of type `R (*)(uint64_t ×6, double ×8)` with `R ∈ {uint64_t, double, float}`.
- This is correct on ABIs that allocate the integer and FP register files independently (SysV x86-64, AAPCS64, RISC-V LP64D).
- An `f32` argument is passed as a double whose low 32 bits hold the float bits.
- Small integer returns are truncated/extended by type.
- More arguments, by-value aggregates and variadics are rejected at bind time with `ffi: unsupported signature (max 6 integer + 8 float args, no varargs, no struct by value)`.
- `#if defined(_WIN32) || defined(__wasm__)`: `ffiCall` raises `ffi: foreign calls unsupported on this ABI`. This one guard is the only platform branch.

**Native API (global `ffi`, `require("ffi")` by default):**
- types: `i8 u8 i16 u16 i32 u32 i64 u64 f32 f64 bool ptr str void`
- constructors: `ffi.ptr(T)`, `ffi.array(T, n)` (replaces `ffi.arraytype` and the table-wrapping `ffi.array` in `src/stdlib/ffi.lua:58-89`), `ffi.struct(fields)`, `ffi.union(fields)`, `ffi.fn(args, ret)`
- libraries: `ffi.lib(name[, decls])`, `lib:bind(name, args, ret)`
- values: `T(init)`, `ffi.cast(T, v)`, `ffi.typeof(v)`
- layout: `ffi.sizeof`, `ffi.alignof`, `ffi.offsetof(T, field)`
- memory: `ffi.gc(cd, fn)`, `ffi.copy`, `ffi.fill`, `ffi.string`, `ffi.addr`, `ffi.istype(T, v)`
- **Removed:** `ffi.arraytype`, `ffi._ctypeof`, `ffi._ctypeinfo`, `ffi._fieldoffset`, `ffi.jitbind`, `ffi._compat_enabled`, the `LJ_FFI_COMPAT` build flag, and `NEWREC`.

Ctypes for struct/union/array/ptr are canonicalized: one interned ctype per `(kind, base, n)` / field list, held in a C-side registry table that is a GC root. Pointer-equal ctypes then mean the same type, which is what the IC and `GCT` rely on.

**LuaJIT compat:**
- `src/stdlib/luajit/cdef.lua` is the C declaration parser (from `ffi_cdef.lua`, target ≤ 900 lines). It builds ctypes **only** through the native constructors; the duplicated Lua layout engine (`ffi_cdef.lua:459-548`) is deleted.
- `src/stdlib/luajit/ffi.lua` is the LuaJIT-shaped module (≤ 250 lines).
- It is reachable as `require("ffi.luajit")` always, and as `require("ffi")` when the env var `LJ_COMPAT=luajit` is set at startup.

### Stdlib and natives
C natives (in `vm/lib.c`):

| table | natives |
|---|---|
| base | `type rawget rawset rawlen rawequal rawtostring tonumber next setmetatable getmetatable error pcall unpack select collectgarbage load loadbc` |
| string | `string.byte`, `string.char`, `string.sub`, internal `_scan` |
| table | `table.concat`, `table.new`, `table.clone`, `table.seal`, `table.freeze` |
| ffi | the natives behind the native API |

- `select` moves to C, because the Lua version packs a table per call (`src/stdlib/base.lua` `select`).
- Delete `gcinfo` and the `jit` table natives.
- `ipairs` returns the shared upvalue-free `ipairsAux`, registered with the VM through `vm.setIntrinsic("ipairsAux", fn)` at stdlib load, so ITERI can recognize it.
- `math.min`/`math.max` get a 2-argument fast path before the vararg path.
- The internal `vm` table is passed only to the opt image as its chunk argument and is never published as a global. It contains:
  - `code`, `hints`, `k`, `proto`, `cfb`, `rbo`
  - `install`, `mcode`
  - `layout`, `rt`, `natives`
  - `jit` (bool), `onhot(fn)`, `log(str)`
- Removed globals: `jit`, `gcinfo`. Kept: `lj = { version = "0.2.0" }`.

### Compiler (`src/compiler`, target ≤ 3,800 lines)
- Keep `lexer.lua`, `parser.lua`, `validate.lua`, `constants.lua` (folding/interning) and `span.lua`.
- Replace `context.lua`, `expr.lua`, `stmt.lua`, `call.lua`, `loop.lua`, `opcodes.lua`, `opcode.lua`, `codegen.lua`, `init.lua` and `optimize.lua` with:
  - `func.lua`: register allocator, scopes, upvalues, labels, constant tables, jump lists. Register stack discipline as today; max 250 registers.
  - `expr.lua`: PUC-style expression descriptors `VNIL VTRUE VFALSE VKNUM VKSTR VLOCAL VUPVAL VGLOBAL VINDEXED VRELOC VNONRELOC VCALL VVARARG VJMP`, with true/false jump lists for `and/or/not` and comparisons.
  - `stmt.lua`: statements, including `continue`, compound assignment and decorators.
  - `emit.lua`: Proto builder; encodes via `lj.ops`.
- Codegen rules:
  - Generic `for` emits `ISNEXT` before the first `ITERC`; numeric `for` uses the FORI/FORL layout.
  - While/repeat loops emit `LOOP` at the header.
  - A struct-literal call emits a normal `CALL` with a `TNEW` table.
  - A call in tail position emits `CALLT`.
- `serialize.lua`: format magic `"ljb4"`, the pooled string table (today's ljb3 layout), and debug `lines/cols` only when `debug ~= false`. Keep only the pure-Lua IEEE-754 writer; delete the ffi path and ljb2.
- `disasm.lua` is table-driven from `lj.ops` (≤ 80 lines). Delete `dump.lua`, `display.lua` and `src/util.lua`.

### Build and images
- `src/ops.lua` → `lde run -- genops vm/target/ops.h` (X-macro `OP(name, modeA, modeB, modeC, flags)` plus `OP_COUNT`).
- Four images: `stdlib.ljbc`, `compiler.ljbc`, `opt.ljbc` (src/opt) and `jit.ljbc` (src/jit). Tier 0 loads only the stdlib image, tier 1 adds the compiler image on `load()` and the opt image on the first tier-up; the JIT image is run only when `vm.jit` is true and before the opt bundle, so `require("lj.jit")` finds its preloads. Nothing at tier 0/1 decodes or retains src/jit: the heap at tier 1 matches the pre-JIT baseline.
- All images are embedded raw as C arrays in the generated `vm/target/images.c` (`const unsigned char LJ_IMG_STDLIB[]` + `_LEN`). Delete the `.incbin`/ELF/Mach-O/PE/wasm emitters, `vm/inflate.c`, and `LJ_EMBED_RAW`.
- Build: `cc -std=c11 -O2 -Wall -Wextra -Wno-array-bounds -fno-asynchronous-unwind-tables vm/*.c vm/target/images.c -lm -ldl` (`-ldl` on Linux only). The `-O2` rationale comment in the Justfile stays.
- Runtime env knobs (the complete set; all others are deleted):

| var | meaning |
|---|---|
| `LJ_TIER` | `0` interpreter only, `1` up to RBO, `2` up to JIT (default 2, clamped to 1 without `LJ_JIT`) |
| `LJ_HOT` | tier-1 threshold, default 200 |
| `LJ_HOT2` | RBO→JIT threshold, default 2000 |
| `LJ_JITLOG` | `1`: one stderr line per event: `rbo ok <chunk>:<line>`, `rbo fail <chunk>:<line> <reason>`, `jit ok …`, `jit fail …`, `deopt <chunk>:<line> rbopc=<n>` |
| `LJ_COMPAT` | `luajit` switches `require("ffi")` |

### LOC budget (hard ceiling; check with `git ls-files vm src | grep -E '\.(c|h|lua)$' | xargs wc -l`)

| area | budget |
|---|---|
| `vm/` | ≤ 6,000 |
| `src/compiler` | ≤ 3,800 |
| `src/opt` | ≤ 1,600 |
| `src/jit` (incl. assembler) | ≤ 1,800 |
| `src/stdlib` | ≤ 3,000 |
| `src/init.lua` + `src/ops.lua` | ≤ 500 |
| **total** | **≤ 16,700** (−47%) |

## Approach

Each phase leaves `just build && just test` green. Phases 3 and 4 are independent of each other and of 5–7. Phase 5 requires 2, phase 6 requires 5, and phase 7 requires 5 and 6.

### Phase 1: Demolition (interpreter-only tree, old ISA)
1. Delete the following:
   - `src/jit/`, `src/asm/`
   - `vm/jitcall.c`, `vm/jithot.c`, `vm/jitrt.c`, `vm/jit_natives.c`, `vm/jit_stub.c`, `vm/jitruntime.h`
   - `vm/prof.c`, `vm/prof.h`, `vm/inflate.c`, `vm/inflate.h` (keep `vm/scratch.c` + `scratch_impl.h` and link `scratch.c` unconditionally until phase 2 consolidation, since `jitcall.c` was the other includer)
   - `vm/ffi_aapcs64.c`, `vm/ffi_riscv64.c`, `vm/ffi_win64.c`, `vm/ffi_wasm.c`
   - `vm/build-wasm.sh`, `vm/smoke-wasm.sh`, `vm/wasm-run.sh`, `vm/build-windows.rsp`
   - `src/platform.lua`, `.github/workflows/stage0.yml`, `FFI_PLAN.md`, `tools/ffi_validate.lua`
2. Strip the JIT from the C core:
   - `vm/interp.c`: `jitEnabled`, `jitTick`, `jitHot*`, `runRegion`, `regionBail`, `JitResume`, `runResume`, `profExec`
   - `vm/value.h` Proto: `jit, region, calls, regionPc, region2, regionPc2`
   - `vm/closure.c`: the `jitOpen*`/`jitFrame*` registries
   - `vm/libs.c`: the `jit.*` and `ffi.jitbind` natives
   - `vm/vm.c`: `loadJitBundle` and the inflate path
   - `vm/gc_mark.c`: marking of the removed Proto JIT fields and the JIT root registries; `vm/libs.c` `LJ_FFI_COMPAT` gates stay until phase 4
   - Done when `grep -rni 'jit\|prof' vm/*.c vm/*.h` prints nothing (stale comments removed too)
   - `src/stdlib/init.lua`: delete `jit = raw.jit`; `src/stdlib/base.lua` comment about `jit.version`
3. `src/init.lua`: delete `embed-jit` and compression. `writeImage` emits only C arrays into `vm/target/images.c`.
4. Justfile:
   - Delete every cross/wasm/windows/android/riscv/nojit recipe, `ffi-validate`, and the `jit_target` and `ffi_abi` selection logic. Keep `compat`/`-DLJ_FFI_COMPAT` until phase 4 deletes it.
   - Build `vm/*.c vm/target/images.c`.
   - `.github/workflows/_build.yml` stays as is.
5. Delete the tests that pin implementation details:
   - `asm`, `golden_codegen`, `jit`, `jit_ffun_pin`, `jit_meta`, `jit_sink`, `jit_writespans`, `region_nested`, `fusion`, `field_ic`, `vm_ip`, `opcode_numbers`, `compiler_golden`, `compiler_optimize`, `callpath`, `display`, `platform`, `ffi_jit_aggregate`, `ffi_jit_numeric`, `ffi_harness` (it drives the deleted tool)
   - `security/jit_miscompile`, `security/jit_stack`, `security/jit_writeback`
   - In `regressions.test.lua`, delete the cases asserting opcode identities (`backEdgeOp`, TFORCALL/CALL1 counts, around lines 194-250 and 654-667).
   - In `callconv.test.lua` and `lazy_capture.test.lua`, delete the `jit.iscompiled`/`jit.compile` lines.
6. `benchmarks/src/config.lua`: platforms `lj` (no env), `lj-rbo` (`LJ_TIER=1`), `lj-int` (`LJ_TIER=0`), `luajit`, `luajit-int`, `lua`. In `benchmarks/src/probes.lua`, the lj capability is `type(lj)=='table'`; delete the `jit.region` probe.

### Phase 2: New ISA, interpreter, compiler (one cutover)
1. Create `src/ops.lua`:
   - entries: `{ name, a=mode, b=mode, c=mode | d=mode, flags }`
   - modes: `_`, `dst`, `reg`, `base` (range start), `k`, `kn`, `ks`, `kp`, `lit`, `jmp`, `uv`, `proto`, `cnt`
   - flags: `pairjmp` (must be followed by JMP), `rbo` (runtime-only), `term` (ends a block), `call` (call site)
   - Add the `genops` command to `src/init.lua`.
2. Write `vm/lj.h` (all object layouts and `G` state above) and replace `value.h, interp.h, bytecode.h, call.h, cdata.h, convert.h, error.h, gc.h, gc_internal.h, meta.h, natives.h, natives_internal.h, platform.h, scratch.h, scratch_impl.h, strings.h, tables.h, ffi.h`.
3. Consolidate the C units:

   | new file | replaces |
   |---|---|
   | `interp.c` | dispatch |
   | `func.c` | `call.c` + `closure.c` + `error.c` (closures, upvalues, `ljCall`, `pcall` core, tracebacks) |
   | `table.c` | `tables.c` + `meta.c` (with `mmabsent`) |
   | `string.c` | `strings.c` + `convert.c` |
   | `load.c` | `bytecode.c` + `load.c`: a generic mode-driven verifier plus the special rules (`pairjmp` successor is `JMP`; FORI/FORL and ITERC/ITERL pairing; `ISNEXT` target is `ITERC`; termination; ≤ 128 proto nesting; exact image length) |
   | `lib.c` | `libs.c` |
   | `main.c` | `vm.c` |
   | `ffi.c` | `ffi_core.c`, `ffi_natives.c`, `ffi_sysv64.c`, `cdata.c`, `ctype.c`; moved as-is in this phase, cleaned up in phase 4 |

4. Implement the T0 interpreter as specified, including hint ICs, type feedback, `cfb`, ITERN/ITERI, CALLT, CAT range, and frames.
   - `G.top` always equals `frame->base + framesize`, or the native call's arg end.
   - Stack overflow raises `stack overflow`; frame overflow raises `stack overflow`.
5. Rewrite the compiler codegen modules as specified and delete `optimize.lua`, `opcodes.lua`, `opcode.lua`, `codegen.lua`, `dump.lua`, `display.lua`, `src/util.lua`.
   - `src/init.lua` `compileSource` is the only compile entry; delete the duplicate bundle-embedded compile text.
   - Tests that `require("lj.compiler.codegen")` switch to `require("lj.compiler")`, which returns `compile(src, name) -> proto` with `proto:bytecode()`.
6. Add a shared helper `tests/support/vm.lua` exporting `bytecode(src)`, `run(src, env)`, `out(src, env)`, `eval(src, env)` and `runtimeError(src)`. Replace each test file's copied helpers with it.
7. Rewrite `tests/security/bytecode.test.lua` against `require("lj.ops")` names; keep the contract that malformed images are rejected with an error, never a crash.

### Phase 3: GC (independent)
1. Replace `vm/gc.c`/`gc_mark.c` with the new `vm/gc.c` described above.
2. Delete `gcPushRoot/gcPopRoot` and their 12 call sites (`grep -n gcPushRoot vm/`).
3. Add barrier calls at the listed sites.
4. Delete `gcinfo`.

### Phase 4: FFI cleanup (independent)
1. Rewrite `vm/ffi.c` around `ffiCall` and canonical ctypes. Delete `CallArgs`, `ffiSplitArgs`, `CDREF_EXTERNAL`, the `ffiHandles[64]` cap (handles live in the lib table as a light pointer cdata) and the 512-entry scalar cache.
2. Replace `src/stdlib/ffi.lua` per the native API, and move `ffi_cdef.lua`/`ffi_compat.lua` to `src/stdlib/luajit/`.
3. In `vm/main.c`, read `LJ_COMPAT` once and pass it to the stdlib chunk. `src/stdlib/package.lua` resolves `ffi` by it.
4. Remove `NEWREC` from the parser/codegen path (`src/compiler/call.lua` record-literal branch) and update `tests/ffi*.test.lua` to the new API names.

### Phase 5: RBO tier
1. Add the RBO micro-op handlers and deopt to `vm/interp.c`, `Rbo` install/free to `vm/func.c` or `vm/lib.c`, and the `vm` internal table to `vm/lib.c`.
2. Create `src/opt/{init,decode,types,hoist,lower,fuse,emit}.lua` with pipeline steps 1–4, 6 and 7 (inline comes in phase 7). Add the `embed-opt` command and the `opt.ljbc` image.
3. `tierUp` (C) calls the registered hook inside a protected call with `G.tierBusy=1`. On a Lua error it logs `rbo fail` and sets `PF_NOOPT`.

### Phase 6: JIT backend
1. `vm/jit.c` (≤ 200 lines): exec memory, `vm.mcode`, `vm.rt` table, `ljRtCall`, `ljRtResumeTop`, `ljRtBarrier`, `ljRtGetStr`/`SetStr`. It exports the interpreter slow paths (make them non-static in `interp.c`/`table.c`; no copies).
2. `src/jit/x64.lua` (assembler, rewritten small from `src/asm`, ≤ 500 lines), `src/jit/init.lua` (templates, labels, exits, XMM cache, ≤ 1,300 lines).

### Phase 7: Inlining, intrinsics, cdata fields
1. Add `src/opt/inline.lua`.
2. Add intrinsic lowering and JIT templates.
3. Add `GCT`/`CDGET`/`CDSET` lowering and templates (cdata field loads become `mov` with a known offset).
4. Add the frame-reconstruction deopt path for inline map entries.

### Phase 8: Tuning to the gates
- Run the gates below.
- Allowed tuning knobs: thresholds, fusion patterns that pass the fusion acceptance rule, cache register count, intrinsic list.
- Each change needs a before/after run JSON.

## Critical files & anchors

| file | why |
|---|---|
| `src/ops.lua` (new) | single opcode truth; modes drive verifier, disasm, decode, JIT |
| `vm/lj.h` (new) | layouts mirrored to Lua only via `vm.layout` |
| `vm/interp.c` (rewrite) | T0 + RBO handlers + tierUp/deopt; current `runEngine` at `interp.c:421` is the reference for error/pcall semantics |
| `src/opt/types.lua` + `hoist.lua` (new) | all speculation lives here; JIT adds none |
| `src/compiler/expr.lua` (rewrite) | expression descriptors and jump lists decide interpreter compare/branch speed |

## Verification

Prerequisites: run in the repo root with `lde sync` done and `luajit` and `lua` (5.4) on PATH.

**Per phase**
- `just build && just test` passes.
- Additionally run `LJ_TIER=0 just test`, and from phase 5 also `LJ_TIER=1 LJ_HOT=1 LJ_HOT2=1 just test` and `LJ_TIER=2 LJ_HOT=1 LJ_HOT2=1 just test`. The suite's `tests/support/vm.lua` passes the outer `LJ_TIER/LJ_HOT/LJ_HOT2` through to the child VM.

**New behavioral test `tests/tiers.test.lua` (phase 5+)**
- `LJ_JITLOG=1 LJ_HOT=10` with `local s=0 for i=1,1e5 do s=s+i end print(s)`: stdout is `5000050000`, and stderr contains `rbo ok`, plus `jit ok` on x86-64.
- A loop whose element type changes midway (`t[i] = i < 5e4 and i or tostring(i)`, summing `#tostring(t[i])`) prints the same value at `LJ_TIER=0/1/2`, and stderr shows `deopt`.
- An error raised inside a JIT-compiled callee is caught by `pcall`, and an upvalue captured before the error keeps its value (port of the `security/unwind.test.lua` case).
- Phase 7: an inlined leaf `local function sq(x) return x*x end` called in a hot loop with a non-number at iteration 9e4 yields the interpreter's error message and line.

**GC (phase 3)**
- `just test-gcstress` passes.
- `security/gc.test.lua` 100k-node chain passes.
- New case: 1e6 short-lived tables while one old table holds the latest child (barrier) prints the child's field correctly after `collectgarbage()`.

**FFI (phase 4)**
- `tests/ffi*.test.lua` pass.
- `LJ_COMPAT=luajit` with `local ffi=require("ffi") ffi.cdef"int abs(int);" print(ffi.C.abs(-3))` prints `3`. Without `LJ_COMPAT`, `require("ffi").cdef` is nil.

**Performance gates** (`just bench --platforms lj,lj-rbo,lj-int,luajit,lua`, then `lde -C ./benchmarks run -- gate <run.json>`; add the `gate` command to `benchmarks/src/init.lua` as a ≤ 80-line `benchmarks/src/gate.lua` computing per-variant ratios of `per_unit` and geomeans):

| gate | after phase | threshold |
|---|---|---|
| lj-int vs lua (portable51 cases) | 2 | geomean ≤ 0.75; no variant > 1.10 |
| lj-rbo vs lj-int (arith, loops, tables, calls groups) | 5 | geomean ≤ 0.70 |
| lj vs luajit (all variants) | 7 | geomean ≤ 1.30; ≥ 60% of variants ≤ 1.20 |
| LOC budget | every phase from 2 | totals above, measured with the `wc` command above |

- Known-exempt from the lj/luajit gate (still reported): `ffi/64bit/*`, `ffi/array/alloc-*`, `ffi/struct/construct`, `gc/churn/*`, `closures/create/*`. LuaJIT wins these with allocation sinking, which is out of scope for a method JIT.

## Assumptions & contingencies

- **x86-64 encoders.** The JIT template set assumes the current `src/asm` encoders are correct. Port them, using `tests/asm.test.lua` encodings as a scratch reference while porting; that test is deleted in phase 1, so recover it from git (`git show HEAD~:tests/asm.test.lua`) if needed.
- **Phase 2 interpreter gate.** If `lj-int` misses the gate, profile first (`perf record -e cycles vm/target/lj <case>`). Allowed fixes are new specialized baseline opcodes (e.g. `TGETS`+`CALL` method fusion) added to `src/ops.lua`. Do not restore any of the deleted fusions by name or shape.
- **Phase 7 JIT gate.** If lj/luajit stays above 1.30 after phase 7, the next lever is a per-loop XMM cache for *loop-invariant table pointers* in GPRs (rsi/rdi/r8–r11 free across F-ops). Do not add traces or allocation sinking.
- **Conservative C-stack scan on non-x86 platforms.** If it proves unreliable on some non-x86 compiler, the fix is restoring explicit roots for that platform only after measurement. Default stays conservative.
- **Portable FFI call.** The `R(*)(u64×6, double×8)` trick is ABI-dependent by design. Windows and wasm get the runtime error above, and nothing more is done for them.
- **`LJ_COMPAT`.** If the owner prefers a CLI flag over the `LJ_COMPAT` env var, swap the read in `vm/main.c`; nothing else changes.
