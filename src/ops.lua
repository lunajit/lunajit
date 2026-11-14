-- The lj bytecode ISA: the single source of truth for opcodes, operand modes and flags.
-- `genops` emits vm/target/ops.h; the compiler, verifier, disassembler, optimizer and JIT read it.
--
-- Word: 32 bits, u32 little-endian in an image.  ABC = op:8 a:8 b:8 c:8, i.e.
-- op in bits 0-7, a 8-15, b 16-23, c 24-31; AD = op:8 a:8 d:16, d in bits
-- 16-31 (low byte first).
-- K is the constant pool, G the globals table, R[n] a register of the current frame.  Indexing
-- honors __index/__newindex; arithmetic, concat, len and comparisons honor their metamethods.
--
-- Entry: { name, a = mode, b = mode, c = mode | d = mode, flags = { ... } }.  ABC entries use b
-- and c; AD entries use d (genops puts the d mode in the X-macro's third slot, with b = _).
-- Unused operand fields are 0.  Modes: _ unused | dst A written | reg read | base range start |
-- k any K index (d field) | kn number K | ks string K | kp primitive (0 nil, 1 false, 2 true) |
-- lit literal (KSHORT's d is int16) | jmp target = pc + 1 + (d - 0x8000) | uv upvalue index |
-- proto K holding a Proto | cnt biased count n-1 (0 = to top/all only where stated) | xk extra
-- constant index (0..nxk-1, XK[0] is nil).  Registers are < framesize (<= 250).  K indexes are
-- 1..nk, and K[0] is the implicit nil constant, so only `k`-mode operands may name 0; uv indexes
-- are < nupvals; proto-mode operands name a 1..nk K holding a tag-5 Proto.  Flags: pairjmp (must
-- be followed by JMP) | rbo (runtime-only; images reject it) | term (never falls through) | call
-- (a call site: the loader assigns it a cfb index; only CALL, CALLT and ITERC carry it) | wide
-- (rbo only: the following u32 word is a payload, not an instruction).
--
-- Semantics:
--   MOV a d    R[a] = R[d];  KGET a d: R[a] = K[d] (never a Proto);  KSHORT a d:
--              R[a] = (double)(int16)d;  KPRI a d: R[a] = nil/false/true for d = 0/1/2;
--              KNIL a d: R[a..d] = nil (a <= d < framesize)
--   NOT/UNM/LEN/BNOT a d  R[a] = not/-/#/~ R[d]; __unm, __len, __bnot
--   ADDVV..IDIVVV a b c  R[a] = R[b] op R[c]; VK: R[b] op K[c]; SUBKV/DIVKV: K[b] op R[c]
--              (K on the left; no other KV forms)
--   BANDVV..SARVK same shapes; operands convert to int64 (numbers truncate, integer cdata
--              sign/zero-extends, else error), shift counts use & 63, the result is a double
--   CAT a b c  R[a] = R[b] .. R[b+1] .. ... .. R[c] in one allocation
--   ISxx       always followed by exactly one JMP: if the condition holds, execution enters the
--              JMP; otherwise it is skipped.  ISLT/ISGE/ISLE/ISGT (a d regs) test R[a] < R[d],
--              not (R[a] < R[d]), R[a] <= R[d], not (R[a] <= R[d]) -- ISGE/ISGT are the exact
--              NaN-correct negations, and >/>= codegen swaps the positive operands instead;
--              ISLTK/ISGEK/ISLEK/ISGTK use number K[d] as the RHS with the same negation rule;
--              ISEQV/ISNEV use ==/~=;
--              ISEQK/ISNEK compare with string or number K[d]; ISEQP/ISNEP compare with
--              primitive d; IST/ISF test R[d]; ISTC/ISFC copy R[d] to R[a], then test it
--              (true/false).
--   JMP a d    jump; a != 0 also closes open upvalues at or above R[a]
--   LOOP a d   while/repeat header: tier-0 hot count and OSR point only.  a is the register
--              watermark, d the loop extent (first instruction after the latch); no branch.
--   FORI a d   R[a]=idx, R[a+1]=limit, R[a+2]=step, R[a+3]=visible.  If the loop cannot run,
--              jump to d (the exit, after FORL); else R[a+3]=R[a] and fall through.
--              Numbers and numeric strings are accepted (coerced in place);
--              other values raise.
--   FORL a d   R[a] += R[a+2]; in range: R[a+3]=R[a], jump to d (body start, the instruction
--              after FORI); else fall through.
--   ISNEXT a d generic-for prologue; always jumps to d, the ITERC at the end of the loop body.
--              When R[a-3] is G.nextFn,
--              R[a-2] a table and R[a-1] nil (and the ITERC has <= 2 visible vars), rewrite it in
--              place to ITERN and set the control to the internal start index; when R[a-3] is
--              G.ipairsAux, rewrite it to ITERI.  A later mismatch rewrites the target back to
--              ITERC, so every execution then runs the generic path.
--   ITERC a b c  R[a-3]=f, R[a-2]=s, R[a-1]=ctrl, visible R[a..].  Copy f,s,ctrl to R[a..a+2],
--              call with 2 args (c must be 3), b-1 results at R[a..a+b-2].
--   ITERL a d  if R[a] is nil, exit (fall through); else R[a-1] = R[a] (the control) and jump to
--              d (the body start, the instruction after ISNEXT).  The body ends here.
--   ITERN a b c  runtime-only ITERC for `next`: R[a-2] is the table, R[a-1] the scan index; store
--              the next key/value at R[a], R[a+1] and the index at R[a-1], or nil at R[a] when
--              done; falls through to ITERL.  ITERI a b c: ipairs; i = ctrl+1, store i at R[a] and
--              R[a-2][i] at R[a+1] (normal indexing), nil at R[a] when the value is nil.  Both
--              fall back to ITERC semantics for that execution when the state is not a table.
--   TNEW a b c  R[a] = {}; b = array hint 0..255 (0 none), c = log2 hash slot hint 0..30
--   GGET/GSET a d  R[a] = G[K[d]] / G[K[d]] = R[a]; K[d] is a string
--   TGETV a b c  R[a] = R[b][R[c]]; TGETS: [K[c]] string; TGETI: [c] int
--   TSETV a b c  R[b][R[c]] = R[a]; TSETS: [K[c]]; TSETI: [c]
--   SELF a b c  receiver = R[b]; R[a] = receiver[K[c]]; R[a+1] = receiver
--   SETLIST a b c  R[a][K[c]+i] = R[a+1+i] for i = 0..b-2; b=0 means from R[a+1] to G.top-1.
--              K[c] is a number.
--   UGET a d   R[a] = upvalue[d]; USET a d: upvalue[d] = R[a] (a closed upvalue takes the GC
--              barrier);  UCLO a: close every open upvalue at or above R[a]; no jump
--   FNEW a d   R[a] = closure(K[d]); K[d] is a Proto.  uvdesc[j] >= 0 captures R[uvdesc[j]] of this
--              frame; < 0 shares this closure's upvalue -uvdesc[j]-1.
--   CALL a b c  callee R[a], args R[a+1..a+b-1] (b-1; b=0: to G.top), results R[a..a+c-2]
--              (c-1; c=0: all, G.top = base+a+n)
--   CALLT a b  tail call: callee R[a], args as CALL, the frame is replaced and all results go to
--              the pending caller (no c operand)
--   RET a d    return d-1 values R[a..a+d-2]; d=0: R[a]..G.top-1
--   RET0       return no values; RET1 a: return R[a].  Every return closes all open upvalues at
--              or above the frame base.
--   VARG a b   copy b-1 varargs to R[a..] (b=0: all, G.top = base+a+n); missing ones read nil
--   VARGT a    R[a] = { n = <vararg count>, <varargs...> } (`...xs`)
--
-- Proto fields the loader fills: framesize (0..250, numparams <= framesize), numparams (R[0..
-- numparams-1] arrive in place), isvararg (0/1; a vararg frame moves its fixed params above the
-- actuals at entry), nupvals and i16 uvdesc (see FNEW; the root proto has nupvals == 0), nk
-- constants (tag 0 nil, 1 false, 2 true, 3 f64, 4 u16 pool index 1-based, 5 nested Proto), ncode
-- u32 words plus a zeroed hint[ncode], and lines/cols only when debug is kept.  hint low 24 bits
-- = IC payload (slot+1 for the string GET/SET/SELF ops, 0x800000|field+1 on cdata, the cfb index
-- for call sites); high 8 bits = result type mask T_NIL=1 T_BOOL=2 T_NUM=4 T_STR=8 T_TAB=16
-- T_FUN=32 T_NAT=64 T_CD=128; bit 31 also means "saw a non-number" on arithmetic and compare ops.
-- pflags: PF_HASFNEW when FNEW occurs; hot starts at LJ_HOT.  name is not serialized; tagProto
-- sets it on every proto.
--
-- ljb4 image (little-endian, loaded in place, never trusted):
--   "ljb4", u8 flags (bit 0: debug runs present, other bits 0), u16 nstrings,
--   nstrings * (u16 len, raw bytes), then the root proto.
--   proto = u8 numparams, u8 isvararg, u8 framesize, u16 nupvals, u16 nk, u32 ncode,
--           nupvals*i16 uvdesc, nk*const, ncode*u32 code, runs.
--   const = u8 tag [payload: tag 3 f64, tag 4 u16 pool index, tag 5 recursive proto].
--   runs  = run* until ncode instructions are covered; run = varint count (> 0), zigzag varint
--           dline, zigzag varint dcol, positions delta from the previous run starting at 0,0.
--           Absent when flags bit 0 is clear.
-- Every count is range-checked, the image must be consumed exactly, nesting is <= 128, and the
-- last instruction must be a `term` op.  Jump d is 16-bit, so one jump reaches +-32767 words.

-- RBO micro-ops (flag rbo; vm.install accepts them, images reject them).  RBO code is a
-- different instruction stream owned by Rbo, never by Proto.code; `map`, `osr` and `xk` below
-- describe how it maps back to baseline code.
--
-- Guards: GNUM a | GNUM2 a b c | GSTR a | GTAB a | GNOMT a | GVAL a d | GFUN a d | GCT a d.
--   Success is a no-op; failure deopts (frame.pc = map[pc], inrbo = 0) and increments
--   rbo.deopts.  GNUM: R[a] is a number.  GNUM2: all three are numbers (b = c = a allowed).
--   GSTR: interned string.  GTAB: table.  GNOMT: table whose meta is NULL.  GVAL: R[a] is
--   bit-for-bit identical to XK[d] (any value: scalar, closure, native, FFun).  GFUN: R[a] is a closure whose
--   proto equals the closure XK[d]'s proto.  GCT: R[a] is cdata whose ctype equals XK[d].
-- XK: extra constants, 0-based 0..nxk-1; XK[0] is always nil and vm.install's `xk` array supplies
--   XK[1..].  Kinds: any immutable identity for GVAL (scalars, closures, Native/FFun
--   values for intrinsic callees), closure for GFUN, ctype for GCT, and a Lua table
--   { offset = <u32>, ct = <ctype> } for CDGET/CDSET.
-- F-ops (unchecked numeric; operands must satisfy the dominating guards, else behavior is
--   undefined): FADD FSUB FMUL FDIV FMOD FPOW a b c; FADDK FSUBK FMULK FDIVK FMODK a b c (R[b] op
--   K[c]); FSUBKV FDIVKV a b c (K[b] op R[c]); FUNM a d.  FMOD is Lua's modulo (modDouble), FPOW
--   is pow.  FLT FGE FLE FGT FEQ FNE a d and FLTK FGEK FLEK FGTK FEQK FNEK a d (K[d]) are paired
--   with JMP: enter the JMP iff the condition holds.  FLT is a < d, FLE is a <= d, FEQ is a == d,
--   FNE is a ~= d; FGE is NOT(a < d) and FGT is NOT(a <= d), the NaN-exact negation convention
--   (source >/>= lowering uses swapped FLT/FLE instead).
-- Typed tables: TGETA/TSETA a b c (known table, number key; array fast path, else TGETV/TSETV
--   semantics including the store barrier); TGETH/TSETH a b c (TGETS/TSETS with the slot IC in
--   Rbo.hint[pc]); CDGET/CDSET a b c (phase 7 only; c = field descriptor XK[c]).
-- Calls: CALLL a b c = CALL semantics with R[a] proven a closure (a non-closure deopts);
--   INTR a b c: c = intrinsic id, arguments as CALL (b-1 from R[a+1], b = 0 to top), exactly one
--   result in R[a]; an intrinsic precondition failure deopts.  R[a] must be bit-identical to the
--   value vm.natives mapped to that id, else INTR deopts.  Ids: 0 string.byte(s,i),
--   1 math.floor, 2 math.ceil, 3 math.sqrt, 4 math.abs, 5 math.min(x,y), 6 math.max(x,y),
--   7 type(v), 8 string.sub(s,i,j), 9 select('#',...).  RBO call ops never collect cfb.
-- Fused (flag wide; the next u32 is a payload word, not an instruction): GCALL a b c stores
--   G[K[payload]] in R[a] then calls CALL a b c; TGETH2 a b c stores R[b][K[c]] in R[a] then
--   R[a][K[payload]] in R[a]; payload is a baseline K index (1..nk) of a string.  MOV2 a d:
--   R[a] = R[d]; R[a+1] = R[d+1].
-- map: one u32 per code word (payload words repeat their owner's entry).  A normal entry is the
--   baseline pc whose pre-state equals this RBO word's pre-state; phase-7 inline entries use
--   bit 31 | calleePc << 8 | a.  osr: flat { basePc, rboPc, ... } ascending, both loop-body
--   starts.  framesize: RBO register-file size (>= Proto.framesize, <= 250).  A guard's map is
--   the baseline pre-state to resume at; a preheader is ordinary code before the loop; OSR
--   selects an entry from osr.  No deopt/preheader/OSR opcode exists.  Legal inside RBO code:
--   every baseline op (including runtime-only ITERN/ITERI), plus the RBO ops above.

-- Flag sets shared by the entries below.
local P = { pairjmp = true }
local C = { call = true }
local CT = { call = true, term = true }
local T = { term = true }
local R = { rbo = true }
local W = { rbo = true, wide = true }
local RP = { rbo = true, pairjmp = true }

local ops = {
	-- move/const
	{ name = "MOV", a = "dst", d = "reg" },
	{ name = "KGET", a = "dst", d = "k" },
	{ name = "KSHORT", a = "dst", d = "lit" },
	{ name = "KPRI", a = "dst", d = "kp" },
	{ name = "KNIL", a = "base", d = "reg" },
	-- unary
	{ name = "NOT", a = "dst", d = "reg" },
	{ name = "UNM", a = "dst", d = "reg" },
	{ name = "LEN", a = "dst", d = "reg" },
	{ name = "BNOT", a = "dst", d = "reg" },
	-- arithmetic: VV, VK (K on the right), KV (K on the left)
	{ name = "ADDVV", a = "dst", b = "reg", c = "reg" },
	{ name = "SUBVV", a = "dst", b = "reg", c = "reg" },
	{ name = "MULVV", a = "dst", b = "reg", c = "reg" },
	{ name = "DIVVV", a = "dst", b = "reg", c = "reg" },
	{ name = "MODVV", a = "dst", b = "reg", c = "reg" },
	{ name = "POWVV", a = "dst", b = "reg", c = "reg" },
	{ name = "IDIVVV", a = "dst", b = "reg", c = "reg" },
	{ name = "ADDVK", a = "dst", b = "reg", c = "kn" },
	{ name = "SUBVK", a = "dst", b = "reg", c = "kn" },
	{ name = "MULVK", a = "dst", b = "reg", c = "kn" },
	{ name = "DIVVK", a = "dst", b = "reg", c = "kn" },
	{ name = "MODVK", a = "dst", b = "reg", c = "kn" },
	{ name = "POWVK", a = "dst", b = "reg", c = "kn" },
	{ name = "IDIVVK", a = "dst", b = "reg", c = "kn" },
	{ name = "SUBKV", a = "dst", b = "kn", c = "reg" },
	{ name = "DIVKV", a = "dst", b = "kn", c = "reg" },
	-- bitwise
	{ name = "BANDVV", a = "dst", b = "reg", c = "reg" },
	{ name = "BORVV", a = "dst", b = "reg", c = "reg" },
	{ name = "BXORVV", a = "dst", b = "reg", c = "reg" },
	{ name = "SHLVV", a = "dst", b = "reg", c = "reg" },
	{ name = "SHRVV", a = "dst", b = "reg", c = "reg" },
	{ name = "SARVV", a = "dst", b = "reg", c = "reg" },
	{ name = "BANDVK", a = "dst", b = "reg", c = "kn" },
	{ name = "BORVK", a = "dst", b = "reg", c = "kn" },
	{ name = "BXORVK", a = "dst", b = "reg", c = "kn" },
	{ name = "SHLVK", a = "dst", b = "reg", c = "kn" },
	{ name = "SHRVK", a = "dst", b = "reg", c = "kn" },
	{ name = "SARVK", a = "dst", b = "reg", c = "kn" },
	-- concat
	{ name = "CAT", a = "dst", b = "base", c = "reg" },
	-- compare + branch (each is always followed by JMP)
	{ name = "ISLT", a = "reg", d = "reg", flags = P },
	{ name = "ISGE", a = "reg", d = "reg", flags = P },
	{ name = "ISLE", a = "reg", d = "reg", flags = P },
	{ name = "ISGT", a = "reg", d = "reg", flags = P },
	{ name = "ISEQV", a = "reg", d = "reg", flags = P },
	{ name = "ISNEV", a = "reg", d = "reg", flags = P },
	{ name = "ISEQK", a = "reg", d = "k", flags = P },
	{ name = "ISNEK", a = "reg", d = "k", flags = P },
	{ name = "ISEQP", a = "reg", d = "kp", flags = P },
	{ name = "ISNEP", a = "reg", d = "kp", flags = P },
	{ name = "ISLTK", a = "reg", d = "kn", flags = P },
	{ name = "ISGEK", a = "reg", d = "kn", flags = P },
	{ name = "ISLEK", a = "reg", d = "kn", flags = P },
	{ name = "ISGTK", a = "reg", d = "kn", flags = P },
	{ name = "IST", d = "reg", flags = P },
	{ name = "ISF", d = "reg", flags = P },
	{ name = "ISTC", a = "dst", d = "reg", flags = P },
	{ name = "ISFC", a = "dst", d = "reg", flags = P },
	-- jumps and loops
	{ name = "JMP", a = "base", d = "jmp", flags = T },
	{ name = "LOOP", a = "base", d = "jmp" },
	{ name = "FORI", a = "base", d = "jmp" },
	{ name = "FORL", a = "base", d = "jmp" },
	{ name = "ISNEXT", a = "base", d = "jmp", flags = T },
	{ name = "ITERC", a = "base", b = "cnt", c = "cnt", flags = C },
	{ name = "ITERL", a = "base", d = "jmp" },
	-- tables
	{ name = "TNEW", a = "dst", b = "lit", c = "lit" },
	{ name = "GGET", a = "dst", d = "ks" },
	{ name = "GSET", a = "reg", d = "ks" },
	{ name = "TGETV", a = "dst", b = "reg", c = "reg" },
	{ name = "TGETS", a = "dst", b = "reg", c = "ks" },
	{ name = "TGETI", a = "dst", b = "reg", c = "lit" },
	{ name = "TSETV", a = "reg", b = "reg", c = "reg" },
	{ name = "TSETS", a = "reg", b = "reg", c = "ks" },
	{ name = "TSETI", a = "reg", b = "reg", c = "lit" },
	{ name = "SELF", a = "dst", b = "reg", c = "ks" },
	{ name = "SETLIST", a = "base", b = "cnt", c = "kn" },
	-- upvalues, closures
	{ name = "UGET", a = "dst", d = "uv" },
	{ name = "USET", a = "reg", d = "uv" },
	{ name = "UCLO", a = "base" },
	{ name = "FNEW", a = "dst", d = "proto" },
	-- calls and returns
	{ name = "CALL", a = "base", b = "cnt", c = "cnt", flags = C },
	{ name = "CALLT", a = "base", b = "cnt", flags = CT },
	{ name = "RET", a = "base", d = "cnt", flags = T },
	{ name = "RET0", flags = T },
	{ name = "RET1", a = "reg", flags = T },
	{ name = "VARG", a = "base", b = "cnt" },
	{ name = "VARGT", a = "dst" },
	-- runtime-only (created by ISNEXT; the image loader rejects them)
	{ name = "ITERN", a = "base", b = "cnt", c = "cnt", flags = R },
	{ name = "ITERI", a = "base", b = "cnt", c = "cnt", flags = R },
}

-- RBO micro-ops (never in images; vm.install is the only entry point).
ops[#ops + 1] = { name = "GNUM", a = "reg", flags = R }
ops[#ops + 1] = { name = "GNUM2", a = "reg", b = "reg", c = "reg", flags = R }
ops[#ops + 1] = { name = "GSTR", a = "reg", flags = R }
ops[#ops + 1] = { name = "GTAB", a = "reg", flags = R }
ops[#ops + 1] = { name = "GNOMT", a = "reg", flags = R }
ops[#ops + 1] = { name = "GVAL", a = "reg", d = "xk", flags = R }
ops[#ops + 1] = { name = "GFUN", a = "reg", d = "xk", flags = R }
ops[#ops + 1] = { name = "GCT", a = "reg", d = "xk", flags = R }
for _, name in ipairs({ "FADD", "FSUB", "FMUL", "FDIV", "FMOD", "FPOW" }) do
	ops[#ops + 1] = { name = name, a = "dst", b = "reg", c = "reg", flags = R }
end
for _, name in ipairs({ "FADDK", "FSUBK", "FMULK", "FDIVK", "FMODK" }) do
	ops[#ops + 1] = { name = name, a = "dst", b = "reg", c = "kn", flags = R }
end
for _, name in ipairs({ "FSUBKV", "FDIVKV" }) do
	ops[#ops + 1] = { name = name, a = "dst", b = "kn", c = "reg", flags = R }
end
ops[#ops + 1] = { name = "FUNM", a = "dst", d = "reg", flags = R }
for _, name in ipairs({ "FLT", "FGE", "FLE", "FGT", "FEQ", "FNE" }) do
	ops[#ops + 1] = { name = name, a = "reg", d = "reg", flags = RP }
end
for _, name in ipairs({ "FLTK", "FGEK", "FLEK", "FGTK", "FEQK", "FNEK" }) do
	ops[#ops + 1] = { name = name, a = "reg", d = "kn", flags = RP }
end
ops[#ops + 1] = { name = "TGETA", a = "dst", b = "reg", c = "reg", flags = R }
ops[#ops + 1] = { name = "TSETA", a = "reg", b = "reg", c = "reg", flags = R }
ops[#ops + 1] = { name = "TGETH", a = "dst", b = "reg", c = "ks", flags = R }
ops[#ops + 1] = { name = "TSETH", a = "reg", b = "reg", c = "ks", flags = R }
ops[#ops + 1] = { name = "CDGET", a = "dst", b = "reg", c = "xk", flags = R }
ops[#ops + 1] = { name = "CDSET", a = "reg", b = "reg", c = "xk", flags = R }
ops[#ops + 1] = { name = "CALLL", a = "base", b = "cnt", c = "cnt", flags = R }
ops[#ops + 1] = { name = "INTR", a = "base", b = "cnt", c = "lit", flags = R }
ops[#ops + 1] = { name = "GCALL", a = "base", b = "cnt", c = "cnt", flags = W }
ops[#ops + 1] = { name = "TGETH2", a = "dst", b = "reg", c = "ks", flags = W }
ops[#ops + 1] = { name = "MOV2", a = "dst", d = "reg", flags = R }

return ops
