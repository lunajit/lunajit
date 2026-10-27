# lj FFI parity and performance plan

Status: design plan, with the Phase 0 harness and a Phase 1 slice implemented
in the isolated `lj-ffi-work` workspace (see “Implementation status” below).
The rest of the phases remain design work.

This plan defines the work needed for lj's FFI to be a practical drop-in for
LuaJIT's FFI, to remove the current semantic desyncs, and to make scalar FFI
values transparent in the JIT without losing 64-bit fidelity.

It extends, and is subordinate to, the architecture rules in `PLAN.md` and the
measurement contract in `BENCHMARKS_PLAN.md`. The existing low-level API
(`ffi.lib` / `ffi.fn` / `ffi.struct`) remains supported; the LuaJIT-compatible
API is a front-end over the same VM primitives.

### Implementation status (isolated worktree, 2026-10-26)

Implemented:

- Exact `i64`/`u64` storage, constructors/casts (including exact integer
  strings), sticky-64 arithmetic/bitwise/comparisons, exact FFI argument
  marshalling and returns, and numeric `tostring` with exact decimal digits
  and no `LL`/`ULL` suffix.
- `CDataRef`: pointer-to-struct `p.x`, `p[i].x`, nested `s.p.x`, alias
  write-through, whole-aggregate copy, null-pointer `== nil`, element-count
  typed pointer differences, and function-pointer struct fields.
- JIT exact return boxing for inline `F_I64`/`F_U64` calls (raw register to a
  builtin i64/u64 cdata) plus a bounded scalar-return cache; raw `K_I64`/
  `K_U64` register kinds remain the later phase.
- Fixed arrays via `ffi.arraytype(base, n)` and unions via
  `ffi.union({ {name, type}, ... })`; array/union ctypes, array fields, 0-based
  indexing, write-through aggregate element refs, whole-value copies, pointer
  decay, and the no-runtime-length rule. Fixed-array and refined-pointer scalar
  element reads/writes now have a JIT fast path; aggregate-element and
  struct/union field fast paths remain later phases. VLA/VLS, bitfields and
  native enums also remain later phases.
- `ffi.compat` (the Lua C-declarations front-end): lexer/parser/registry for
  typedefs, structs, unions, fixed arrays, pointers, function prototypes and
  function-pointer typedefs; enums are lowered to `i32` plus constants.
  `LJ_FFI_COMPAT` (default on) installs the LuaJIT names on `ffi` as aliases of
  `ffi.compat`: `ffi.cdef/typeof/new/cast/sizeof/alignof/offsetof/istype/
  load/C`.  Data symbols, varargs, bitfields, VLA/VLS beyond
  `ffi.new("T[?]", n)`, callbacks and metatype are not yet supported, and the
  parser rejects them with located errors. `load`/`C` return Lua proxy tables,
  not `userdata` namespaces. Low-level values keep their exact VM ctype through
  the compat-only introspection natives (`ffi._ctypeof`/`_ctypeinfo`/
  `_fieldoffset`); the compat registry is only needed for declaration strings.
- FFI validation harness, native ABI/layout fixtures, `just ffi-fixture`, and
  `just ffi-validate` (build + full test suite + FFI benchmark gate).
- New differential/unit coverage for exact numbers, pointers/refs, arrays,
  unions, the cdef-compatible front-end, JIT 64-bit returns, and the harness.
  Baseline suite was 1661 tests; the integrated worktree is 1789 tests, all
  passing. The FFI benchmark gate covers 124 cells.

Temporary measured costs versus the pre-change baseline: inline calls returning
`u64`/`i64` pay one exact-cdata box (about 1.25–1.30x on `strlen`/`u64` return
microbenchmarks), and the exact-integer conformance cases are about 1.2–1.4x.
Scalar cdata element access now uses the inline array/pointer path: the
`ffi/aggregate` `array-read`/`array-write` cells are 72–76% faster than the
wave-2 baseline. Array-of-struct and union field access still runs through the
helper path (25–48x LuaJIT) until aggregate-field fast paths land. The
post-change baseline in
`benchmarks/target/baseline-ffi-wave2.json` is the gate for subsequent work.
Deferred as planned: VLA/VLS, bitfields/packing, native enums, JIT aggregate
field/fused fast paths, varargs/stack/by-value calls, callbacks, metatype, SIMD, and the
eventual `ffi.cdef` alias after the corpus gate.

The one intentional C-semantics divergence is array metadata: **a cdata array
does not store its element count at runtime**. A fixed array's length is part of
its C type; a VLA/VLS length is part of the type instance. `ffi.sizeof` and
`ffi.typeof` recover it from the type. This follows the direction described for
LuaJIT 3.0 and removes a per-object field from every array.

`tostring` output is **not** a LuaJIT parity target. lj keeps the current
behavior: every FFI numeric value is displayed as a normal number. Exact
64-bit integers print as exact decimal digits without a suffix; narrow
integers, floats and enums print numerically too. Pointers, aggregates and
ctypes keep their existing non-numeric display. Metatype `__tostring` still
wins.

---

## 1. Goals, non-goals, invariants

### 1.1 Goals

| id | goal |
|---|---|
| G1 | LuaJIT FFI source compatibility: existing `ffi.cdef` / `ffi.new` / `ffi.typeof` / `ffi.load` / `ffi.C` code runs without edits. |
| G2 | Semantic parity for observable behavior, except the documented array-metadata divergence and the lj-defined `tostring` display policy. |
| G3 | Full-fidelity scalar integers: `i64`/`u64` never round-trip through `double`; 2^53 and 2^63 boundaries are exact. |
| G4 | Transparent scalar arithmetic in the JIT: a proven `u64`/`i64` lives in a GPR; the ctype is erased from the hot path. |
| G5 | Direct pointer/aggregate access: `p.x`, `p[i].x`, nested writes and array-of-struct writes go through to memory. |
| G6 | Complete C type surface: typedefs, enums, structs, unions, arrays, VLA/VLS, bitfields, packing, references, function pointers, complex, vectors. |
| G7 | Complete call surface: stack arguments, by-value aggregates and returns, varargs, data symbols, callbacks. |
| G8 | SIMD/vector types and a fixed intrinsic registry, JIT-emitted on x86-64 and helper-backed elsewhere. |
| G9 | A differential test suite against LuaJIT plus native ABI/layout fixtures. |
| G10 | No regression of the existing scalar FFI call fast path, the non-FFI JIT, or the interpreter. |

### 1.2 Non-goals

- A full C compiler or a C preprocessor. `ffi.cdef` parses declarations; it does
  not expand `#include` or `#define`, matching LuaJIT.
- C++ exception interoperability, full C++ semantics, or C++ templates.
- Full `long double` arithmetic/conversions. Parse and lay out only, matching
  LuaJIT's current limitation.
- Complex-number arithmetic in the first pass. Parse, lay out, index and
  initialize; arithmetic is a later extension.
- Bit-exact compatibility with LuaJIT's internal cdata representation or GC
  layout. Compatibility is at the Lua-visible API and C ABI.
- A safe sandbox. Like LuaJIT's FFI, a cdata object is a raw memory capability.
- 32-bit targets. The current target matrix is 64-bit plus wasm32.
- LuaJIT 3.0 features outside the FFI surface unless they are needed for the
  array-metadata goal.

### 1.3 Invariants

1. **One type model.** `ffi.cdef`, `ffi.lib`, `ffi.typeof` and the JIT all
   produce the same `CType` / `CData` / `FFun` objects. There is no second
   cdata implementation in Lua.
2. **No per-call parsing.** Signatures and aggregate layouts are resolved at
   bind/typeof time. The hot path never parses a cdecl string.
3. **No per-access field search in the JIT.** Constant field names resolve to
   constant offsets at compile time; the interpreter may use a cached field
   index.
4. **No runtime array length in cdata.** Fixed arrays use `CType.n`; VLA/VLS
   use the type instance's `n`.
5. **No integer round-trip through `double`.** `i64`/`u64` values and C
   marshalling are exact. `tonumber` is the explicit lossy conversion.
6. **Fast path stays fast.** Scalar-only FFI calls keep the current direct-call
   JIT path. Complex signatures use a helper or a wider ABI path without
   slowing the scalar path.
7. **GC sees every Value.** New objects (`CDataRef`, `CLib`, callbacks, ctype
   metatables, signature objects) have explicit mark/finalize rules.
8. **ABI correctness is non-negotiable.** Stack alignment, aggregate classes,
   vararg register counts and vector registers are tested against compiled C
   fixtures on every target.
9. **No silent no-ops.** Unsupported declarations, fields, calls and
   conversions fail with a clear error; they never read as zero or drop a
   write.
10. **Intentional divergences are listed and tested.** Anything not matching
    LuaJIT is in §2.2/§2.3.

---

## 2. Compatibility target and intentional divergences

### 2.1 Target

The compatibility target is LuaJIT 2.1's FFI API and documented semantics:

- `ffi.cdef`, `ffi.C`, `ffi.load`, `ffi.new`, `ffi.typeof`, `ffi.cast`,
  `ffi.metatype`, `ffi.gc`, `ffi.sizeof`, `ffi.alignof`, `ffi.offsetof`,
  `ffi.istype`, `ffi.errno`, `ffi.string`, `ffi.copy`, `ffi.fill`, `ffi.abi`,
  `ffi.os`, `ffi.arch`.
- C99 declarations plus the GCC/MSVC extensions LuaJIT accepts.
- LuaJIT's C conversion, initializer, cdata arithmetic, pointer, callback,
  metatype and library-namespace rules.
- LuaJIT syntax extensions that carry FFI values: `LL`/`ULL` literals,
  `tonumber`, `bit.*` cdata support and `pairs`/`ipairs` metatype dispatch.
  `tostring` formatting is deliberately **not** a parity target (§2.2.1).

### 2.2 Intentional divergence: array metadata

LuaJIT's cdata arrays carry enough information to know their element count at
runtime. lj will not:

- `CT_ARRAY` has `base` (element type) and `n` (element count). `size` is
  `n * sizeof(base)` with array alignment.
- A fixed array cdata stores only its `CType *`; the count is in the type.
- A VLA/VLS uses a derived `CType` instance keyed by `(base or struct, n)`.
  The instance is cached; the cdata stores only the type pointer.
- `ffi.sizeof(cdata)` and `ffi.typeof(cdata)` resolve through the type.
- No runtime bounds check is performed in release builds. `LJ_FFI_DEBUG=1`
  may add checks; this is a debug extension, not a compatibility promise.
- `#array` is not a predefined operation. Keep the existing `ffi.array`
  wrapper temporarily if its `__len` is needed by lj-native code, or expose an
  explicit extension; do not make it a core cdata rule.

Why this is safe: C cannot query an array's length at runtime either. A pointer
to an array has no count. The type is the only source of truth. The rejected
design is a per-cdata `len` field, which costs memory on every array and creates
a second source of truth that can disagree with the type.

### 2.2.1 `tostring` display policy (not a parity target)

`tostring` output is lj-defined and intentionally not compared with LuaJIT.

- Every FFI **numeric** value prints as a normal number. `i64`/`u64` print as
  exact decimal digits (no `LL`/`ULL` suffix); narrow integers, `f32`, `f64`
  and enums print numerically too.
- Values outside the exact `double` range still print their exact decimal
  value because the formatter reads the 64-bit payload directly.
- Pointers, arrays, structs, unions, vectors and ctypes keep their existing
  non-numeric `cdata<...>: address` / `ctype<...>` display.
- A ctype metatype `__tostring` takes precedence.
- `tonumber` remains the explicit numeric conversion and is a LuaJIT parity
  target; `tostring` is not.

### 2.3 Additive extensions (not behavior changes for LuaJIT code)

- The low-level `ffi.lib` / `ffi.fn` / `ffi.struct` / `ffi.array` API stays.
- `ffi.raw` or `ffi.internal` exposes VM-only primitives for the Lua front-end;
  it is not part of the compatibility surface.
- `ffi.simd` / `ffi.intrinsic` / CPU feature reporting extend the LuaJIT API.
- `ffi.host` (or `ffi.target`) may expose lj's lowercase target spelling if
  `ffi.os` / `ffi.arch` are switched to LuaJIT's spelling.
- Debug-only bounds checks, allocation poisoning and FFI profiling counters.

### 2.4 Behavior that must match exactly

- `type()` results: bound foreign functions, cdata and ctypes are `"cdata"`;
  `ffi.C` / `ffi.load` namespaces are `"userdata"`; `ffi.os` / `ffi.arch` are
  LuaJIT's strings.
- Scalar cdata arithmetic is sticky 64-bit: a narrow integer cdata is promoted
  to `int64_t` (or `uint64_t` if either operand is `uint64_t`) before the
  operation, and the result is a 64-bit cdata.
- Null pointer cdata compares equal to `nil`; `nil` converts to `NULL`.
- Array indexing, pointer indexing and struct field access are unchecked in
  release builds.
- Pointer differences are element counts, not byte counts.
- Initializer tables follow LuaJIT's zero-based/one-based, repeat-one,
  nested-aggregate and excess-initializer rules.
- Missing cdef declarations and missing library symbols are errors.
- `ffi.C` bindings are lazy and cached; the namespace identity and the symbol
  string are the JIT's specialization key.

---

## 3. Baseline: current desync inventory

This is the starting point. It is grounded in the current tree, not a generic
LuaJIT comparison.

### 3.1 API surface

| LuaJIT API / behavior | lj today | Plan |
|---|---|---|
| `ffi.cdef` | absent | Lua parser front-end (Phase 3) |
| `ffi.C` | absent; `ffi.lib("c")` table only | `CLib` userdata, lazy symbols (Phase 3) |
| `ffi.load` | absent; `ffi.lib` | `CLib`, `global` flag, canonical names (Phase 3) |
| `ffi.new` / constructor initializers | ctype constructors take one table/cdata | full initializer rules (Phase 2/3) |
| `ffi.typeof` | absent | type registry + cache (Phase 3) |
| `ffi.cast` | ctype argument only, Lua wrapper | cdecl/ctype/cdata, conversion table (Phase 1/3) |
| `ffi.metatype` | absent | cdata metatables (Phase 6) |
| `ffi.sizeof` | ctype/cdata only | VLA `nelem`, nil for void/function (Phase 2/3) |
| `ffi.alignof` / `ffi.offsetof` | absent | natives (Phase 2/3) |
| `ffi.istype` | absent | native compatibility rules (Phase 3) |
| `ffi.errno` | absent | native (Phase 4) |
| `ffi.abi` | absent | target facts (Phase 3) |
| `ffi.os` / `ffi.arch` | lowercase lj names | LuaJIT spellings + target/host aliases (Phase 3) |
| callbacks | absent | callback objects/trampolines (Phase 5) |
| varargs | fixed-arity workaround only | vararg signatures and ABI (Phase 4) |
| data symbols / C globals | functions only | `CLib.__index` / `__newindex` (Phase 4) |
| bound function `type()` | `"function"` | `"cdata"` (Phase 1/3; observable change) |
| `ffi.array` | Lua table wrapper with metatable | array ctype; wrapper deprecated (Phase 2) |
| `tonumber` cdata | partial | LuaJIT rules (Phase 1) |
| `tostring` numeric cdata | numeric for all scalar cdata | **lj policy:** keep numeric display; exact decimal for 64-bit; not LuaJIT parity |
| `LL` / `ULL` literals | absent | lexer + ljbc const tag (Phase 1) |
| `bit.*` on 64-bit cdata | 32-bit double paths | 64-bit cdata paths (Phase 1) |
| `pairs` / `ipairs` cdata | absent | metatype dispatch (Phase 6) |

### 3.2 Type and value semantics

| Desync | Current behavior | Required behavior |
|---|---|---|
| `i64`/`u64` fidelity | converted through `double` in marshal, arithmetic and returns; >2^53 lost | exact 64-bit payload/ops; only `tonumber` is lossy |
| Narrow cdata arithmetic | result keeps narrow ctype | promote to int64/uint64 cdata |
| `tostring` scalar cdata | numeric for all scalar cdata | **keep numeric display** (lj-defined; no LuaJIT comparison) |
| Null pointer | pointer cdata with null payload compares `~= nil` | null pointer cdata `== nil`; nil -> NULL |
| Pointer difference | byte count | element count (`base` size), error for undefined size |
| Pointer-to-struct field | `p.x` errors; must use `p[0].x` | `p.x` reads/writes through |
| Pointer/array element write | `p[0].x = v` mutates a copy | write-through reference cdata |
| Nested struct write | `s.p.x = v` mutates a copy; benchmark `known-divergence` | write-through reference cdata |
| Function-pointer struct field | reads `0`, writes silently ignored | addressable, callable field |
| Struct identity | per-construction; no canonical named types | named/typedef canonical; `ffi.istype` |
| Derived ctype identity | `ffi.ptr(T) ~= ffi.ptr(T)` | canonical pointer/array/vector types |
| Type registry | none | global cdef registry + canonical VM registry |
| Arrays | `ffi.array` table wrapper; not a ctype | `CT_ARRAY`; fixed length in type; no cdata length |
| Unions / bitfields / enums | absent | `CT_UNION`, field bit metadata, `CT_ENUM` |
| VLA/VLS | absent | derived cached ctype instance with length |
| References / complex / vectors | absent | `CT_REF`, `CT_COMPLEX`, `CT_VECTOR` |
| Callbacks | absent | callback cdata + ABI trampolines |
| Varargs | exact `nargs` only | fixed prefix + default promotions |
| Data symbols | absent | `CLib` lvalue/reference path |

### 3.3 Call ABI and JIT

- `FFun` stores one `F_*` byte per argument. Aggregates decay to pointers;
  by-value structs and returns cannot be represented.
- SysV/AAPCS64/RISC-V trampolines load only register files. SysV caps at 6
  integer / 8 FP arguments; AArch64/RISC-V at 8/8. Win64 already has stack
  argument support in `vm/ffi_win64.c`.
- Varargs have no signature marker; the current `snprintf` test works only
  because it declares the exact call arity.
- The JIT inline FFI path (`src/jit/analysis/calls.lua`,
  `src/jit/emit/calls.lua`) handles scalar/pointer register arguments only;
  `nargs <= 14`, `ni <= 6`, `ns <= 8`. It does a direct call with type guards.
- The JIT only has a `u8*` GETTAB cdata fast path
  (`src/jit/emit/tables.lua:emitFastGetByte`). Struct fields, all cdata writes,
  arrays other than `u8` reads and 64-bit arithmetic go through C helpers.
- `CData` carries an inline payload (`vm/value.h`). `CType` has no array,
  union, enum or vector kind. `cdataGet` copies nested aggregates; the default
  `scalarStore`/`scalarLoad` paths silently ignore/read `CT_FN` fields.
- `FFun` bound functions are `O_FFN` and currently report `type() ==
  "function"`; LuaJIT reports `"cdata"`.

### 3.4 Measured baseline

From the repository benchmark harness on this checkout (x86-64 Linux, lj JIT /
lj interpreter / LuaJIT 2.1 JIT / LuaJIT interpreter, 3 samples, 35-40 ms
target). Values are median ns/op. These are directional, not a statistical
study; the suite marks its known divergences.

| operation | lj JIT | lj-int | LuaJIT JIT | LuaJIT-int | lj/LuaJIT |
|---|---:|---:|---:|---:|---:|
| `bf_add_i32(a,b)` | 4.46 | 30.8 | 4.04 | 73.3 | 1.10x |
| `bf_add_f64(a,b)` | 2.69 | 28.6 | 2.14 | 69.4 | 1.25x |
| `bf_noop()` | 2.15 | 17.1 | 1.21 | 31.6 | 1.78x |
| `bf_strlen(s)` | 21.5 | 38.3 | 4.30 | 116 | 5.0x |
| struct field read | 21.2 | 27.0 | 1.91 | 77.8 | 11.1x |
| raw `u8*` read | 16.4 | 16.0 | 0.97 | 41.5 | 16.9x |
| `ffi.array` read | 74.6 | 107 | 0.94 | 41.8 | 79.7x |
| `uint64_t` add | 133.5 | 126 | 5.06 | 271 | 26.4x |
| pointer return + deref | 120 | 155 | 3.46 | 351 | 34.5x |
| `lib:bind` / rebind | 200 | - | 450 | - | 0.44x (lj faster) |

JIT effect:

| operation | lj JIT / lj-int | LuaJIT JIT / int |
|---|---:|---:|
| two-int call | 6.9x | 18.2x |
| f64 call | 10.6x | 32.4x |
| struct field read | 1.27x | 40.8x |
| raw `u8*` read | 0.98x | 42.7x |
| `uint64_t` add | 0.94x | 53.5x |

Conclusion: the bound-`FFun` scalar call path is already competitive. The gaps
are cdata representation and JIT coverage, not the absence of a C parser. A
parser alone would not fix them.

---

## 4. Architecture

### 4.1 Layers

```mermaid
flowchart TB
  A["LuaJIT surface<br/>cdef, new, typeof, load, C, metatype"] --> C["Lua compat front-end<br/>lexer / parser / registry"]
  B["lj low-level surface<br/>lib, fn, struct, array"] --> D["VM FFI primitives<br/>CType, CData, CDataRef, FFun, CSig"]
  C --> D
  D --> E["CallPlan + per-ABI units"]
  D --> F["JIT kind analysis + emitters"]
  D --> G["GC, metatables, finalizers"]
  F --> H["x86-64 emitter<br/>GPR/XMM/YMM"]
  E --> I["SysV64, Win64, AAPCS64,<br/>RISC-V64 LP64D, wasm32"]
  C --> J["Intrinsic registry<br/>SIMD ops"]
  J --> H
  J --> K["Interpreter helpers"]
```

### 4.2 Object model

Keep the existing owned `CData` layout (header, `ct`, `fin`, inline `data`) and
hardcoded JIT offsets. New representations are separate object kinds, all
reporting LuaJIT-compatible `type()` names.

| representation | `type()` | purpose | layout / notes |
|---|---|---|---|
| owned `CData` (`O_CD`) | `cdata` | scalar, struct, union, array, vector, function pointer | current header + `ct` + `fin` + `data[]`; arrays have no `len` |
| `CDataRef` (`O_CDV`) | `cdata` | view into another cdata or external memory | header + `ct` + owner Value + `uint8_t *ptr` + flags; no payload |
| `CType` (`O_CT`) | `cdata` | ctype object | existing fields; append `flags`, `n`, `meta`, `csig`, `name` |
| `FFun` (`O_FFN`) | `cdata` | bound foreign function | `fn`, `ret`/`nargs` fast signature, optional `CSig`/`CallPlan` |
| `Callback` (`O_CB`) | `cdata` | Lua function as C function pointer | `ct`, code pointer, Lua closure, callback id, flags |
| `CLib` (`O_LIB`) | `userdata` | `ffi.C` / `ffi.load` namespace | handle, name, cache table, flags, owner/finalizer |
| `CSig` (GC object) | - | full C function signature | return `CType*`, argument `CType*[]`, vararg flag, convention |
| `CallPlan` (owned) | - | target-specific call layout | simple scalar flag, arg locations, stack size, aggregate chunks |
| `CField` | - | struct/union field | name, offset, bit offset/width, type, flags |
| `CData` integer payload | `cdata` | i64/u64/enum scalar | exact 64-bit payload; no `double` conversion |

No new NaN tag is required for `i64`/`u64`. The Lua-visible representation stays
a cdata object (LuaJIT parity); the JIT erases it into a raw GPR within a
compiled region. A later optimization may add immediate integer tags only if
interpreter measurements justify the added Value/GC/identity complexity; it is
not required for correctness or the JIT goal.

### 4.3 Type registry and canonicalization

- Builtins (`i8`...`u64`, `f32`, `f64`, `ptr`, `void`, `bool`, `str`) remain
  immortal statics.
- Derived types are canonical by construction:
  - pointer `(base)` -> one `CT_PTR`;
  - array `(base, n)` -> one `CT_ARRAY`;
  - function `(ret, args, vararg, convention)` -> one `CT_FN`/`CSig`;
  - vector `(base, n)` -> one `CT_VECTOR`;
  - reference `(base)` -> one `CT_REF`.
- Named types (`struct foo`, `union foo`, `enum foo`, `typedef name`) live in
  the cdef registry and are canonical for the process.
- Anonymous `struct { ... }` declarations are distinct per `ffi.cdef` /
  `ffi.typeof` evaluation, as in LuaJIT.
- VLA/VLS type instances are keyed by `(base/struct, n)` and cached. The type
  instance owns the length.
- `ffi.typeof(cdata)` returns the cdata's type; `ffi.istype` applies C
  compatibility rules, not object identity.
- Add a native type-key facility for Lua-side interning (or keep the registry
  keys as strings); avoid using cdata objects as hash keys.

### 4.4 FFI signature and call-plan model

`FFun` keeps a compact scalar fast path compatible with today's JIT:

```c
typedef struct {
    OBJ_HEADER;
    uint8_t ret;          // F_* for scalar/pointer fast path, F_COMPLEX otherwise
    uint16_t nargs;       // fixed argument count
    void *fn;
    uint8_t args[];       // F_* per fixed argument, as today
    CSig *csig;           // NULL for a simple scalar signature
    CallPlan *plan;       // NULL until the ABI plans this signature
} FFun;
```

`CSig` is the source of truth for `ffi.typeof`, cdef functions, callbacks and
complex calls. A `CallPlan` is built once per `FFun`/signature at bind time:

```c
typedef struct {
    uint8_t abi;          // selected by vm/platform.h
    uint8_t flags;        // SIMPLE, VARARG, AGGREGATE, RET_AGGREGATE, MAY_CALLBACK
    uint16_t nfixed;      // declared arguments
    uint16_t nargs;       // fixed + actual vararg slots, call-time
    uint32_t stackSize;   // bytes the ABI unit must reserve
    uint32_t nslots;      // marshalled slot count
    ArgLoc *locs;         // per logical argument / eightbyte
    const CSig *sig;
} CallPlan;
```

Rules:

- Simple scalar/pointer signatures keep the current `CallArgs` path, and the
  JIT keeps its direct inline call.
- Aggregate/vararg signatures use the plan + ABI unit; JIT falls back to the
  helper unless/until a specialized emitter is added.
- `ffiBindSig` resolves the symbol and creates an `FFun`; `ffiPlanSignature`
  builds the target `CallPlan`. A signature the ABI cannot express fails at
  bind time, not at call time.
- The plan is target-specific, so cross-built binaries plan for their target.

### 4.5 JIT representation contract

The JIT adds a per-slot **kind** lattice. A kind carries a representation and,
where memory access needs it, a compile-time `CType *`.

| kind | raw representation | produced by | boxed to |
|---|---|---|---|
| `K_UNKNOWN` | Value | arbitrary Lua values | itself |
| `K_NUM` | IEEE double in XMM/slot | Lua numbers, narrow FFI fields, floats | double Value |
| `K_I64` | 64-bit signed in GPR/slot | `i64`, enum, scalar cdata promotion | cdata `int64_t` |
| `K_U64` | 64-bit unsigned in GPR/slot | `u64`, unsigned promotion | cdata `uint64_t` |
| `K_PTR` | raw pointer in GPR/slot + ctype | pointer cdata, pointer arithmetic | ptr cdata |
| `K_F32` | float in XMM/slot | f32 scalar/field | cdata `f32` |
| `K_VEC` | vector register + ctype | vector cdata, vector fields | cdata vector |
| `K_CDATA` | Value (cdata object) | aggregate/unknown cdata | itself |

Rules:

- A raw kind is only used after a guard or when the producer guarantees it
  (constant, FFI field/load, FFI call return, cast).
- A slot's `Value` cell may hold raw bits while the JIT owns it. Before any
  operation that can observe a Lua Value (table store, Lua call, return,
  concat, bail) the value is boxed.
- Before a bail, every raw slot at that point is boxed, so the interpreter
  resumes with valid Lua Values. Boxing is cold.
- The conservative C-stack scan already tolerates garbage words and only marks
  heap members, so raw values in the JIT frame cannot crash GC; bail boxing is
  for interpreter correctness, not GC safety.
- Control-flow joins take the conservative path: if a slot has different kinds,
  it is boxed or the region falls back to the existing path.
- `K_NUM` keeps the current XMM/slot cache behavior. `K_I64`/`K_U64` use GPRs;
  `K_PTR` uses a GPR; `K_VEC` uses an XMM/YMM pool.
- The JIT never allocates cdata for a scalar value that stays in a raw kind
  within the region. Allocation happens only at a box point or when a cdata
  object is explicitly required.

### 4.6 Staging and feature flags

| flag | purpose |
|---|---|
| `LJ_FFI_COMPAT=0/1` | disable/enable the LuaJIT front-end while it is being brought up. Default: follow the phase; final: enabled. |
| `LJ_FFI_DEBUG=1` | bounds checks, poison values, extra type checks in the interpreter. |
| `LJ_FFI_PROF=1` | counters for calls, inline/helper split, cdata loads/stores, box/unbox, refs, callbacks. |
| `LJ_FFI_JIT=0/1` | opt-out for bisecting JIT FFI paths; `LJ_NOJIT=1` remains the global switch. |
| `LJ_FFI_CORPUS=...` | path to an external cdef corpus for tests. |

The cdef surface is not exposed as `ffi.cdef` until it passes the core corpus.
During bring-up it lives at `ffi.compat` and internal tests use that name. This
avoids turning feature probes in code such as `src/compiler/serialize.lua` into
hard failures before the parser can handle the declarations they use.

---

## 5. Workstream A: exact scalar numbers

### 5.1 Representation decision

- Lua `number` remains an IEEE-754 double. This is Lua 5.1 semantics and not
  changed.
- `i64`, `u64` and enum values are cdata objects with an exact 64-bit payload.
  They are not `double`-backed and never pass through `double` in C calls or
  cdata arithmetic.
- Scalar cdata arithmetic follows LuaJIT's sticky 64-bit rule: a narrow cdata
  is promoted to `int64_t`, or to `uint64_t` if either operand is `uint64_t`.
  The result is a 64-bit cdata. `tonumber` is the explicit lossy conversion.
- `tostring` is lj-defined, not LuaJIT parity. Every numeric FFI value prints
  as a normal number. `i64`/`u64` print as exact decimal digits without a
  suffix; narrow integers, floats and enums print numerically too. Pointers,
  aggregates and ctypes keep their existing non-numeric display.
- The JIT represents `K_I64`/`K_U64` as raw GPR values; the ctype is not
  consulted for add/sub/mul/bitwise/compare once the kind is proven. This is
  the "type erasure" goal. Boxing at the boundary restores the cdata object.

### 5.2 Semantics specification

The following table is the required behavior; differential tests against
LuaJIT are the source of truth for edge cases.

| operation | required rule |
|---|---|
| `i64 + i64` | signed 64-bit wrap |
| `u64 + u64` / `u64 + i64` | unsigned 64-bit wrap if either is `u64` |
| narrow cdata + anything | promoted to `int64_t` first (unless the other side is `u64`) |
| `number + cdata int` | convert number to int64/uint64 per the unsigned rule; exact result cdata |
| `-`, `*`, `%`, `^` | same signedness rule; wrap; undefined division/modulo/power cases return LuaJIT's documented sentinel |
| `/` | LuaJIT cdata integer division rule; do not use double division |
| comparisons | unsigned if either is `u64`; otherwise signed; equality never raises |
| bitwise | 64-bit if any operand is a cdata integer; shift count masked as LuaJIT |
| conversions | C cast rules: truncate, sign/zero extend, unsigned/signed reinterpret per LuaJIT |
| `tonumber(u64)` | convert to double, lossy above 2^53 |
| `tostring(u64)` | exact decimal, no suffix (lj display policy; not LuaJIT parity) |
| `tostring(i64)` | exact decimal, no suffix (lj display policy; not LuaJIT parity) |
| `tostring(narrow cdata)` | numeric, matching the current behavior |
| `bit.tobit` | convert via int64 to int32, return Lua number |
| `bit.band/bor/bxor` | if any argument is cdata int, all convert to int64/uint64; output 64-bit |
| other `bit.*` | first argument determines output type, per LuaJIT |
| `pairs` / `ipairs` | defer to ctype metatype `__pairs` / `__ipairs` |

Implementation units:

- `vm/cdata.c`: exact scalar load/store, arithmetic, comparisons, conversions,
  `tostring`, `tonumber`.
- `vm/ffi_core.c`: exact argument marshalling and return boxing.
- `vm/interp.c`: exact arithmetic/compare paths; no `coerce` for 64-bit.
- `src/stdlib/bit.lua`: cdata 64-bit paths.
- `src/stdlib/base.lua`: `tonumber` cdata extension, `pairs`/`ipairs` lookup and
  the lj numeric `tostring` policy.
- `src/compiler/*`, `vm/bytecode.*`: `LL`/`ULL` literal constants and a new
  ljbc constant tag.

### 5.3 Interpreter

- Add `scalarLoad64`, `scalarStore64`, `toI64`, `toU64`, `asI64`, `asU64`.
- `arithResult` and `bitResult` branch on exact cdata kinds; only non-cdata
  number paths use doubles.
- `valueEq`, `valueLt`, `valueLe` compare cdata integers exactly; pointer
  comparison uses addresses; mixed number/cdata follows LuaJIT conversions.
- `ffiMarshal` for `F_I64`/`F_U64` reads the exact payload; never `toNum`.
- `callForeign` returns `F_I64`/`F_U64` as exact cdata, not numbers.
- `ffi.cast` and constructors use exact conversions.
- `toStr` renders exact 64-bit values as plain decimal digits (lj display
  policy), and narrow numeric cdata numerically.
- Add a small exact-integer helper module (`vm/ffi_int.c` or `cdata.c`) for
  division/modulo/pow and conversion edge cases, shared by interpreter and
  JIT helpers.

### 5.4 JIT

- Add `src/jit/analysis/kinds.lua` after region analysis. It computes:
  - per-slot kind at each op;
  - loop-carried kinds with a bounded fixpoint;
  - raw-slot sets at each bail point;
  - ctype metadata for pointer/vector kinds.
- Replace `numericReg` boolean usage with a kind array in the plan:
  - `guardKind(off, kind)`: no check when the slot already has that kind;
    otherwise load the Value and verify `isNum` or the cdata type.
  - `guardFloatKind`/`guardIntKind`/`guardPtrKind`/`guardVecKind`.
- Extend `emit/ops_core.lua`:
  - `MOVE`: raw copy;
  - `LOADK`: int constants become raw immediates (new const tag);
  - ADD/SUB/MUL: GPR for int kinds, SSE for `K_NUM`, conversion for mixed;
  - DIV/IDIV/MOD/POW: exact helper unless the emitter proves the safe case;
  - BAND/BOR/BXOR/BNOT/SHL/SHR/SAR: GPR for int kinds;
  - UNM: GPR negate or sign flip for double;
  - EQ/LT/LE: exact signed/unsigned GPR compares;
  - `CONCAT`, `LEN`, table ops: box raw operands first.
- `emit/ops_misc.lua`: ADDK/SUBK/MULK/MODK with int constants; numeric-for
  remains double.
- `emit/calls.lua`: FFI calls take raw arguments; FFI returns produce the
  signature's kind; Lua/JIT calls box arguments.
- Bail/prologue/epilogue: emit `jitRtBoxSlot(slot, kind)` for raw slots before
  returning to the interpreter. Use the per-bail raw-set; the helper is cold.
- Add runtime helpers:
  - `jitRtBoxI64`, `jitRtBoxU64`, `jitRtBoxPtr`, `jitRtBoxF32`,
    `jitRtBoxVec`;
  - `jitRtToNum` for explicit `tonumber`;
  - `jitRtIntDiv`, `jitRtIntMod`, `jitRtIntPow` for edge cases.
- Keep the existing double path bit-identical for plain Lua numbers.

### 5.5 Compiler, bytecode and literals

- Lexer: recognize `LL`/`ULL` suffixes (case-insensitive) on decimal, hex and
  binary literals. LuaJIT also treats binary literals as ordinary integers;
  add binary parsing if it is not already present.
- AST/constants: represent a 64-bit literal with exact bits and signedness.
- `Proto.consts`: add a constant kind that carries `int64_t`/`uint64_t`. The
  compiler can store an exact cdata object if the VM's GC marks it, but a
  dedicated const tag is cleaner for `ljbc` and the JIT.
- `ljbc`: add tag `6` = int64/uint64 (sign byte + 8 bytes). Bump the format
  version only if needed; the loader must reject/accept the old format
  explicitly. Update `src/compiler/serialize.lua`, `vm/bytecode.c`, JIT
  bytecode decoding and golden tests.
- JIT `LOADK`: emit a raw `K_I64`/`K_U64` immediate.
- `dump.lua`/`disasm.lua`: print `LL`/`ULL` constants.
- Tests: literal parsing, bytecode round-trip, JIT and interpreter constants,
  negative/hex/binary/overflow boundaries.

### 5.6 Stdlib extensions

- `tonumber` cdata rules (LuaJIT parity).
- `tostring` numeric display policy (lj-defined: normal numbers, exact decimal
  for 64-bit, no suffix; not LuaJIT parity).
- `bit.*` 64-bit cdata rules.
- `pairs`/`ipairs` defer to cdata metatype.
- `print` uses the same `tostring`.
- Error messages for invalid conversions match behavior, not necessarily exact
  LuaJIT text.

### 5.7 Acceptance

- All 64-bit boundaries are exact: `2^53`, `2^53+1`, `2^63-1`, `2^63`,
  `2^64-1`, `-1`, signed/unsigned mixes.
- A hot `u64` accumulator loop compiled by the JIT performs no cdata
  allocation, no `double` conversion and no C helper call in the loop body.
- A forced guard failure boxes the accumulator and the interpreter continues
  with the exact value.
- Scalar call benchmarks stay within 1.25x of LuaJIT for the existing shapes.
- `tonumber`/`bit` differential tests pass against LuaJIT.
- `tostring` follows the lj numeric display policy (normal numbers, exact
  decimal for 64-bit, no suffix) and is tested against that policy, not
  against LuaJIT's output.

---

## 6. Workstream B: pointers, references and write-through aggregates

### 6.1 `CDataRef`

Add `O_CDV` (`CDataRef`), mapped to `type() == "cdata"`:

```c
typedef struct {
    OBJ_HEADER;
    const CType *ct;
    Value owner;        // keeps the storage and its finalizer alive
    uint8_t *ptr;       // start of the referenced object
    uint8_t flags;      // READONLY, EXTERNAL, ARRAY_ELEMENT, FIELD, ...
} CDataRef;
```

- Owned `CData` keeps its current layout. JIT offsets for owned cdata do not
  move.
- A ref has no inline payload. `cdataGet`/`cdataSet`, `ffi.sizeof`,
  `ffi.string`, `ffi.cast`, calling and JIT access dispatch on the object kind.
- `owner` may be an owned cdata, another ref, a pointer cdata, a `CLib` or a
  callback. GC marks it. For external memory the owner is the pointer cdata
  that carries the finalizer, if any.
- A ref can be read-only (const field/global) or writable. Writes to read-only
  refs raise.

### 6.2 Direct pointer and aggregate access

Required behavior:

```lua
local p = ffi.cast("T *", address)
p.x              -- read field through the pointer
p.x = 7          -- write field through the pointer
p[i].x           -- element field, write-through
s.p.x = 7        -- nested struct field, write-through
a[i].x = 7       -- array-of-struct element field, write-through
```

Rules:

- `cdataTarget` resolves:
  - `p[number]`: pointer/array element at `ptr + i * sizeof(base)`; return a
    ref when the element is an aggregate/array/struct/union, a scalar value for
    scalars, a pointer cdata for pointer fields.
  - `p[string]`: if `p` is a pointer/ref to a struct/union, dereference and use
    the field offset; otherwise error.
  - `s[string]`: struct/union field; aggregate fields return refs.
  - `ref[number|string]`: delegate through `ptr`.
- Element size must be known; `void *` and function pointer arithmetic error
  unless an extension explicitly defines byte arithmetic.
- No release bounds check. `LJ_FFI_DEBUG=1` may check array bounds.
- Whole-aggregate assignment copies (`s.p = other`); field/element assignment
  writes through (`s.p.x = 7`).
- Const-qualified fields/globals are read-only.
- Function-pointer fields are real values: read returns a callable cdata;
  write accepts a function pointer cdata or a Lua function (callback).

### 6.3 Pointer arithmetic, difference, comparison and null

- `p + n`, `p - n`, `n + p`: result is a pointer cdata of the same type;
  address scales by `sizeof(base)`.
- `p - q`: element count `(addr(p) - addr(q)) / sizeof(base)` when compatible;
  error for `void *`, function pointers or incompatible bases.
- `p == nil`: true for a null pointer cdata; `nil` converts to `NULL` in
  pointer contexts.
- Pointer comparisons compare addresses as unsigned integers; `nil` is `NULL`.
- Pointer equality across compatible/incompatible pointer types: compare
  addresses; incompatible non-pointer comparisons are false, not errors.
- `ffi.cast("uintptr_t", p)` / `ffi.cast("void *", n)` preserve the full
  address; pointer-to-integer and integer-to-pointer casts use `uintptr_t`
  semantics.
- `ffi.cast("T *", array)` decays to the array base address; array values
  decay to pointers in call arguments and compatible assignments.

### 6.4 Function pointers

- A function cdata holds a `CType` (`CT_FN`), a code pointer and a `CSig`.
- Calling it marshals exactly like a bound `FFun`, using the same `CallPlan`.
- A struct field of function type loads a callable cdata; writes accept a
  function pointer cdata or a Lua function (callback cast).
- `ffi.cast("ret (*)(args)", luaFunction)` creates a callback cdata.
- `ffi.C.fn` and `ffi.load(...).fn` return function cdata; `type()` is
  `"cdata"`, not `"function"`.

### 6.5 C++ references

Support `T &` as declared by `ffi.cdef`:

- Layout is the pointer layout.
- Reading a reference value dereferences the target; writing through it writes
  the target.
- A reference is not re-seatable after initialization.
- Passing a reference to a C function uses the pointer ABI.
- Initialization from a one-element array/compatible cdata follows LuaJIT's
  documented rule.
- `ffi.typeof("int &")` and `ffi.istype` work.

### 6.6 JIT

- Add kinds `K_PTR(ct)` and `K_CDATA(ct)`; refs and aggregate values use
  `K_CDATA` unless a field chain is fused.
- `GETTAB`/`GETFIELD` fast paths:
  - resolve a constant field name to a `CField` offset at compile time;
  - scalar loads produce the field's LuaJIT conversion kind (narrow ints and
    floats -> `K_NUM`; i64/u64/enum -> `K_I64`/`K_U64`; pointers -> `K_PTR`);
  - aggregate loads allocate a ref only when the value escapes; a following
    field access is fused into one address computation;
  - pointer-to-struct string keys go through the same path;
  - dynamic field names or unknown ctypes fall back to the helper.
- `SETTAB`/`SETFIELD`:
  - scalar stores write the target memory directly;
  - whole-aggregate stores copy;
  - field-chain stores fuse (`s.p.x = v` resolves the chain offset);
  - refs in the middle of a chain do not allocate for direct stores.
- Pointer arithmetic/compare/difference: raw GPR ops with scaled offsets.
- `ffi.sizeof`/`tostring`/`ffi.string`/calls box refs appropriately.

### 6.7 Acceptance

- `p.x`, `p.x =`, `p[i].x`, `s.p.x`, `a[i].x` all pass differential tests.
- A nested write is visible through the parent and through a second alias.
- A null pointer cdata compares equal to `nil`.
- Pointer difference returns element counts.
- Function-pointer fields round-trip and can be called.
- No allocation for a fused field chain used for a scalar load/store in a hot
  loop.
- Existing tests that depended on copy semantics are updated to the correct
  behavior.

---

## 7. Workstream C: arrays, aggregates and layout

### 7.1 Type kinds

Add to `CType`:

- `CT_ARRAY`: `base` = element type, `n` = element count, `size`, `align`.
- `CT_UNION`: fields with offsets 0; `size` = max field size; `align` = max.
- `CT_ENUM`: `base` = underlying integer type; `n` = member count; member names
  and values in the registry or a side table.
- `CT_VECTOR`: `base` = element type, `n` = lane count; size/align per target.
- `CT_COMPLEX`: `base` = float/double; size/align; `re`/`im` accessors.
- `CT_REF`: `base` = referenced type; pointer layout.
- `CT_FN` keeps the scalar `sig` fast path and adds `CSig *csig`.
- `CT_BITFIELD` is not a standalone type; bit metadata lives in `CField`.

`CField` extension:

```c
typedef struct {
    Str *name;
    uint32_t offset;
    const CType *type;
    uint16_t bitOffset;   // 0 for non-bitfields
    uint8_t bitWidth;     // 0 for non-bitfields
    uint8_t flags;        // CONST, ANONYMOUS, PACKED, ...
} CField;
```

### 7.2 Arrays without runtime length

- Low-level constructors: `ffi.arraytype(base, n)` for a fixed array and
  `ffi.union({ {name, type}, ... })` for a union. (Unions use the same field
  list shape as `ffi.struct`.)
- Fixed array: `CT_ARRAY(base, n)`, canonical keyed by `(base, n)`.
- The current wave implements fixed arrays only. VLA/VLS forms are rejected
  loudly until their derived-type path lands; array table initializers are
  1-based in this slice, with zero-based `[0]` and single-element repeat still
  to come.
- VLA: `CT_ARRAY(base, 0)` for the declaration, and a derived type instance
  `CT_ARRAY(base, n)` created/cached by `ffi.new`/`ffi.typeof`/initialization.
  The instance carries `n`; the cdata carries only `ct`.
- VLS: a struct type with a trailing array field; the derived type instance
  carries the trailing length and the computed size. Field offsets before the
  trailing array are fixed; the trailing array offset is fixed.
- No `len` field in `CData`/`CDataRef`. `ffi.sizeof(cdata)` uses `ct->size`.
- `ffi.sizeof("T[?]", n)` creates/uses the derived type and returns its size.
- Array indexing uses `ct->base` and `ct->n`; release builds do not check.
- `ffi.array` is reimplemented over array ctypes, or retained as a deprecated
  Lua wrapper. Its `_n` field must not become part of the new cdata model.

### 7.3 Layout rules

- Natural alignment for scalars, arrays and structs; union alignment is the
  maximum field alignment; array alignment is element alignment.
- Struct field offsets are computed with C padding; `size` is rounded to
  `align`.
- Bitfields use the declared storage unit size, target endianness, zero-width
  separator rules and packing. Bitfields that cross storage units follow C's
  allocation rules; if a construct cannot be represented, reject it loudly
  rather than computing a wrong layout.
- `__attribute__((packed))`, `__attribute__((aligned(n)))`,
  `__declspec(align(n))` and `#pragma pack(n)` adjust offsets/alignment.
- Vectors align to their size (or the target's vector ABI), with an explicit
  override where the ABI requires it.
- `long double`, complex and vector sizes come from the target C ABI table.
- `ffi.alignof`/`ffi.offsetof` return the computed values; `offsetof` on a
  bitfield returns offset, bit position and bit size.
- The layout engine is tested against `cc`'s `sizeof`/`alignof`/`offsetof` for
  every declaration in the corpus, per target.

### 7.4 Access and initialization

- `cdataGet`:
  - scalar -> Lua number/value per LuaJIT conversion table;
  - pointer -> pointer cdata;
  - array/struct/union -> `CDataRef`;
  - function pointer -> callable cdata;
  - bitfield -> scalar value.
- `cdataSet`:
  - scalar -> exact conversion/store;
  - aggregate -> copy from compatible cdata;
  - pointer -> address;
  - function pointer -> code pointer/callback;
  - bitfield -> read-modify-write storage unit.
- `ffi.new` initializers:
  - zero-fill with no initializer;
  - scalar initializer;
  - aggregate cdata copy;
  - table initializer: zero-based if `[0]` present, otherwise one-based; a
    single element repeats for a fixed array; remaining elements zero;
  - nested table/cdata for aggregate fields/elements;
  - byte arrays accept a Lua string (copy plus NUL, truncated by fixed size);
  - VLA only initializes the provided elements;
  - unions initialize the first field for flat initializers, or the named
    field for table initializers;
  - excess array initializers error; LuaJIT's struct/union table excess rules
    are matched;
  - `__new` metatype is called when defined.
- Constructor syntax `T(...)` is equivalent to `ffi.new(T, ...)`.

### 7.5 JIT

- `CT_ARRAY`, `CT_UNION`, `CT_ENUM`, `CT_VECTOR` kinds are available to the
  kind analysis.
- Array/pointer/index loads and stores use raw element ops; no ref allocation
  unless the result escapes.
- Struct field chains fuse to constant offsets; bitfield access emits
  mask/shift/read-modify-write when constant, else a helper.
- Array length is never loaded from memory; it is a compile-time constant from
  the ctype. This is the JIT advantage of the no-runtime-length decision.
- VLA types have a compile-time `n` for the compiled region; if the region can
  see more than one length, it guards/falls back.

### 7.6 Acceptance

- C layout differential tests pass for structs, unions, bitfields, arrays,
  packing and vectors on every target.
- `ffi.sizeof(cdata)` for fixed and VLA arrays is correct without a cdata
  length field.
- `ffi.new` initializer matrix matches LuaJIT.
- No copy semantics remain for nested/pointer/array element writes.
- Struct/array benchmark targets in §18 are met.

---

## 8. Workstream D: calls, ABI breadth and symbols

### 8.1 Signature and call-plan construction

- `ffi.cdef` function declarations and `ffi.fn` populate `CSig`.
- `ffiBindSig` resolves the symbol and creates `FFun`.
- `ffiPlanSignature` runs at bind time and fills `CallPlan` for the selected
  ABI. It classifies each fixed argument, the return, varargs and aggregate
  chunks.
- A signature the target cannot express is rejected at bind time with a
  message naming the argument and the ABI limit.
- Scalar-only signatures set `SIMPLE` and keep the current `CallArgs` path.
- The plan is immutable after binding; the JIT reads it and never recomputes
  ABI classification.

### 8.2 Stack arguments

- SysV64: 6 GP + 8 FP registers; remaining args on the stack in 8-byte slots;
  stack 16-byte aligned at the call; `al` = number of FP registers.
- AAPCS64: 8 GP + 8 FP registers; remaining args on the stack; HFA rules;
  stack 16-byte aligned.
- RISC-V64 LP64D: a0-a7 + fa0-fa7; stack; variadic floating-point arguments
  go in integer registers.
- Win64: 4 positional GP/FP registers; 32-byte shadow space; positions 5+ on
  the stack; FP varargs duplicated in GP; aggregates 1/2/4/8 bytes in GP,
  larger by reference.
- wasm32: static import registry; stack arguments modeled by the host glue;
  unsupported shapes fail at bind time.
- JIT: add stack-argument emission for simple scalar signatures on x86-64
  SysV/Win64. Complex signatures use the ABI helper.
- No per-call stack allocation beyond the ABI's required padding.

### 8.3 By-value aggregates and returns

- `CSig` marks aggregate arguments/returns. `CallPlan` classifies:
  - SysV eightbytes: INTEGER/SSE classes, register then stack; >16 bytes on
    the stack; return via hidden pointer or registers.
  - Win64: 1/2/4/8-byte aggregates in a register; others passed by reference;
    returns via hidden pointer or RAX.
  - AAPCS64: HFA/HVA in FP/vector registers; other aggregates per the ABI;
    returns in registers or hidden pointer.
  - RISC-V64: aggregates per LP64D; returns in a0/a1 or hidden pointer.
  - wasm32: documented subset.
- C helper path is mandatory first; JIT inline for aggregates is optional and
  only after correctness/performance measurement (LuaJIT itself does not JIT
  aggregate by-value calls).
- Struct returns are copied into a new owned cdata with the correct type.
- Tests use C fixtures compiled with the target compiler for sizes/classes.

### 8.4 Varargs

- `CSig` has a `vararg` flag. Calls require at least the fixed arguments.
- Fixed arguments use their declared types. Vararg arguments use LuaJIT's
  default conversions:
  - Lua number -> `double`;
  - `float` cdata -> `double`;
  - integer cdata -> its 64-bit type;
  - boolean -> bool/int per LuaJIT;
  - `nil` -> NULL;
  - string -> `const char *`;
  - array cdata -> element pointer;
  - struct/union cdata -> pointer;
  - function cdata -> function pointer;
  - other cdata -> its own type.
- ABI handling: SysV `al`, Win64 FP duplication, AAPCS64 no count register,
  RISC-V FP varargs in integer registers.
- `ffi.new("int", x)` is the supported way to force an integer vararg;
  `ffi.cast` works too.
- JIT: helper first for vararg calls; later inline only when the call site's
  argument kinds are statically known and the ABI is simple.
- `printf`/`snprintf` fixtures test int/double/string/pointer arguments.

### 8.5 Data symbols, constants and errno

- `ffi.cdef` variable declarations register name, type and constness.
- `CLib.__index`:
  - function -> function cdata;
  - variable -> load value through the symbol address;
  - constant (`static const`/enum) -> value, read-only.
- `CLib.__newindex` writes variables through the address; constants error.
- `__asm__("symbol")` redirection is supported for function/variable
  declarations.
- `ffi.C` is the process namespace; `ffi.load(name[, global])` opens a library.
- `ffi.errno([newerr])` reads/sets errno; the value survives GC, JIT and
  internal allocations. Document that `GetLastError` is not automatically
  proxied.
- `CLib` lifetime: the namespace owns the library handle; function/variable
  cdata keep the namespace alive if they escape. If this creates a GC cycle,
  the test suite covers it; a safe fallback is to keep handles open for the
  process and document the divergence. Decide in Phase 8.

### 8.6 Per-ABI contract

The ABI units keep one canonical interface:

```c
void ffiCallSysV64(void *fn, CallPlan *plan, CallArgs *a);
void ffiCallAAPCS64(void *fn, CallPlan *plan, CallArgs *a);
void ffiCallRiscV64(void *fn, CallPlan *plan, CallArgs *a);
void ffiCallWin64(void *fn, CallPlan *plan, CallArgs *a);
void ffiCallWasm(void *fn, CallPlan *plan, CallArgs *a);
```

`CallArgs` grows only as needed for stack/aggregate staging; the scalar fast
path layout stays stable for the JIT. Each ABI unit owns register placement,
stack layout, aggregate classification, vararg rules and vector registers.

### 8.7 JIT calls

- Simple scalar/pointer signature: keep the current direct call; extend the
  argument guard/emission to raw `K_I64`/`K_U64`/`K_PTR` and stack args.
- Aggregate/vararg signature: call a `jitRtCallForeignPlan` helper; do not
  inline initially.
- Callback-capable signatures (`MAY_CALLBACK`): never inline; the helper runs
  the call so the interpreter can detect re-entry. This mirrors LuaJIT's
  blacklist rule.
- FFI call results produce their signature kind; only box when the Lua value
  is observed.
- Cache the plan per call site; no signature lookup at runtime.

### 8.8 Acceptance

- A C function with 7-10 integer arguments works on SysV; 9-12 FP arguments
  works; mixed arguments place correctly.
- By-value struct calls/returns match a C fixture for sizes 8, 16, 24 and 40
  on all native targets.
- Vararg calls with int/double/string/pointer arguments match C output.
- Data symbols read/write correctly; constants are read-only.
- `ffi.errno` survives a call and an allocation.
- JIT scalar calls do not regress; complex calls are correct, even when the
  helper is slower.

---

## 9. Workstream E: callbacks

### 9.1 Object model

`O_CB` is a cdata function pointer with a Lua closure:

```c
typedef struct {
    OBJ_HEADER;
    const CType *ct;        // CT_FN with CSig
    Value closure;          // anchored Lua function
    void *code;             // native trampoline
    uint32_t id;            // registry slot
    uint8_t flags;          // FREED, EXPLICIT, IMPLICIT, ...
} Callback;
```

- `type()` is `cdata`.
- `cb:free()` unanchors the closure and invalidates the code pointer; the slot
  may be reused.
- `cb:set(func)` replaces the closure without changing the C type/code.
- Implicit conversion of a Lua function to a function-pointer argument creates
  a permanent callback, as documented by LuaJIT.
- Explicit `ffi.cast("ret (*)(args)", func)` creates a callback the caller can
  `free`/`set`.
- A callback resource limit per architecture; allocation failure is a clear
  error.

### 9.2 Trampolines and invocation

- Generate one trampoline per callback signature/instance using the existing
  executable-memory path and assembler, or a small C/asm stub per ABI.
- The trampoline saves the ABI's argument registers/stack, calls
  `ffiCallbackInvoke(id, args, ret)`, and returns the converted result.
- `ffiCallbackInvoke` converts C values to Lua values, calls the anchored
  closure, converts the result and handles errors.
- Support scalar/pointer/function-pointer arguments and returns first.
  Vararg callbacks and by-value aggregate callbacks are rejected initially,
  matching LuaJIT's documented callback limitation.
- Reentrancy: a callback may call Lua; protect the VM stack/error frames.
  Errors across the C frame follow LuaJIT's caveat; tests cover pcall/error
  behavior.
- JIT: any call site whose plan has `MAY_CALLBACK` is not inlined and is
  marked so a compiled Lua function called from C cannot be entered from a
  JIT-compiled FFI call. If a callback is discovered at runtime, the call
  bails/fails loudly rather than panicking; the long-term rule is the same as
  LuaJIT's blacklist.
- Callback trampolines are executable memory owned by the callback registry;
  free returns it to the pool. W^X and platform protections follow `src/asm/mem.lua`.

### 9.3 ABI coverage

- x86-64 SysV and Win64 first (JIT target).
- AArch64/RISC-V later; a hand-written or generated ABI stub per target.
- wasm32 static registry: callbacks only if the host glue can express them;
  otherwise fail at bind time.

### 9.4 Acceptance

- `bf_apply(callback, x)` and qsort-like fixtures work.
- `cb:free` invalidates the pointer and `cb:set` redirects it.
- Implicit callbacks stay anchored; explicit callbacks are collectible after
  free.
- GC stress and ASAN/UBSAN clean.
- JIT does not inline a callback-capable call.

---

## 10. Workstream F: cdata metatables and metatype

### 10.1 Ctype metatable

- Add `Value meta` to `CType`; GC marks it.
- `ffi.metatype(ct, mt)` associates a metatable with a struct/union/complex/
  vector ctype.
- Association is permanent; the metatable and any `__index` table contents are
  immutable after association (enforce with existing table seal/freeze or a
  private copy).
- Predefined cdata operations take precedence over metamethods; a failed
  predefined operation falls through to the metatype lookup as LuaJIT
  documents.
- `__new` is called by `ffi.new`/ctype construction.
- `__gc` on a struct/union performs an implicit `ffi.gc`.
- Standard metamethods: `__index`, `__newindex`, `__len`, `__call`, `__eq`,
  `__lt`, `__le`, `__concat`, `__unm`, arithmetic, `__tostring`, `__pairs`,
  `__ipairs`.
- `getmeta` currently handles tables, string `__index` and ctype `__call`;
  extend it for `O_CD`, `O_CDV`, `O_CB`, `O_FFN` and `O_LIB` as appropriate.
- `pairs`/`ipairs` natives consult cdata metatype methods.

### 10.2 JIT and metatype

- If a ctype has a metatable, the JIT may still specialize predefined field/
  pointer operations (they take precedence). Arithmetic/comparison/concat/
  tostring with a metatype fall back to the interpreter/helper unless the
  metatable is a plain known function and the emitter can prove the call.
- `__index` tables and non-string keys in `__index` are helper paths initially;
  LuaJIT also leaves some of these uncompiled.

### 10.3 Acceptance

- `ffi.metatype` tests for all standard metamethods, `__new`, `__gc`,
  `__tostring`, `__pairs`/`__ipairs`, arithmetic and comparison precedence.
- Association immutability and error behavior.
- JIT/interpreter equivalence with and without metatypes.

---

## 11. Workstream G: Lua C-declaration front-end

### 11.1 Modules

Add a bundled Lua front-end, separate from the low-level API:

```
src/stdlib/ffi/cdef_lexer.lua     C tokens, literals, comments, pragmas
src/stdlib/ffi/cdef_parser.lua    declarations and declarators
src/stdlib/ffi/cdef_types.lua     type registry, canonicalization, layout
src/stdlib/ffi/compat.lua         ffi.cdef/new/typeof/cast/load/C/... 
src/stdlib/ffi/abi.lua            target C type facts / ffi.abi helpers
src/stdlib/ffi/intrinsics.lua     SIMD intrinsic registry (Phase 7)
```

`src/init.lua`'s `STDLIB_MODULES` and `src/stdlib/init.lua`'s `loadModule` are
extended for nested module names (or the modules are given flat names if the
bundler is kept flat). `src/stdlib/ffi.lua` remains the low-level libc/API
module and installs the compatibility functions on the shared `ffi` table when
the phase enables them.

### 11.2 Supported C syntax

Target the C99 declaration subset LuaJIT accepts, plus its extensions:

- declaration specifiers: `void`, `char`, `short`, `int`, `long`, `float`,
  `double`, `_Bool`/`bool`, `signed`, `unsigned`, `complex`/`_Complex`,
  `struct`, `union`, `enum`, typedef names, `const`, `volatile`, `restrict`,
  `inline`, `extern`, `static`;
- declarators: pointers, arrays (fixed, `[0]`, `[?]`), function prototypes,
  function pointers, parenthesized declarators, parameter names optional;
- multiple declarators (`int a, b;`);
- `typedef` declarations and redefinitions;
- `struct`/`union` definitions, forward declarations, anonymous members,
  transparent anonymous fields, scoped `static const`;
- `enum` definitions, constants, incomplete enums, underlying types where
  accepted;
- bitfields, zero-width separators;
- VLA/VLS (`[?]`) and trailing flexible arrays;
- GCC attributes: `packed`, `aligned`, `mode`, `vector_size`, `cdecl`,
  `fastcall`, `stdcall`, `thiscall`; `__extension__`, `__alignof__`,
  `__asm__("name")` symbol redirection;
- MSVC: `__int8/16/32/64`, `__cdecl/__fastcall/__stdcall/__thiscall`,
  `__ptr32/__ptr64`, `__declspec(align(n))`, `#pragma pack`;
- predefined types: `va_list`, `__builtin_va_list`, `__gnuc_va_list`,
  `ptrdiff_t`, `size_t`, `wchar_t`, int8..uint64, intptr_t, uintptr_t,
  `ssize_t`;
- constant expressions for enum values, array sizes, bitfield widths,
  `sizeof`, `offsetof`, integer arithmetic and casts.

Unsupported and rejected loudly:

- `#include`, `#define`, general preprocessing except `#pragma pack`;
- K&R function declarations without prototypes;
- wide character/string literals; C++ templates/exceptions; `_Generic` and
  other constructs not needed by C declarations;
- `long double` conversions/arithmetic (layout only);
- complex arithmetic (layout/index/init only initially);
- vector operations beyond load/store/init until Phase 7;
- constructs whose layout cannot be represented.

### 11.3 Parser and registry

- Lexer produces tokens with line/column and comments/pragma handling.
- Parser builds declaration ASTs; declarations are materialized lazily so a
  large cdef that declares unused types does not build every ctype.
- Type registry:
  - typedef names -> `CType`;
  - `struct/union/enum` tags -> `CType` (with forward placeholders patched on
    definition);
  - anonymous structs distinct per evaluation;
  - named types canonical and shared;
  - re-declarations: identical -> idempotent; conflicting -> error naming both
    locations (stricter than LuaJIT's silent-ignore behavior; document).
- Symbol registry:
  - functions -> `CSig`;
  - variables -> type/constness/address redirection;
  - constants -> value.
- Layout is requested from the VM (natives) so the parser cannot drift from
  the ABI; the Lua side caches results.
- Target C type facts (`sizeof(long)`, `char` signedness, `wchar_t`,
  `long double`, pointer size, endianness, vector ABI) come from a native
  `ffi.raw.c_types` table populated by the C compiler's target, not a guessed
  host table. `src/platform.lua` may mirror it for build-time generation and
  tests.
- Error messages include the declaration text and line/column. They need not
  match LuaJIT's generic strings.

### 11.4 API surface

Implement LuaJIT's API over the VM primitives:

| function | behavior |
|---|---|
| `ffi.cdef(def)` | parse declarations, merge registry, no symbol binding |
| `ffi.C` | `CLib` process namespace, lazy symbol binding |
| `ffi.load(name[, global])` | `CLib` for a library; LuaJIT name canonicalization |
| `ffi.new(ct[, nelem][, init...])` | ctype/cdata/cdecl; initializer rules |
| `ffi.typeof(ct)` | ctype/cdata/cdecl; parameterized `$` support; cache |
| `ffi.cast(ct, init)` | conversion table; pointer/array/function casts; callbacks |
| `ffi.metatype(ct, mt)` | associate ctype metatable |
| `ffi.gc(cdata, fin)` | existing, extended to callback/function-pointer finalizers |
| `ffi.sizeof(ct[, nelem])` | nil for void/function; VLA nelem |
| `ffi.alignof(ct)` | alignment |
| `ffi.offsetof(ct, field)` | offset, bit position, bit size |
| `ffi.istype(ct, obj)` | C compatibility rules; false for non-cdata |
| `ffi.errno([newerr])` | read/set errno |
| `ffi.string(ptr[, len])` | existing |
| `ffi.copy(dst, src[, len])` | add string form (`#src+1`) |
| `ffi.fill(dst, len[, c])` | existing |
| `ffi.abi(param)` | target flags + extension CPU features |
| `ffi.os` / `ffi.arch` | LuaJIT spellings; target/host aliases if needed |

`ffi.typeof`/`ffi.new`/`ffi.cast` accept a cdecl string, a ctype, or a cdata
template. `ffi.new`/constructors accept the LuaJIT initializer forms. The
existing low-level `ffi.lib`/`ffi.fn`/`ffi.struct` objects are accepted
wherever a ctype/function is expected.

### 11.5 Namespaces

- `CLib` is a GC object mapped to `type() == "userdata"`, with `__index`,
  `__newindex`, `__tostring` and `__gc`.
- `__index` resolves the declaration, then the symbol, caches the result in the
  namespace's cache table, and returns:
  - function cdata for functions;
  - value for variables;
  - constant for constants.
- `__newindex` writes variables and errors for constants/functions.
- The JIT gets a namespace plan: guard the `CLib` identity and symbol string,
  load the cached binding, then use the normal FFI call/value path. The first
  access may call a helper to populate the cache.
- `ffi.C` is the process namespace; `ffi.load` creates isolated namespaces.
- Missing declarations and symbols are errors; no ambient fallback.
- `global` controls `RTLD_GLOBAL`/`RTLD_LOCAL` (default local, matching
  LuaJIT); the low-level `ffi.lib` keeps its current behavior or gains an
  option.
- Namespace lifetime: function/variable cdata hold the `CLib` alive. If the
  namespace and all bindings are unreachable, the handle may be closed. Tests
  cover cycles, pinned JIT code and finalizer ordering. If closing cannot be
  made safe, keep handles process-lifetime and document the divergence.

### 11.6 Caching and rollout

- Cache parsed cdef strings by content hash; repeated `ffi.cdef` with the same
  text is a no-op.
- Cache `ffi.typeof` results by canonical cdecl string (except anonymous
  structs, which are distinct per evaluation).
- Cache named/derived ctypes and VLA instances.
- Start as `ffi.compat`; update `src/compiler/serialize.lua` and other internal
  probes to use a capability check. Alias `ffi.cdef` only after the core
  corpus passes (typedefs, structs, unions, enums, arrays, function pointers,
  bitfields, VLA/VLS, attributes).
- `LJ_FFI_COMPAT=0` disables the front-end for bisection.
- Parser speed is a startup cost; measure against large cdefs. If it is
  measurable, generate type modules at build time or move the parser to C
  later. Do not put the parser on the hot path.

### 11.7 Acceptance

- The core corpus and real-binding corpus parse, construct and call correctly.
- `ffi.cdef` does not break feature detection in lj's own modules.
- `ffi.new` initializer matrix, `ffi.cast` matrix and `ffi.istype` match
  LuaJIT.
- Namespace lazy binding, caching and error paths work.
- A large cdef parses once and repeated calls are cache hits.

---

## 12. Workstream H: SIMD, vector types and intrinsics

### 12.1 Vector types

- C parser: `__attribute__((vector_size(N)))`, `__attribute__((mode(...)))`,
  and (where supported) Clang `ext_vector_type(N)`.
- Explicit API: `ffi.vector(elem, n)` and conveniences such as
  `ffi.i8x16`, `ffi.u8x16`, `ffi.i16x8`, `ffi.i32x4`, `ffi.f32x4`,
  `ffi.f64x2`, `ffi.f64x4` (final names in Phase 7).
- Layout: size = `n * sizeof(elem)`, alignment per target/ABI, scalar
  initialization/broadcast, table/array initializer, cdata copy, element
  indexing. Vectors are cdata values; `ffi.sizeof/alignof` work.
- Arithmetic subset: element-wise add/sub/mul/div for integer and float
  vectors, bitwise ops for integer vectors, comparisons yielding masks, lane
  extract/insert, shuffle/blend, cast/bitcast, unaligned load/store.
- Complex numbers are separate `CT_COMPLEX`; parse/layout/index/tostring and
  initialization first, arithmetic later.

### 12.2 ABI

- SysV x86-64: vectors use XMM/YMM registers per the ABI; varargs/`al`
  handling; stack spill for excess.
- Win64: XMM0-3 for the first four positions; aggregate/vector rules.
- AAPCS64: NEON q registers; HFA/HVA.
- RISC-V64: vector calling convention is extension-dependent; support the
  scalar fallback first, then RVV.
- wasm32: SIMD128 if the host glue exposes it; otherwise scalar fallback.
- Alignment/stack transitions: `vzeroupper` after AVX use where required.

### 12.3 Intrinsic registry

A fixed registry, not arbitrary code generation:

```lua
ffi.intrinsic("sse2.add_epi32", { ffi.i32x4, ffi.i32x4 }, ffi.i32x4)
```

- Each intrinsic has a name, signature, target feature requirement, JIT
  emitter and interpreter helper.
- JIT recognizes the intrinsic object at a call site and emits the target
  instruction sequence; if the target/CPU feature is unavailable, it fails at
  creation or falls back to the helper.
- Interpreter helpers use C intrinsics (`<immintrin.h>`, NEON, RVV) or scalar
  loops; no JIT required.
- Initial x86-64 set: SSE/SSE2/AVX/AVX2 load/store, `set1`, `setzero`,
  add/sub/mul/div, and/or/xor, compare, movemask, shuffle/blend, extract/
  insert, conversions. AVX-512 is a later feature-gated extension.
- CPU feature detection: `cpuid` on x86, `getauxval`/`HWCAP` on AArch64,
  target descriptors; expose via `ffi.abi` extension params and/or `ffi.cpu`.
- JIT vector register allocation: XMM/YMM pool with a fixed temp budget and
  spill/bail when pressure exceeds it. The existing assembler gains VEX/AVX
  encodings; SSE scalar encodings stay.
- No vector operation is required for LuaJIT compatibility (LuaJIT's current
  vector support is load/store/init only). This is an additive extension, so
  it must not destabilize scalar JIT paths.

### 12.4 Acceptance

- Vector layout matches the C compiler for each supported target/ABI.
- Vector arguments/returns match C fixtures.
- JIT and interpreter produce identical results for the intrinsic subset.
- Feature detection prevents unsupported instruction emission.
- Vector benchmarks are measured against a C fixture; no regressions in
  scalar benchmarks.
- Unsupported vector/complex operations error clearly.

---

## 13. Workstream I: compiler, stdlib and runtime integration

- `src/compiler/lexer.lua`: `LL`/`ULL` suffixes, binary literals if needed.
- `src/compiler/constants.lua`, `serialize.lua`: 64-bit constant tag.
- `src/compiler/opcode.lua` / `disasm.lua` / `dump.lua`: print exact 64-bit
  constants.
- `vm/bytecode.c`/`bytecode.h`: decode/encode the new constant tag; maintain
  format compatibility where practical.
- `src/stdlib/base.lua`: `tonumber`/`pairs`/`ipairs` cdata rules and the lj
  numeric `tostring` policy.
- `src/stdlib/bit.lua`: 64-bit cdata rules.
- `src/stdlib/ffi.lua`: low-level API additions; install compat functions when
  enabled; deprecate the `ffi.array` table wrapper in favor of array ctypes.
- `src/stdlib/package.lua`: unchanged except FFI module preload/loaded entries.
- `src/init.lua`: bundle list for nested FFI modules.
- `src/stdlib/init.lua`: load the compatibility module in the right order
  (after `ffi`, before user code).
- `vm/libs.c`: register new natives; `ffi.os`/`ffi.arch`/`ffi.abi` updates.
- `README.md`: FFI section and compatibility pointer.
- `BENCHMARKS_PLAN.md` / `benchmarks/*`: new probes and cases.
- `PLAN.md`: reference this plan for the FFI workstream; update §15.1 when the
  ABI plan lands.

---

## 14. Workstream J: GC, lifetime and diagnostics

### 14.1 GC

- Mark `CDataRef.owner`, `CType.meta`, `CSig` argument/return types,
  `FFun.csig/plan`, `CLib.cache`, `Callback.closure`, and any new ctype side
  tables.
- Finalizers:
  - cdata `fin` continues to run deferred;
  - refs do not own the finalizer, but keep the owner alive;
  - `CLib` may close a handle on GC; ensure function cdata keep it alive;
  - callbacks free trampolines only on explicit `free` or when the callback is
    unreachable and safe; implicit callbacks are permanent.
- No cycles with finalizers that leak; tests cover namespace ↔ function
  cycles and callback closures.
- Large arrays/vectors are oversized GC objects; ensure the collector does not
  scan their payload as Values.
- Add `LJ_GC_STRESS=1`/a test-only collection hook because lj has no
  `collectgarbage`; use it in FFI tests to force collection between operations.

### 14.2 Diagnostics

- `LJ_FFI_PROF=1` counters:
  - calls: inline vs helper vs callback;
  - cdata loads/stores: JIT raw vs helper;
  - refs created/elided;
  - int box/unbox, double conversions;
  - vector ops/intrinsics;
  - array allocations;
  - cdef parse/type cache hits.
- `jit.ffi_stats()` or a profiler report can expose counters to tests.
- `LJ_FFI_DEBUG=1` bounds/poison checks.
- Error messages name the declaration/field/argument and the ABI limit.
- No silent no-op paths in `cdataGet`/`cdataSet`; unsupported types error.

---

## 15. JIT implementation plan in detail

### 15.1 Analysis passes

Current order: calls -> facts -> cmpbranch -> sink -> devirtualize -> luainline
-> frame -> region. Add:

1. `kinds` after `region`, before emission:
   - build a CFG for the compiled range;
   - compute per-slot kind states forward;
   - iterate loop headers to a bounded fixpoint;
   - record `kindAt[pc][slot]`, raw-slot sets per bail point, and ctype
     metadata;
   - mark a region/function uncompilable if kinds cannot be proven? No: fall
     back to the existing generic paths per op, not a whole-function refusal.
2. `ffiAccess` cache:
   - for each `GETFIELD`/`SETFIELD`/`GETTAB`/`SETTAB` with a constant key and a
     known cdata/pointer kind, resolve field offset/type/bitfield and array
     element type/size;
   - store an access descriptor for the emitter;
   - fall back to the helper for dynamic keys/unknown ctypes.
3. `namespace` cache:
   - for `ffi.C`/`ffi.load` field loads, resolve the declaration and cache the
     symbol binding; record a plan for the emitter.
4. `ffiCall` plans:
   - extend `reflect.ffunPlan` to read `CSig`/`CallPlan`;
   - mark `simple`, `vararg`, `aggregate`, `mayCallback`;
   - bind raw argument/return kinds.

### 15.2 Emitters

- `emit/calls.lua`:
  - direct scalar calls with raw GPR/XMM arguments;
  - stack arguments for simple SysV/Win64;
  - helper calls for complex/vararg/callback;
  - no inline for `MAY_CALLBACK`;
  - box Lua-call arguments.
- `emit/ops_core.lua`:
  - integer GPR arithmetic/bitwise/compare;
  - float XMM path unchanged;
  - mixed number/cdata conversion;
  - table ops box raw values.
- `emit/tables.lua`:
  - cdata field/pointer/array load/store fast paths;
  - fusing nested field chains;
  - no ref allocation for scalar chains;
  - bitfield mask/shift.
- `emit/loops.lua`:
  - integer loop-carried kinds; raw accumulator from FLOOP entry to exit;
  - numeric for stays double.
- `emit/guards.lua`:
  - `guardKind`, `guardCDataKind`, `guardPtrKind`, `guardVecKind`;
  - bail boxing.
- `emit/ops_misc.lua`:
  - int `LOADK`, ADDK/SUBK/MULK/MODK, vector ops.
- `emit/sink.lua`:
  - box raw values before table fields; cdata access descriptors.

### 15.3 Runtime helpers

Add to `vm/jitruntime.h`/`vm/jitrt.c`:

```c
Value jitRtBoxI64(int64_t v);
Value jitRtBoxU64(uint64_t v);
Value jitRtBoxF32(float v);
Value jitRtBoxPtr(void *p);
Value jitRtBoxVec(const void *p, const CType *ct);
int64_t jitRtToI64(Value v);
uint64_t jitRtToU64(Value v);
void jitRtCdataLoad(Value obj, const CType *ct, FieldRef ref, Value *out);
void jitRtCdataStore(Value obj, const CType *ct, FieldRef ref, Value v);
Value jitRtCdataRef(Value owner, const CType *ct, uint8_t *ptr);
int jitRtCallForeignPlan(FFun *f, const Value *args, int nargs, Value *ret, int nres);
```

- `FieldRef` is a compile-time descriptor: offset, type, bit offset/width,
  array/base info.
- `jitRtCdataLoad`/`Store` are the correctness fallback; the emitters inline
  the common scalar cases.
- `jitRtCallForeignPlan` uses the `CallPlan` and marshals varargs/aggregates.
- `jitRtBoxSlot(slot, kind)` is used by bail epilogues.
- Helpers preserve errno and do not parse signatures.

### 15.4 JIT data layout contracts

- Keep `CData` header/ct/fin/data offsets and `CType` existing field offsets.
- Export compile-time constants for `CDataRef`, `CType` new fields, `CField`,
  `CSig`, `FFun` and `CallPlan` in a header/Lua reflection module.
- Add static asserts for every offset the JIT reads.
- Update `src/jit/reflect.lua`/`exec.lua` if any owned layout changes; prefer
  separate objects to avoid moving existing offsets.

### 15.5 Performance rules

- No allocation in a JIT loop for scalar arithmetic/field/array access.
- No signature/type parsing in a JIT path.
- No cdata object allocation until a box point.
- No per-array length load.
- No helper call for the existing scalar FFI call shapes.
- Cache field offsets, namespace bindings, call plans and intrinsic plans.
- Any optimization that cannot be proven falls back to the interpreter/helper;
  correctness first.

---

## 16. ABI implementation plan in detail

### 16.1 Per-target rules

| ABI | GP args | FP args | Stack | Aggregates | Varargs | Return |
|---|---|---|---|---|---|---|
| SysV64 | rdi, rsi, rdx, rcx, r8, r9 | xmm0-7 | 8-byte slots, 16-byte aligned | eightbyte classes; >16B stack | `al` = FP count | rax, xmm0, or hidden pointer |
| Win64 | rcx, rdx, r8, r9 | xmm0-3 | 32-byte shadow, then slots | 1/2/4/8B in GP; larger by ref | duplicate FP in GP | rax, xmm0, hidden pointer |
| AAPCS64 | x0-x7 | d0-d7 | 8-byte slots, 16-byte aligned | HFA/HVA in FP/vector; other per ABI | no count register | x0/d0 or hidden pointer |
| RISC-V64 LP64D | a0-a7 | fa0-fa7 | 8-byte slots | LP64D classes | FP varargs in integer regs | a0/a1, fa0, hidden pointer |
| wasm32 | registry-defined | registry-defined | host glue | documented subset | documented subset | documented subset |

### 16.2 Implementation order

1. Define `CSig`/`CallPlan` and scalar plans; keep current scalar trampolines.
2. Add stack arguments to SysV64 and Win64; test with C fixtures.
3. Add by-value aggregates/returns to SysV64 and Win64; then AAPCS64/RISC-V.
4. Add varargs to SysV64/Win64; then AAPCS64/RISC-V.
5. Add data symbols/errno; then callbacks.
6. Add vector ABI (Phase 7).
7. wasm subset after native targets are stable.

### 16.3 ABI failure rules

- Unsupported signature at bind time: clear error naming the ABI and argument.
- Unsupported call at runtime (e.g., a new aggregate class) never silently
  passes by pointer; it errors.
- Stack overflow/too many args errors before writing beyond limits.
- All ABI stubs preserve required callee-saved registers, stack alignment and
  vector state.

---

## 17. Test plan

### 17.1 Layers

1. **Unit tests** for the parser, type registry, layout and conversions.
2. **Native fixture tests** for ABI correctness against compiled C.
3. **Differential tests** running the same Lua source on lj and LuaJIT.
4. **JIT vs interpreter tests** for every FFI operation.
5. **Cross-target tests** for AArch64, RISC-V, wasm and Windows.
6. **Fuzz/property tests** for cdef parsing, layout and arithmetic.
7. **Stress/GC/sanitizer tests** for refs, callbacks, namespaces, finalizers.
8. **Performance tests** via the benchmark suite.

### 17.2 Differential harness

Add `tests/ffi/diff_harness.lua`:

- `runLj(source)`: compile with the lj compiler and run `LJ_VM`.
- `runLuaJit(source)`: write a temp file (or `-e`) and run `LUAJIT`.
- Normalize:
  - pointer addresses (`0x...` -> `0xADDR`);
  - temp paths and line numbers where needed;
  - nondeterministic ordering (sort where semantic order is not promised).
- Compare stdout, exit status and normalized error category.
- **Do not compare `tostring` output for FFI numeric values.** It is
  lj-defined, not a parity target. Differential cases print values through
  `tonumber`, explicit arithmetic, byte comparisons or `ffi.string`; lj-only
  display tests assert the lj policy separately.
- Support `known_divergence` entries with a reason; an unexpected difference is
  a failure, and a divergence that disappears is also a failure (remove it).
- Support JIT on/off for both runtimes.
- Skip tests when LuaJIT is unavailable; CI has a lane with it.

Directory layout:

```
tests/ffi/
  compat.test.lua          differential API/behavior cases
  cdef.test.lua            parser/registry/error cases
  numeric.test.lua         i64/u64/literals/tonumber/bit/lj-tostring-policy
  pointer.test.lua         p.x, p[i].x, null, diff, casts
  array.test.lua           fixed/VLA/array-of-struct/no-length
  struct.test.lua          layout, unions, bitfields, packing
  call.test.lua            scalar/stack/by-value/varargs
  callback.test.lua        callbacks, free/set, reentrancy
  metatype.test.lua        metatype/metamethods
  namespace.test.lua       ffi.C/load/data symbols/errno
  jit_ffi.test.lua         JIT vs interpreter, raw kinds, bail boxing
  intrinsics.test.lua      vector/intrinsic tests
  corpus/                  LuaJIT/real-binding cdefs and cases
  native/ffi_fixture.c     shared native ABI fixture
  native/layout.c          layout/sizeof/offsetof fixture
```

`tests/ffi.test.lua` remains the low-level API test and is extended for the
new primitives. `tests/vm/target-smoke.lua` gains target-neutral FFI checks.

### 17.3 Native fixture

`tests/ffi/native/ffi_fixture.c` (built for the target):

- scalar echo/add for every width/sign, float/double;
- 6/7/8/10 integer arguments; 8/9/12 FP arguments; mixed;
- by-value structs of 8/16/24/40 bytes; struct returns;
- varargs `sum_i32(int n, ...)`, `printf`-style formatting;
- callbacks `apply`, `each`, `qsort`-like;
- data globals and constants;
- errno setter;
- bitfield/union/array echo;
- vector add/mul/load/store (when Phase 7);
- function-pointer call.

Build with the host compiler for host tests and the target compiler/cross
container for cross tests.

### 17.4 Layout differential

- `tests/ffi/native/layout.c` prints `sizeof`, `_Alignof` and `offsetof` for a
  declaration matrix. For bitfields, dump bytes and expected field values.
- `tests/ffi/cdef.test.lua` parses the same declarations and compares.
- Cover: scalar sizes, pointers, arrays, nested structs, unions, packed,
  aligned, bitfields, enums, VLA/VLS, vectors, references.
- Run per target where a target compiler is available.

### 17.5 Numeric tests

- Boundaries: 0, ±1, 2^31, 2^32, 2^53, 2^53+1, 2^63-1, 2^63, 2^64-1.
- Signed/unsigned promotion, mixed operands, wrap.
- Division/modulo/pow edge cases, negative values, zero.
- Bitwise shifts/rotates/and/or/xor; `bit.tobit`.
- Casts between every integer width/float; truncation/sign/zero extend.
- `tonumber`/`ffi.string`/`ffi.cast` exactness (LuaJIT-compatible).
- `tostring` follows the lj numeric policy: normal numbers, exact decimal for
  64-bit, no suffix. These assertions are lj-only and are not run through the
  LuaJIT differential harness.
- `LL`/`ULL` literal parsing, hex/binary/negative/overflow.

### 17.6 Pointer/aggregate tests

- `p.x` read/write; `p[i].x` read/write; nested `s.p.x`; array-of-struct.
- Whole-aggregate copy vs field write-through.
- Null pointer == nil; pointer casts; pointer difference; incompatible
  pointer comparison.
- Const writes error.
- Function-pointer fields round-trip/call.
- Aliasing: two refs to the same memory see each other's writes.
- Escaping refs keep the owner alive; finalizer ordering.

### 17.7 Call/ABI tests

- Every scalar class/width in/out.
- Stack arguments on each native ABI.
- By-value structs/returns of several sizes/classes.
- Varargs with each default conversion; `printf`/`snprintf`.
- Data symbols read/write; constants read-only; missing symbols/declarations.
- `ffi.errno`.
- Callback invocation/free/set/reentrancy/error.
- ABI misdeclaration tests? They crash; only test valid declarations and
  bind-time rejections.

### 17.8 JIT tests

- For each FFI operation, run the same function with JIT on and off and compare
  results.
- Assert hot loops compiled (`jit.iscompiled`/profiler) where expected.
- Force a guard failure mid-region; verify raw slots are boxed and the
  interpreter resumes correctly.
- Verify no cdata allocation in a raw u64 loop (profiler counter/heap check).
- Verify no C helper in the scalar FFI call path (profiler counter/machine
  code inspection).
- Verify stack-argument/vararg/aggregate calls work when JIT is on; they may
  use helpers.
- Verify callback-capable calls are not inlined.
- Verify metatype and dynamic namespace paths fall back correctly.
- Run with `LJ_NOPEND`/bisection knobs where useful.

### 17.9 Cross-target

- `just test-aarch64`, `just test-riscv64`, `just test-wasm` include the new
  target-neutral FFI suites.
- Layout expectations come from the target C compiler or target tests; no
  host assumptions.
- SIMD/callbacks/JIT tests are gated by capability and report
  `unsupported-feature`.
- Windows x86-64 uses the existing VM lane; add FFI stack/aggregate/vararg
  smoke tests.

### 17.10 Fuzz and stress

- Deterministic cdef fuzzer (seeded): generate declarations within the
  supported grammar, parse, check invariants and optionally compile the same
  declarations with `cc` for layout.
- Arithmetic fuzzer: random i64/u64 operations against a C fixture.
- Pointer/array fuzzer: random indices/offsets within allocated buffers,
  compare with expected C memory.
- Parser error fuzzer: mutated declarations must error, not crash.
- GC stress: force collection between allocations/refs/callbacks/finalizers.
- ASAN/UBSAN: `just debug` with the FFI suite, callbacks and refs.
- Valgrind/leak checks where available; large cdef memory.

### 17.11 Corpus

- Adapt LuaJIT's FFI test suite (`test/ffi/*.lua`) under its MIT license where
  it does not depend on LuaJIT internals. Keep attribution and a list of
  skipped/known-divergence cases.
- Add cdefs from real, license-compatible bindings; strip hosts/platform
  branches to deterministic cases.
- Run corpus through both runtimes; classify API/semantics/JIT/unsupported.
- The corpus is the gate for exposing `ffi.cdef`.

### 17.12 Test matrix

| feature | unit | native | differential | JIT | cross | fuzz/stress |
|---|---|---|---|---|---|---|
| cdef parser/layout | cdef | layout | compat | - | x | x |
| typedef/struct/union/enum | cdef | layout | compat | x | x | x |
| arrays/VLA/VLS | array | layout | compat | x | x | x |
| bitfields/packing | struct | layout | compat | x | x | - |
| exact i64/u64 | numeric | - | compat | x | x | x |
| pointers/refs | pointer | fixture | compat | x | x | x |
| scalar/stack calls | call | fixture | compat | x | x | x |
| by-value/returns | call | fixture | compat | x | x | - |
| varargs | call | fixture | compat | x | x | - |
| data symbols/errno | namespace | fixture | compat | x | x | - |
| callbacks | callback | fixture | compat | x | x | x |
| metatype | metatype | - | compat | x | x | x |
| SIMD/intrinsics | intrinsics | fixture | extension | x | x | x |
| LL/ULL literals | numeric | - | compat | x | x | x |

---

## 18. Benchmark and performance plan

### 18.1 New/changed cases

Extend `benchmarks/native/bench_ffi.c` and add cases under
`benchmarks/src/cases/ffi/`:

| case | what it measures |
|---|---|
| `ffi/call-stack` | 7-10 int args, 9-12 FP args, mixed stack args |
| `ffi/call-aggregate` | by-value structs/returns, sizes 8/16/24/40 |
| `ffi/call-vararg` | `printf`-style int/double/string/pointer |
| `ffi/call-callback` | callback apply/each, callback overhead |
| `ffi/call-metatype` | metatype method calls |
| `ffi/numeric` | i64/u64 add/mul/div/compare/bit/cast/tonumber/tostring |
| `ffi/literals` | LL/ULL literal loops and constants |
| `ffi/pointer` | `p.x`, `p[i].x`, nested/array-of-struct writes, pointer diff |
| `ffi/array-type` | fixed/VLA/array-of-struct reads/writes/allocs |
| `ffi/union` | union field read/write |
| `ffi/bitfield` | bitfield read/write/RMW |
| `ffi/namespace` | `ffi.C`/`ffi.load` symbol access, data symbols |
| `ffi/cdef-parse` | cold cdef parse and type lookup (startup) |
| `ffi/vector` | vector load/store/arithmetic |
| `ffi/intrinsic` | intrinsic calls |
| `ffi/gc-ref` | ref/owner/finalizer churn |

Update `BENCHMARKS_PLAN.md` probes for `ffi.cdef`, `ffi.callback`,
`ffi.vararg`, `ffi.metatype`, `ffi.vector`, `ffi.intrinsic`, `ffi.abi`.

### 18.2 Gates

Measure per-platform and via JIT/interpreter. The exact thresholds are set
after the Phase 0 baseline; the initial targets:

| area | target |
|---|---|
| scalar FFI calls (`int`, `f64`, no stack) | within 1.25x of LuaJIT JIT; no regression vs current |
| struct/array scalar field read/write | within 2x of LuaJIT JIT; no allocation for direct chains |
| `u64`/`i64` arithmetic in a hot loop | within 2x of LuaJIT JIT; no cdata allocation/double conversion |
| JIT speedup vs lj interpreter for cdata ops | >= 10x for field/array/u64 paths (current ~1x) |
| stack/by-value/vararg calls | correctness first; helper allowed; no scalar regression |
| callbacks | within 2x of LuaJIT where LuaJIT supports the shape |
| vector/intrinsic | within 1.5x of a C fixture for the same operation |
| non-FFI benchmark suite | no regression > 3% |
| cdef startup | measured and cached; no unbounded repeated parse |
| memory | no per-array length, no per-scalar allocation in JIT loops |

Use instruction counts (`perf stat instructions:u`) as well as wall time, so
JIT code quality is visible even on noisy machines. Add a `--check` mode to
the benchmark runner that compares against a checked-in baseline with
tolerances, or a small gate script that reads `benchmarks/web/data/latest.json`.

### 18.3 Profiling

- `LJ_FFI_PROF=1` counters as in §14.2.
- Ensure the JIT emits the expected direct call/field/array sequences; assert
  via counters, not fragile byte matching.
- Track allocations (`heapCount`/GC counters) before/after a hot loop.

---

## 19. Phases and milestones

Dependencies:

```mermaid
flowchart LR
  P0[P0 baseline/tests] --> P1[P1 exact numbers/pointers]
  P0 --> P3a[P3a cdef lexer/parser in isolation]
  P1 --> P2[P2 arrays/aggregates/refs]
  P2 --> P3[P3 compat API/cdef integration]
  P1 --> P4[P4 call ABI breadth]
  P4 --> P5[P5 callbacks]
  P2 --> P6[P6 remaining C semantics/metatype]
  P4 --> P7[P7 SIMD/intrinsics]
  P3 --> P8[P8 parity hardening]
  P5 --> P8
  P6 --> P8
  P7 --> P8
```

### Phase 0: baseline, harness and contracts

Deliverables:

- This document and the compatibility matrix.
- `tests/ffi/diff_harness.lua`, native fixture, layout fixture.
- New benchmark cases and probes.
- Baseline measurements and allocation counters.
- Feature flags and test-only GC hook.

Acceptance: the harness reproduces the current known desyncs and passes the
existing low-level FFI tests; no runtime behavior changes.

### Phase 1: exact scalar numbers, pointers and small API fixes

Deliverables:

- Exact `i64`/`u64` interpreter semantics and FFI marshal/returns.
- LuaJIT scalar cdata arithmetic/tonumber/bit rules.
- lj `tostring` policy: numeric display, exact decimal for 64-bit, no suffix.
- LL/ULL literals and ljbc constant tag.
- Null pointer == nil; pointer difference; direct `p.x`/`p[i].x`;
  write-through refs; function-pointer fields.
- Canonical pointer/derived types; bound-function `type()` = cdata.
- JIT kind analysis, raw GPR integer ops, box-on-bail, basic cdata/pointer
  fast paths.
- Tests: numeric, pointer, JIT/interpreter, differential.

Acceptance: full-fidelity tests pass; hot u64 loop has no allocation/double
conversion; scalar call benchmarks no regression; `p.x` and write-through
tests pass.

### Phase 2: arrays, unions, enums, VLA/VLS

Deliverables:

- `CT_ARRAY`, `CT_UNION`, `CT_ENUM`, VLA/VLS type instances; no cdata length.
- Layout engine for arrays/unions/enums; `ffi.sizeof/alignof/offsetof`.
- `ffi.new` array/aggregate initializers; array-of-struct access.
- JIT field/array load/store, ref elision, no runtime length.
- Replace/deprecate `ffi.array` wrapper.
- Tests: layout differential, arrays, unions, nested writes, JIT.

Acceptance: layout corpus passes; array/struct benchmarks meet §18 gates; no
runtime length in cdata.

### Phase 3: LuaJIT API and cdef front-end

Deliverables:

- `ffi.compat` lexer/parser/registry/lowering.
- `ffi.cdef/typeof/new/cast/load/C/sizeof/alignof/offsetof/istype/errno/abi`.
- `CLib` namespaces, lazy symbols, data symbols, caching.
- Feature-detection rollout; alias `ffi.cdef`.
- Tests: parser corpus, API matrix, differential, namespace lifetime.

Acceptance: core corpus and targeted real bindings pass; internal feature
probes are safe; repeated cdef parse is cached.

### Phase 4: call ABI breadth

Deliverables:

- `CSig`/`CallPlan`; stack args; by-value aggregates/returns; varargs.
- ABI units per target; data symbols/errno.
- JIT stack args for simple signatures; helper fallback for complex.
- Tests: native fixture, cross-target, differential.

Acceptance: 7-10 arg calls, mixed/FP, by-value, varargs all correct; scalar
call performance unchanged.

### Phase 5: callbacks and metatype

Deliverables:

- `O_CB`, trampolines, registry, `free`/`set`, implicit/explicit callbacks.
- ctype metatables, `ffi.metatype`, `__new`, `__gc`, all metamethods,
  `pairs`/`ipairs`.
- JIT blacklist for callback-capable calls; metatype fallback.
- Tests: callbacks, metatype, GC/ASAN.

Acceptance: callbacks work and clean under stress; metatype parity tests pass.

### Phase 6: remaining C semantics

Deliverables:

- Bitfields, packing/alignment attributes, `#pragma pack`.
- References, complex, `long double` layout, anonymous fields, scoped
  constants, VLA/VLS edge cases.
- Complete parser attributes/qualifiers; stricter redefinition rules.
- Tests: layout/bitfield/complex/reference corpus.

Acceptance: parity matrix green for these features or documented unsupported
with clear errors.

### Phase 7: SIMD/vector/intrinsics

Deliverables:

- `CT_VECTOR`, parser vector attributes, explicit vector constructors.
- Vector layout/index/init/arithmetic subset.
- Vector ABI on x86-64; interpreter helpers on other targets.
- Intrinsic registry, CPU feature detection, JIT emitters, assembler support.
- Tests: layout, ABI, JIT/interpreter, intrinsics, benchmarks.

Acceptance: vector C fixtures match; JIT/intrinsic results match; no scalar
regressions; unsupported targets/features gate cleanly.

### Phase 8: parity hardening

Deliverables:

- LuaJIT corpus integration, fuzz, sanitizers, cross-target suites.
- Performance gates and profiler counters.
- Documentation: README, compatibility/divergence docs, migration notes.
- Remove dead shims and update existing tests for the intentional changes.
- Final API/feature matrix with every row implemented or documented.

Acceptance: definition of done in §23.

---

## 20. File-by-file change map

| file | work | phase |
|---|---|---|
| `vm/value.h` | new object kinds, CType/CField/FFun/CSig/CallPlan layout, static asserts | 1-6 |
| `vm/ctype.c`, `vm/ctype.h` | canonical registry, new type kinds, layout, meta | 1-6 |
| `vm/cdata.c`, `vm/cdata.h` | exact numbers, refs, arrays/unions/bitfields, conversions | 1-6 |
| `vm/ffi.h`, `vm/ffi_core.c` | CSig/CallPlan, exact marshal, varargs/aggregates | 1,4 |
| `vm/ffi_sysv64.c` | stack args, aggregates, varargs, callbacks, vectors | 4,5,7 |
| `vm/ffi_win64.c` | aggregate/vararg/vector completion, callbacks | 4,5,7 |
| `vm/ffi_aapcs64.c` | stack args, HFA/aggregates, varargs, callbacks | 4,5 |
| `vm/ffi_riscv64.c` | stack args, aggregates, varargs | 4 |
| `vm/ffi_wasm.c` | plan subset, registry validation | 3-4 |
| `vm/ffi_natives.c` | new type constructors/natives, sizeof/alignof/offsetof/istype/errno | 1-3 |
| `vm/ffi_callback.c` (new) | callback registry/trampolines/invoke | 5 |
| `vm/ffi_intrinsics.c` (new) | interpreter SIMD helpers | 7 |
| `vm/ffi_int.c` (new) | exact integer helper routines | 1 |
| `vm/gc.c`, `vm/gc_mark.c` | mark/finalize new objects, metatables, signatures, CLib, callbacks | 1-6 |
| `vm/meta.c` | cdata metatype dispatch, pairs/ipairs, __new/__gc | 6 |
| `vm/interp.c` | exact arithmetic/compare, cdata access, consts | 1-4 |
| `vm/bytecode.c`, `vm/bytecode.h` | 64-bit constant tag | 1 |
| `vm/libs.c` | register natives, ffi.os/arch/abi | 1-3 |
| `src/compiler/lexer.lua` | LL/ULL/binary literals | 1 |
| `src/compiler/constants.lua`, `serialize.lua` | 64-bit constants/ljbc | 1 |
| `src/compiler/dump.lua`, `disasm.lua` | exact constant printing | 1 |
| `src/stdlib/ffi.lua` | low-level API additions, compat install, ffi.array migration | 1-7 |
| `src/stdlib/ffi/*.lua` (new) | cdef lexer/parser/types/compat/abi/intrinsics | 3,7 |
| `src/stdlib/base.lua` | tonumber/pairs/ipairs cdata and lj tostring policy | 1,6 |
| `src/stdlib/bit.lua` | 64-bit cdata bit ops | 1 |
| `src/stdlib/init.lua`, `src/init.lua` | bundle new modules | 3,7 |
| `src/jit/analysis/kinds.lua` (new) | kind dataflow, raw slots, bail sets | 1 |
| `src/jit/analysis/init.lua` | run kind pass | 1 |
| `src/jit/analysis/calls.lua` | CSig/CallPlan, namespace plans, callback flags | 3-5 |
| `src/jit/analysis/facts.lua` | new ops/consts/access facts | 1-7 |
| `src/jit/emit/calls.lua` | raw args/returns, stack args, complex helper | 1,4 |
| `src/jit/emit/ops_core.lua` | GPR int ops, mixed kinds, box on table ops | 1 |
| `src/jit/emit/ops_misc.lua` | int constants, vector ops | 1,7 |
| `src/jit/emit/tables.lua` | cdata field/pointer/array fast paths | 2 |
| `src/jit/emit/guards.lua` | kind guards, bail boxing | 1 |
| `src/jit/emit/loops.lua` | raw loop-carried kinds | 1,2 |
| `src/jit/emit/init.lua` | new kind/access plumbing | 1-7 |
| `src/jit/reflect.lua` | new layouts, CSig/CallPlan/namespace/access plans | 1-5 |
| `src/jit/exec.lua` | callback/thunk executable memory if needed | 5,7 |
| `src/asm/*` | AVX/SSE vector encodings, callback stubs | 5,7 |
| `tests/ffi/*` (new) | full suite | 0-8 |
| `tests/ffi/native/*.c` (new) | ABI/layout fixtures | 0-7 |
| `tests/ffi.test.lua` | extend low-level API tests | 1-8 |
| `tests/vm/target-smoke.lua` | cross-target FFI smoke | 2-8 |
| `benchmarks/native/bench_ffi.c` | fixtures | 0-8 |
| `benchmarks/src/cases/ffi/*` | new cases | 0-8 |
| `benchmarks/src/probes.lua`, `BENCHMARKS_PLAN.md` | new probes/cases | 0,8 |
| `Justfile` | fixture builds, FFI/differential/cross/sanitizer recipes | 0-8 |
| `README.md` | FFI documentation and divergence notes | 8 |
| `PLAN.md` | link/update FFI workstream | 8 |

---

## 21. Risks and mitigations

| risk | mitigation |
|---|---|
| JIT kind analysis/register pressure regresses non-FFI code | Conservative fallback, bisection flags, non-FFI benchmark gates, land in phases |
| Raw values in slots confuse GC or bail | Box at all bail/exit points; conservative stack scan already tolerates garbage words; stress tests |
| Exact integer semantics diverge in mixed/edge cases | LuaJIT differential matrix; shared helpers between interpreter/JIT; C fixture fuzzing |
| C parser accepts a declaration and computes wrong layout | Layout differential against `cc`; fuzz; reject unsupported constructs; corpus gate |
| Feature detection breaks on partial cdef | Start as `ffi.compat`; update internal probes; alias only after core corpus |
| ABI aggregate/vararg classification is wrong | Compiled C fixtures per target; bind-time capability errors; cross-tests |
| Callbacks/JIT reentrancy crashes | `MAY_CALLBACK` blacklist; interpreter/helper path; ASAN/UBSAN; LuaJIT's documented rules |
| Namespace lifetime/dlclose invalidates function cdata | Owner refs; function cdata keep CLib alive; test cycles; fallback to process-lifetime handles |
| `ffi.array` migration breaks lj code | Deprecation shim for one release; test both; document |
| `type` changes break existing lj tests | Update tests with the compatibility change; document in migration notes. `tostring` remains numeric, so it is not part of this risk. |
| Parser startup cost | Cache by cdef string; lazy type materialization; measure; build-time generation or C parser fallback |
| SIMD JIT complexity | Additive phase; fixed register budget; feature detection; interpreter helpers; no scalar path changes |
| Array-length divergence surprises users | Document prominently; `ffi.sizeof`/`ffi.typeof` provide length; debug bounds option |

---

## 22. Open decisions

These are explicit decisions to settle during the named phase; the default is
stated.

1. **Lua-visible scalar representation.** Default: keep cdata (LuaJIT parity);
   JIT raw is internal. Do not add immediate integer Value tags unless
   interpreter measurements justify the identity/GC complexity.
2. **`ffi.array` fate.** Default: reimplement over array ctypes, keep a
   deprecated wrapper for `#`/table behavior for one cycle.
3. **`ffi.os`/`ffi.arch` spelling.** Default: LuaJIT spellings for parity; add
   `ffi.host`/`ffi.target` for lj's lowercase names. Update internal tests.
4. **Bound function `type()`.** Default: `"cdata"` for LuaJIT parity.
5. **Library lifetime.** Default: owner refs and safe close; fallback to
   process-lifetime handles if GC cycles cannot be made safe.
6. **Callback limits/lifetime.** Default: LuaJIT-like explicit free/set and
   permanent implicit callbacks; document the limit.
7. **Intrinsic API.** Default: `ffi.intrinsic` + `ffi.simd` registry, fixed
   names/signatures, x86-64 first; no arbitrary machine-code generation.
8. **`long double`/complex scope.** Default: layout/load/store/index/init only;
   arithmetic later or never.
9. **VLA type cache policy.** Default: keyed cache with a bounded/weak policy;
   no per-cdata length.
10. **C parser source language.** Default: Lua. Move to C only if measured
    startup is a blocker; never duplicate the type system.
11. **`ffi.abi("gc64")`/extension flags.** Default: match LuaJIT where
    meaningful; document lj-specific answers.
12. **Error-message parity.** Default: compare categories/success, not exact
    LuaJIT strings; provide more specific lj messages.

---

## 23. Definition of done

The FFI parity work is done when:

- [ ] The LuaJIT API matrix in §11/Appendix A has no missing row or every
      exception is documented as unsupported with a clear error.
- [ ] Existing LuaJIT FFI bindings in the core corpus load, construct and call
      without source changes.
- [ ] `i64`/`u64` are exact in constructors, casts, FFI arguments/returns,
      arithmetic, comparisons and `tonumber`. `tostring` prints every FFI
      numeric value numerically (exact decimal for 64-bit, no suffix) per the
      lj display policy, not LuaJIT's format.
- [ ] A JIT-compiled hot `u64`/`i64` loop uses raw GPRs, allocates no cdata and
      does not round-trip through `double`.
- [ ] Pointer-to-struct fields, pointer/array element fields and nested struct
      fields read/write through, including aliases.
- [ ] Null pointers compare equal to `nil`; pointer differences are element
      counts.
- [ ] Arrays have no runtime element count in cdata; fixed and VLA/VLS sizes
      are correct through the type.
- [ ] Unions, enums, bitfields, packing, references, complex and vectors have
      layout tests against the target C compiler.
- [ ] Stack arguments, by-value aggregates/returns, varargs and data symbols
      work on every native target or are capability-gated with clear errors.
- [ ] Callbacks and metatype work, with `free`/`set`, `__new`, `__gc`, all
      metamethods and GC/ASAN stress.
- [ ] SIMD vector types and the intrinsic subset work on x86-64 and fall back
      or gate cleanly elsewhere.
- [ ] The differential suite passes with only documented divergences; removing
      a divergence is also a test failure.
- [ ] Fuzz, sanitizer, GC-stress and cross-target lanes are green.
- [ ] Performance gates in §18 are met; non-FFI benchmarks show no material
      regression.
- [ ] README/docs document the compatibility surface, the array-metadata
      divergence, the low-level API, the extensions and the migration notes.
- [ ] The low-level `ffi.lib`/`ffi.fn`/`ffi.struct` API and all internal
      JIT/asm/stdlib users still work.

---

## Appendix A: LuaJIT API/feature matrix

| LuaJIT feature | lj target | phase | primary tests |
|---|---|---|---|
| `ffi.cdef` declarations | full supported subset | 3 | cdef, corpus |
| typedefs / named types | canonical | 3 | cdef, compat |
| structs / unions / enums | full layout | 2-6 | struct, layout |
| arrays / VLA / VLS | no runtime length | 2 | array |
| bitfields / packing / align | full common subset | 6 | struct, layout |
| function pointers / refs | full | 1,6 | pointer, call |
| complex / long double | layout/load/store | 6 | cdef, layout |
| vector types | layout + ops extension | 7 | intrinsics |
| `ffi.C` / `ffi.load` | CLib userdata, lazy | 3 | namespace |
| data symbols / constants | read/write/read-only | 4 | namespace |
| `ffi.new` initialization | LuaJIT matrix | 2-3 | compat, array, struct |
| `ffi.typeof` / `ffi.istype` | canonical/compat | 3 | compat |
| `ffi.cast` | conversion matrix | 1,3 | compat, numeric |
| `ffi.metatype` | standard metamethods | 6 | metatype |
| `ffi.gc` | finalizers | 1,5 | struct, callback |
| `ffi.sizeof/alignof/offsetof` | exact | 2-3 | layout |
| `ffi.errno` | read/set | 4 | namespace |
| `ffi.string/copy/fill` | parity | 1-3 | compat |
| `ffi.abi/os/arch` | LuaJIT spellings + extensions | 3 | compat |
| scalar calls | inline/helper | 1,4 | call |
| stack args | all native ABIs | 4 | call, cross |
| by-value aggregates/returns | all native ABIs | 4 | call |
| varargs | all native ABIs | 4 | call |
| callbacks | x86-64 first | 5 | callback |
| exact i64/u64 | full | 1 | numeric |
| LL/ULL literals | full | 1 | numeric, compiler |
| `tostring` | lj numeric display policy (not parity) | 1 | numeric |
| `tonumber`/`bit` | LuaJIT rules | 1 | numeric |
| `pairs`/`ipairs` cdata | metatype | 6 | metatype |
| JIT FFI calls | scalar inline, complex helper | 1,4 | jit_ffi |
| JIT cdata field/array | raw/no allocation | 2 | jit_ffi |
| JIT vector ops | x86-64 | 7 | intrinsics |

## Appendix B: C declaration subset

```
translation-unit := declaration*
declaration      := declaration-specifiers init-declarator-list? ";"
declaration-specifiers := (storage-class | type-specifier | qualifier | attribute)+
type-specifier   := void | char | short | int | long | float | double
                  | signed | unsigned | _Bool | bool | complex | _Complex
                  | struct-or-union-specifier | enum-specifier | typedef-name
declarator       := pointer? direct-declarator
direct-declarator:= identifier | "(" declarator ")"
                  | direct-declarator "[" const-expr? "]"
                  | direct-declarator "[" "?" "]"
                  | direct-declarator "(" parameter-list? ")"
struct-or-union  := ("struct" | "union") identifier? "{" field-declaration* "}"
                  | ("struct" | "union") identifier
field-declaration:= declaration-specifiers declarator bitfield? ";"
bitfield         := ":" const-expr
enum-specifier   := "enum" identifier? "{" enumerator-list? "}"
enumerator       := identifier ("=" const-expr)?
attribute        := "__attribute__" "(" "(" attribute-list ")" ")"
                  | "__declspec" "(" ... ")"
```

The parser must also support `typedef`, `extern`, `static`, `inline`,
`const`, `volatile`, `restrict`, multiple declarators, `#pragma pack`,
parameterized `$` placeholders in `ffi.typeof`/`ffi.cdef`, and the predefined
types listed in §11.2. The constant expression evaluator handles integer
arithmetic, shifts, bitwise ops, comparisons, casts, `sizeof`, `alignof`,
`offsetof` and enum/typedef constants using exact 64-bit arithmetic.

## Appendix C: Target type/layout facts

The authoritative C facts come from the target compiler and are exposed to the
Lua parser through `ffi.raw.c_types`:

- `char` signedness;
- sizes/alignments of `short`, `int`, `long`, `long long`, `float`, `double`,
  `long double`, `void *`, `size_t`, `ptrdiff_t`, `ssize_t`, `wchar_t`,
  `intptr_t`, `uintptr_t`;
- enum size/alignment (default int);
- vector alignment rules;
- endianness;
- stack alignment and aggregate classification (ABI table in §16).

The parser must not hardcode host sizes. Cross-built VMs report their own
target facts. `src/platform.lua` may mirror the same table for build-time
generation, and a test asserts the mirror matches the running VM.

## Appendix D: ABI tables

| item | SysV64 | Win64 | AAPCS64 | RISC-V64 | wasm32 |
|---|---|---|---|---|---|
| int regs | 6 | 4 + stack | 8 | 8 | host |
| fp regs | 8 | 4 + stack | 8 | 8 | host |
| shadow | none | 32 bytes | none | none | host |
| stack align | 16 | 16 | 16 | 16 | host |
| vararg count | `al` | FP duplicated | none | FP in int regs | host |
| aggregate <= | eightbytes | 1/2/4/8 in GP | HFA/HVA | LP64D | host |
| aggregate > | stack | by reference | per ABI | per ABI | host |
| return | rax/xmm0/hidden | rax/xmm0/hidden | x0/d0/hidden | a0/fa0/hidden | host |
| vector | XMM/YMM | XMM | q regs | RVV (later) | SIMD128 (optional) |
| callbacks | Phase 5 | Phase 5 | later | later | gated |

## Appendix E: Terms

- **Owned cdata**: `CData` with inline storage; owns/finalizes its memory.
- **Ref cdata**: `CDataRef` pointing into owned or external memory; keeps the
  owner alive.
- **Kind**: JIT representation class (`K_I64`, `K_PTR`, ...), not a C type.
- **Raw slot**: a stack slot holding a non-Value representation while the JIT
  owns it; boxed before bail/observation.
- **Simple signature**: scalar/pointer fixed arguments and a scalar/pointer/
  void return; the current inline fast path.
- **Complex signature**: vararg, aggregate by value/return, callback-capable,
  or ABI shape not handled by the simple path.
- **Call plan**: target-specific precomputed argument/stack/register layout.
- **Type instance**: a derived `CType` carrying a VLA/VLS length, cached by
  shape.
