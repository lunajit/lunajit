-- The lj bytecode ISA: the single source of truth for opcodes, operand modes and flags.
-- `genops` emits vm/target/ops.h; the compiler, verifier and disassembler read it.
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
-- proto K holding a Proto | cnt biased count n-1 (0 = to top/all only where stated).
-- Registers are < framesize (<= 250).  K indexes are
-- 1..nk, and K[0] is the implicit nil constant, so only `k`-mode operands may name 0; uv indexes
-- are < nupvals; proto-mode operands name a 1..nk K holding a tag-5 Proto.  Flags: pairjmp (must
-- be followed by JMP) | runtime (runtime-only; images reject it) | term (never falls through).
--
-- Semantics:
--   FUNCF d    function prologue, the first instruction of every proto (a is 0 and d is
--              reserved: 0 today).  Executes as a no-op; the hot-call counter lives here.
--   MOV a d    R[a] = R[d];  KGET a d: R[a] = K[d] (never a Proto);  KSHORT a d:
--              R[a] = (double)(int16)d;  KPRI a d: R[a] = nil/false/true for d = 0/1/2;
--              KNIL a d: R[a..d] = nil (a <= d < framesize)
--   NOT/UNM/LEN/BNOT a d  R[a] = not/-/#/~ R[d]; __unm, __len, __bnot
--   ADDVV..IDIVVV a b c  R[a] = R[b] op R[c]; VK: R[b] op K[c]; SUBKV/DIVKV: K[b] op R[c]
--              (K on the left; no other KV forms)
--   BANDVV..SARVK same shapes; operands convert to int64 (numbers truncate, integer cdata
--              sign/zero-extends, else error), shift counts use & 63, the result is a double
--   CAT a b c  R[a] = R[b] .. R[b+1] .. ... .. R[c] in one allocation
--   ISxx       the JMP it precedes is entered iff the condition holds, else skipped.
--              ISLT/ISGE/ISLE/ISGT (a d regs) test R[a] < R[d],
--              not (R[a] < R[d]), R[a] <= R[d], not (R[a] <= R[d]) -- ISGE/ISGT are the exact
--              NaN-correct negations, and >/>= codegen swaps the positive operands instead;
--              ISLTK/ISGEK/ISLEK/ISGTK use number K[d] as the RHS with the same negation rule;
--              ISEQV/ISNEV use ==/~=;
--              ISEQK/ISNEK compare with string or number K[d]; ISEQP/ISNEP compare with
--              primitive d; IST/ISF test R[d]; ISTC/ISFC copy R[d] to R[a], then test it
--              (true/false).
--   JMP a d    jump; a != 0 also closes open upvalues at or above R[a]
--   LOOP a d   while/repeat header marker: no branch and no effect at run time.  a is the
--              register watermark, d the loop extent (first instruction after the latch).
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
--   JFORL/JLOOP/JITERL a d  runtime-only: FORL/LOOP/ITERL patched by a compiled trace; d is the
--              trace number and the original jump target is kept in the Trace record.  Run the
--              original loop semantics and, when the loop would jump back, enter the trace and
--              resume the interpreter at the frame pc the trace exit restored.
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
-- u32 words plus a zeroed hint[ncode], and lines/cols only when debug is kept.  hint is the
-- per-pc inline-cache payload: slot+1 for the string GET/SET/SELF ops.  name is not serialized;
-- tagProto sets it on every proto.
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

-- Flag sets shared by the entries below.
local P = { pairjmp = true }
local T = { term = true }
local RT = { runtime = true }

local ops = {
	-- prologue (pc 0 of every proto; a must be 0, d is reserved)
	{ name = "FUNCF", d = "lit" },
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
	{ name = "ITERC", a = "base", b = "cnt", c = "cnt" },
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
	{ name = "CALL", a = "base", b = "cnt", c = "cnt" },
	{ name = "CALLT", a = "base", b = "cnt", flags = T },
	{ name = "RET", a = "base", d = "cnt", flags = T },
	{ name = "RET0", flags = T },
	{ name = "RET1", a = "reg", flags = T },
	{ name = "VARG", a = "base", b = "cnt" },
	{ name = "VARGT", a = "dst" },
	-- runtime-only (created by ISNEXT; the image loader rejects them)
	{ name = "ITERN", a = "base", b = "cnt", c = "cnt", flags = RT },
	{ name = "ITERI", a = "base", b = "cnt", c = "cnt", flags = RT },
	-- runtime-only traces: a loop op patched by vm.install to jump into a
	-- compiled trace.  a is the original base register, d the trace number;
	-- the original jump target lives in the Trace record (see
	-- src/trace/asm.lua / vm/trace.c), so d is a literal, not a jump.
	{ name = "JFORL", a = "base", d = "lit", flags = RT },
	{ name = "JLOOP", a = "base", d = "lit", flags = RT },
	{ name = "JITERL", a = "base", d = "lit", flags = RT },
}

return ops
