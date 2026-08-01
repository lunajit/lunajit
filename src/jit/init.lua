-- jit — the method JIT: compiles a chunk's bytecode straight to x86-64
-- machine code (docs/jit.md: stage 2 leaf arithmetic, stage 3 loops and
-- foreign calls).
--
-- jit.compile(src) takes chunk source (or an ljbc image) and returns a
-- callable struct cdata. The VM's call() recognizes the struct type (the
-- first ffi.jitbind registers it) and runs the machine code directly; when
-- the code bails out (a guard fails) the call falls back to the interpreted
-- closure, which re-runs the whole call — always safe here because the
-- supported subset has no observable side effects.
--
-- Supported subset: MOVE, LOADK of number/boolean/nil/string constants,
-- VARARG (fixed, dynamic, and packing), all of the arithmetic (ADD/SUB/MUL/
-- DIV/IDIV/MOD/POW) and bitwise (BAND/BOR/BXOR/BNOT/SHL/SHR/SAR) ops, UNM,
-- NOT, EQ, LT, JMP, JF, FPREP/FLOOP (numeric for), RET (fixed and dynamic),
-- CLOSURE/GETUPV/SETUPV/CLOSE (upvalues), SETLIST, and every form of CALL:
-- a call to a bound foreign function with a marshalable signature becomes a
-- bare SysV call to its address with type checks (the stdlib's math library
-- is exactly that, so `math.floor(x)` is a guard, one movsd, and one call
-- to libc; POW likewise becomes a bare call to libm's pow), and anything
-- else becomes a call back into the VM's call() through the jitRtCall
-- helper, so no call shape is a compile error. Typed foreign calls are
-- planned once per function and cached. On the lj VM only,
-- GETTAB/SETTAB/NEWTAB/CONCAT/LEN also
-- compile to bare calls into the VM's own runtime helpers (the jitRt*
-- functions in vm/interp.c, whose addresses the jit.rt native publishes).
-- Those helpers allocate, intern strings, run metamethods, and raise
-- errors exactly like the interpreter, because they are the same code the
-- interpreter's op cases call; a collection triggered under them stays
-- safe because the GC scans the C stack conservatively and the generated
-- code's register slots live in an ordinary stack frame on it. Anything
-- else is a compile error ("jit: unsupported op ...").
--
-- jit.watch(src, n) is the compilation counter: it interprets a chunk for
-- n calls and then compiles it (stage 3's "compile a function after N
-- calls"; loop-edge counters are a later refinement).
--
-- The ljbc decoding and the code generation have no dependencies beyond the
-- assembler and also run on the host toolchain, which is how the unit tests
-- execute generated code. Call inlining needs the lj ffi (ffi.addr) and
-- therefore only happens on the lj VM, as does jit.compile itself.

local asm = require("lj.asm")
local ffi = require("ffi")

local M = {}

-- Code generation runs when user code may have shadowed the math library;
-- capture the unshadowed functions at load time, before any user code runs.
-- (The ljbc image decoder and the proto reflection share this: a shadowed
-- math.floor must never corrupt the emitted immediates.)
local floor, ceil = math.floor, math.ceil

-- Mirrors src/compiler/opcode.lua. Keep in the same order.
local Op = {
	MOVE = 0, LOADK = 1, GETTAB = 2, SETTAB = 3, GETFIELD = 4, SETFIELD = 5,
	NEWTAB = 6, LEN = 7,
	NOT = 8, UNM = 9, BNOT = 10,
	ADD = 11, SUB = 12, MUL = 13, DIV = 14, IDIV = 15, MOD = 16, POW = 17,
	BAND = 18, BOR = 19, BXOR = 20, SHL = 21, SHR = 22, SAR = 23,
	CONCAT = 24, EQ = 25, LT = 26, JMP = 27, JF = 28, CALL = 29, RET = 30,
	CLOSURE = 31, GETUPV = 32, SETUPV = 33, CLOSE = 34, VARARG = 35, SETLIST = 36,
	FPREP = 37, FLOOP = 38,
}

local NAMES = {}
for name, code in pairs(Op) do NAMES[code] = name end

-- Ops with a 16-bit b operand, for decoding; the jump ops are signed.
local WIDE = { [Op.LOADK] = true, [Op.JMP] = true, [Op.JF] = true, [Op.CLOSURE] = true,
               [Op.FPREP] = true, [Op.FLOOP] = true }
local SIGNED = { [Op.JMP] = true, [Op.JF] = true, [Op.FPREP] = true, [Op.FLOOP] = true }

-- Ops whose a register is a destination (used when tracing a call chain
-- backwards to the op that produced the callee).
local DST = {
	[Op.MOVE] = true, [Op.LOADK] = true, [Op.GETTAB] = true, [Op.GETFIELD] = true,
	[Op.NEWTAB] = true,
	[Op.LEN] = true, [Op.NOT] = true, [Op.UNM] = true, [Op.BNOT] = true,
	[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
	[Op.IDIV] = true, [Op.MOD] = true, [Op.POW] = true,
	[Op.BAND] = true, [Op.BOR] = true, [Op.BXOR] = true,
	[Op.SHL] = true, [Op.SHR] = true, [Op.SAR] = true,
	[Op.CONCAT] = true, [Op.EQ] = true, [Op.LT] = true,
	[Op.CALL] = true, [Op.CLOSURE] = true, [Op.GETUPV] = true, [Op.VARARG] = true,
	[Op.FPREP] = true, [Op.FLOOP] = true,
}

-- ============================================================================
-- ljbc decoding
--
-- A decoded proto keeps every number constant as its raw 8 bytes: a number's
-- Value bits are the double itself, so the bytes go into the consts buffer
-- verbatim. Nil and booleans keep their boxed Value bytes; string constants
-- are false in consts, with their text in strs (the call-chain tracer needs
-- the names); proto constants are false.
-- ============================================================================

-- The NaN-boxed nil/false/true as little-endian bytes (see vm/value.h).
local NIL_BYTES   = "\1\0\0\0\0\0\xFC\x7F"
local FALSE_BYTES = "\2\0\0\0\0\0\xFC\x7F"
local TRUE_BYTES  = "\3\0\0\0\0\0\xFC\x7F"

---@class lj.jit.Proto
---@field numParams number
---@field hasVararg boolean
---@field numUpvals number
---@field consts (string|false)[]
---@field strs (string|nil)[]
---@field ops lj.Instruction[]

--- Decodes nops instructions from s starting at the byte offset off
--- (1-based). Shared by the ljbc image reader and the proto reflection.
local function decodeOps(s, off, nops)
	local ops = {}
	for i = 1, nops do
		local o = off + 4 * (i - 1)
		local op, a, b, c = s:byte(o, o + 3)
		if WIDE[op] then
			local w = b + c * 256
			if SIGNED[op] and w >= 32768 then w = w - 65536 end
			ops[i] = { op, a, w, 0 }
		else
			ops[i] = { op, a, b, c }
		end
	end
	return ops
end

---@param img string  a complete ljbc image
---@return lj.jit.Proto
local function readChunk(img)
	if img:sub(1, 4) ~= "ljbc" then error("jit: not an ljbc image", 0) end
	local p = 5
	local function u8()
		local v = img:byte(p)
		p = p + 1
		return v
	end
	local function u16()
		local lo, hi = img:byte(p, p + 1)
		p = p + 2
		return lo + hi * 256
	end
	local function readProto()
		local numParams = u8()
		local hasVararg = u8() ~= 0
		u8()               -- numRegs; the jit manages its own frame
		local nupv, nconsts, nops = u16(), u16(), u16()
		p = p + nupv * 2   -- upvalue descriptors; the jit rejects upvalues anyway
		local consts, strs = {}, {}
		for i = 1, nconsts do
			local tag = u8()
			if tag == 3 then          -- f64
				consts[i] = img:sub(p, p + 7)
				p = p + 8
			elseif tag == 4 then      -- string
				local len = u16()
				strs[i] = img:sub(p, p + len - 1)
				p = p + len
				consts[i] = false
			elseif tag == 5 then      -- nested proto: skip; CLOSURE is unsupported anyway
				readProto()
				consts[i] = false
			else                      -- 0 nil, 1 false, 2 true: the boxed Value bytes
				consts[i] = tag == 0 and NIL_BYTES or tag == 1 and FALSE_BYTES or TRUE_BYTES
			end
		end
		local ops = decodeOps(img, p, nops)
		p = p + nops * 4
		p = p + nops * 8   -- per-op line/col debug info; the jit doesn't use it
		return {
			numParams = numParams, hasVararg = hasVararg, numUpvals = nupv,
			consts = consts, strs = strs, ops = ops,
		}
	end
	return readProto()
end

-- ============================================================================
-- Inlinable foreign calls (lj VM only)
--
-- A call like `math.floor(x)` compiles to a chain the jit can recognize:
--
--   LOADK  a+2, K"lib"        GETTAB a+1, R[0] (globals), a+2
--   LOADK  a+2, K"name"       GETTAB a,   a+1, a+2
--
-- followed by the argument setup and CALL a. When the chain resolves to a
-- bound foreign function (an FFun) whose arguments and result are all f64,
-- the CALL becomes a bare SysV call to the function's address and the chain
-- ops drop out. Resolution reads the current globals at compile time; a
-- shadowed global resolves to something that is not an FFun and the chunk
-- stays a compile error, never a wrong result.
-- ============================================================================

-- Reflection reads VM objects through ffi.addr at explicit byte offsets
-- (ffi.struct does not reproduce C's natural layout, so no struct mirrors).
-- Reads index refined pointers; u32 words are exactly representable in a
-- double, pointers are read as two u32 halves. The pointer types are built
-- lazily: this module also loads on the host toolchain, where lj's ffi
-- does not exist.
local u8p, u32p
local function ptrTypes()
	if not u8p then u8p, u32p = ffi.ptr(ffi.u8), ffi.ptr(ffi.u32) end
end

-- Addresses passed to the assembler must stay as ffi.u64 cdata. Converting a
-- pointer through a Lua number truncates its low bits once ASLR places it
-- above 2^53.
local function ptrU64(p) return ffi.cast(ffi.u64, p) end
local function loadU64(base, off)
	local v = ffi.u64()
	ffi.copy(ffi.addr(v) + 32, base + off, 8)
	return v
end
local function objectValueU64(x)
	ptrTypes()
	local v, p = ffi.u64(), ffi.addr(x)
	ffi.copy(ffi.addr(v) + 32, ffi.addr(p) + 32, 6)
	local bytes = ffi.cast(u8p, ffi.addr(v) + 32)
	bytes[6], bytes[7] = 0xFC, 0xFF
	return v
end

--- 4 bytes at base+off as a number.
local function peek4(base, off)
	ptrTypes()
	return ffi.cast(u32p, base + off)[0]
end

--- A little-endian uint16 at base+off. This avoids coupling reflected field
--- counts to a packed 32-bit read.
local function peek2(base, off)
	ptrTypes()
	local p = ffi.cast(u8p, base + off)
	return p[0] + p[1] * 256
end

--- The pointer at base+off, kept as cdata so ASLR addresses never pass
--- through a Lua double.
local function peekPtr(base, off)
	return ffi.cast(ffi.ptr, loadU64(base, off))
end

--- An object Value at base+off, unboxed to its raw pointer.
local function peekObjPtr(base, off)
	ptrTypes()
	local v = loadU64(base, off)
	local bytes = ffi.cast(u8p, ffi.addr(v) + 32)
	bytes[6], bytes[7] = 0, 0
	return ffi.cast(ffi.ptr, v)
end

--- n bytes at addr as a string.
local function peekStr(addr, n)
	return ffi.string(ffi.cast(ffi.ptr, addr), n)
end

--- The current value of a global, read at compile time. Names that are not
--- plain identifiers cannot have come from a `lib.name` expression.
---@return any
local function resolveGlobal(name)
	if not name:match("^[%a_][%w_]*$") then return nil end
	local f = load("return " .. name)
	if not f then return nil end
	local ok, v = pcall(f)
	if ok then return v end
	return nil
end

-- The F_* signature type codes (vm/ffi.h).
local F_VOID, F_BOOL, F_INT, F_I64, F_U64, F_F32, F_DOUBLE, F_STR, F_PTR =
	0, 1, 2, 3, 4, 5, 6, 7, 8

-- Inlining plans for bound foreign functions, cached by the function value:
-- the signature reflection reads VM memory, so it happens once per FFun no
-- matter how many chunks calling it are compiled.
local planCache = setmetatable({}, { __mode = "k" })

--- If fn is a bound foreign function, returns its inlining plan:
--- { addr, ret, args, nargs }, with one F_* code per argument. Anything
--- else: nil. The FFun layout is in vm/value.h.
---@return table?
local function ffunPlan(fn)
	if type(fn) ~= "function" then return nil end
	local cached = planCache[fn]
	if cached ~= nil then return cached or nil end
	ptrTypes()
	local plan = false
	local base = ffi.addr(fn)
	if peek4(base, 0) % 256 == 5 then   -- O_FFN
		local sig = peek4(base, 16)
		local ret, na = sig % 256, floor(sig / 65536) % 65536
		local args = {}
		local w = ffi.cast(u8p, base + 32)   -- sig[1..na], one F_* byte each
		for i = 0, na - 1 do args[i + 1] = w[i] end
		plan = { addr = loadU64(base, 24), ret = ret, args = args, nargs = na }
	end
	planCache[fn] = plan
	return plan or nil
end

-- Callee Values baked into generated code as immediates (the slow path of
-- an inlined foreign call). Anchored strongly: an immediate is invisible
-- to the GC, so the function must never be collected.
local bakedFns = {}

--- Traces a CALL op back through its callee chain. Returns the resolution
--- path and the chain's pc range, or nil when the shape doesn't match.
local function traceCall(ops, strs, i)
	local ins = ops[i]
	local a, b, c = ins[2], ins[3], ins[4]
	if b < 1 or b > 9 then return nil end   -- dynamic, or more than 8 arguments
	if c > 2 then return nil end            -- at most one result used
	-- The op that produced the callee, over the argument setup.
	local j = i - 1
	while j >= 1 do
		if DST[ops[j][1]] and ops[j][2] == a then break end
		j = j - 1
	end
	if j < 2 then return nil end
	local g2, g1 = ops[j], ops[j - 1]
	-- The common shape: R[a] = R[a+1][K] and R[a+1] = _G[K], both GETFIELD
	-- (the compiler's constant-key form; the key index must be a string).
	if g2[1] == Op.GETFIELD and g2[2] == a and g2[3] == a + 1 and strs[g2[4]] and
	   g1[1] == Op.GETFIELD and g1[2] == a + 1 and g1[3] == 0 and strs[g1[4]] then
		return { lib = strs[g1[4]], name = strs[g2[4]], first = j - 1, last = j }
	end
	-- The fallback shape: LOADK of the key into a register, then GETTAB
	-- (a constant index wider than a byte).
	if j >= 4 then
		local k2, k1 = ops[j - 2], ops[j - 3]
		if g2[1] == Op.GETTAB and g2[2] == a and g2[3] == a + 1 and g2[4] == a + 2 and
		   k2[1] == Op.LOADK and k2[2] == a + 2 and strs[k2[3]] and
		   g1[1] == Op.GETTAB and g1[2] == a + 1 and g1[3] == 0 and g1[4] == a + 2 and
		   k1[1] == Op.LOADK and k1[2] == a + 2 and strs[k1[3]] then
			return { lib = strs[k1[3]], name = strs[k2[3]], first = j - 3, last = j }
		end
	end
	return nil
end

--- Reads a live Proto into the same decoded shape readChunk produces for an
--- ljbc image. The Proto layout is in vm/value.h.
---@param base number  the Proto's address
---@return lj.jit.Proto
local function reflectProto(base)
	local heads = peek4(base, 16)   -- numParams, hasVararg, numRegs, pad
	local nupvals = peek2(base, 20)
	local nconsts = peek2(base, 22)
	local nops = peek2(base, 24)
	-- The constant Values as raw bytes; consts[0] (nil) sits at offset 1.
	ptrTypes()
	local caddr = peekPtr(base, 40)
	local raw = ffi.cast(u8p, caddr)
	local consts, strs = {}, {}
	for i = 1, nconsts do
		local o = i * 8   -- byte offset of consts[i] in the buffer
		if raw[o + 6] == 0xFC and raw[o + 7] == 0xFF then
			-- An object (SIGN|QNAN|ptr48): strings are usable, as text for
			-- the call-chain tracer; nested protos keep their raw Value
			-- bytes, which the CLOSURE op's generated code needs (the GC
			-- traces the proto through the chunk's own constant, so the
			-- blob's copy stays valid).
			local addr = peekObjPtr(caddr, o)
			local kind = peek4(addr, 0) % 256
			if kind == 0 then   -- O_STR
				strs[i] = peekStr(peekPtr(addr, 24), peek4(addr, 16))
				-- Interned strings are immortal and the GC never moves them,
				-- so the blob can carry the boxed Value itself and LOADK
				-- becomes a plain load instead of an intern call per use.
				consts[i] = peekStr(caddr + o, 8)
			elseif kind == 4 then   -- O_PRO
				consts[i] = peekStr(caddr + o, 8)
			else
				consts[i] = false
			end
		elseif raw[o + 6] ~= 0xFC or raw[o + 7] ~= 0x7F then
			consts[i] = peekStr(caddr + o, 8)   -- a number: the bytes are the Value
		else
			local lo = raw[o]
			if lo == 1 or lo == 2 or lo == 3 then
				consts[i] = lo == 1 and NIL_BYTES or lo == 2 and FALSE_BYTES or TRUE_BYTES
			else
				consts[i] = false
			end
		end
	end
	return {
		numParams = heads % 256, hasVararg = floor(heads / 256) % 256 ~= 0,
		numUpvals = nupvals, consts = consts, strs = strs,
		ops = decodeOps(peekStr(peekPtr(base, 48), nops * 4), 1, nops),
	}
end

-- ============================================================================
-- Code generation
--
-- The generated function uses the VM's jit calling convention:
--
--   rdi = argument Values, esi = nargs, rdx = result Value slot,
--   rcx = the constant Values (8 bytes each, indexed like LOADK),
--   r8 = the closure the code was compiled from (for GETUPV/SETUPV/CLOSURE),
--   r9 = nres (dynamic returns truncate to it, like the interpreter).
--
-- It returns the number of results written, or -1 to bail out to the
-- interpreter. Every VM register gets a stack slot at [rbp - 40 - 8*(r+1)]
-- that holds its raw Value; the 40 bytes above the slots are the saved
-- callee-saved registers, which keep the calling-convention pointers alive
-- across inlined foreign calls and runtime-helper calls (rbx = result
-- slot, r12 = constants, r13 = arguments, r14 = nargs, r15 = the QNAN
-- tag). Slot 0 is initialized from the VM's globals table when the chunk
-- uses a runtime-helper op, so global reads and writes are plain table
-- operations on it.
--
-- Slots that feed arithmetic or the numeric-for ops are tag-checked (a
-- number's Value bits are the double itself, so a checked slot loads
-- straight into an xmm register); anything unexpected bails out.
-- Comparisons produce the boxed booleans QNAN|2 / QNAN|3; jumps are
-- resolved through one asm label per bytecode pc that is a jump target.
-- ============================================================================

local rax, rcx, rdx, rsi, rdi, rsp, rbp, r10, r11, rbx, r12, r13, r14, r15 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rsp, asm.rbp, asm.r10, asm.r11,
      asm.rbx, asm.r12, asm.r13, asm.r14, asm.r15
-- SSE instructions use the same register numbers: xmm0 is rax, xmm1 is rcx.
local xmm0, xmm1, xmm2, xmm3 = asm.rax, asm.rcx, asm.rdx, asm.rbx
-- The foreign-call argument registers, xmm0..xmm7.
local XMM = { [0] = asm.rax, asm.rcx, asm.rdx, asm.rbx, asm.rsp, asm.rbp, asm.rsi, asm.rdi }

local QNAN = 0x7FFC * 2 ^ 48   -- the NaN-box tag: (v & QNAN) == QNAN means "not a number"
local SIGN = 2 ^ 63            -- the sign bit, flipped by UNM

local SAVED = 40               -- rbx, r12, r13, r14, r15

local SUPPORTED = {
	[Op.MOVE] = true, [Op.LOADK] = true,
	[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
	[Op.IDIV] = true, [Op.MOD] = true, [Op.POW] = true,
	[Op.BAND] = true, [Op.BOR] = true, [Op.BXOR] = true, [Op.BNOT] = true,
	[Op.SHL] = true, [Op.SHR] = true, [Op.SAR] = true,
	[Op.UNM] = true, [Op.NOT] = true, [Op.EQ] = true, [Op.LT] = true,
	[Op.JMP] = true, [Op.JF] = true, [Op.FPREP] = true, [Op.FLOOP] = true,
	[Op.VARARG] = true, [Op.RET] = true,
}

-- Ops that compile to a call into the VM's runtime helpers (the jitRt*
-- functions in vm/interp.c). The VM publishes their addresses through the
-- jit.rt native; the codegen bakes them in as immediates. Available only
-- on the lj VM.
local RT_OPS = {
	[Op.GETTAB] = true, [Op.SETTAB] = true,
	[Op.GETFIELD] = true, [Op.SETFIELD] = true,
	[Op.NEWTAB] = true, [Op.CONCAT] = true, [Op.LEN] = true,
}

-- The runtime helper addresses as numbers, resolved lazily (nil on the
-- host toolchain, where the jit.rt native does not exist). onLj is
-- assigned where the executable-memory section starts; nativeRt is
-- captured from the VM's `jit` global at the bottom of this module.
local onLj, nativeRt
local rtCache
local function runtime()
	if rtCache ~= nil then return rtCache or nil end
	if not onLj or type(nativeRt) ~= "function" then rtCache = false return nil end
	local t = nativeRt()
	rtCache = {
		gettab = ptrU64(t.gettab), settab = ptrU64(t.settab),
		newtab = ptrU64(t.newtab), concat = ptrU64(t.concat),
		len = ptrU64(t.len), pow = ptrU64(t.pow),
		globals = ptrU64(t.globals), str = ptrU64(t.str),
		call = ptrU64(t.call), vararg = ptrU64(t.vararg),
		vpack = ptrU64(t.vpack), setlist = ptrU64(t.setlist),
		closure = ptrU64(t.closure), close = ptrU64(t.close),
		ptrbox = ptrU64(t.ptrbox), strbox = ptrU64(t.strbox),
	}
	return rtCache
end

local BINARY = { [Op.ADD] = "addsd", [Op.SUB] = "subsd", [Op.MUL] = "mulsd", [Op.DIV] = "divsd" }

-- The bitwise ops: integer ALU ops, and shifts whose count goes in cl.
-- Both kinds convert their operands double->int64 (cvttsd2si, exactly C's
-- (int64_t)x) and the result back (cvtsi2sd), matching the interpreter's
-- BITOP macro bit for bit.
local BITALU = { [Op.BAND] = "band", [Op.BOR] = "bor", [Op.BXOR] = "bxor" }
local BITSH = { [Op.SHL] = "shl", [Op.SHR] = "shr", [Op.SAR] = "sar" }

local function slot(r) return -(SAVED + 8 * (r + 1)) end

--- Compiles a decoded proto to machine code. Returns the code as a string
--- and the constant Values as one 8-bytes-each blob.
---
--- With region = { lo = lo, hi = hi } only the for-loop FPREP at lo through
--- the FLOOP at hi is compiled, for the VM's hot-loop on-stack replacement
--- (jit._hotloop): the code expects the interpreter's register array in rdi
--- instead of the call arguments, loads the registers it touches on entry,
--- and returns the continuation pc (hi + 1) after writing the registers
--- back. A guard failure returns 0 without writing anything back, so the
--- interpreter re-runs the loop from the FPREP — exact, because the
--- supported ops have no observable side effects.
---@param proto lj.jit.Proto
---@param region? { lo: number, hi: number }
---@return string code
---@return string consts
local function compileProto(proto, region)
	local ops, strs, consts = proto.ops, proto.strs, proto.consts
	local nops = #ops
	local first, last = 1, nops
	if region then first, last = region.lo, region.hi end

	-- The VM's runtime helpers: GETTAB/SETTAB/NEWTAB/CONCAT and string
	-- constants compile to calls into the interpreter's own C functions.
	local rt = runtime()
	local usesRt = false
	-- String constants live in the consts blob after the Values; strOff[i]
	-- is the byte offset of consts i's text.
	local strOff = {}
	do
		local off = #consts * 8
		for i = 1, #consts do
			if not consts[i] and strs[i] then
				strOff[i] = off
				off = off + #strs[i]
			end
		end
	end

	-- Find inlinable foreign calls (lj VM only). inlineInfo[pc] describes
	-- the call; chainSkip[pc] marks the chain ops that drop out. A call
	-- that doesn't resolve to a marshalable foreign function is not an
	-- error: it compiles to a generic runtime call (jitRtCall).
	local canFFI = rt and type(ffi) == "table" and type(ffi.addr) == "function"
	local inlineInfo, chainSkip = {}, {}
	if canFFI then
		for i = first, last do
			if ops[i][1] == Op.CALL then
				local t = traceCall(ops, strs, i)
				if t then
					local lib = resolveGlobal(t.lib)
					local fn = type(lib) == "table" and lib[t.name] or nil
					local plan = fn and ffunPlan(fn)
					if not plan then error("jit: unsupported op CALL", 0) end
					if plan.nargs == ops[i][3] - 1 and ops[i][4] <= 2 and plan.nargs <= 14 then
						-- The SysV register classes must both fit.
						local ni, ns = 0, 0
						for _, ty in ipairs(plan.args) do
							if ty == F_DOUBLE or ty == F_F32 then ns = ns + 1 else ni = ni + 1 end
						end
						if ni <= 6 and ns <= 8 then
							-- The chain ops drop out; the CALL emits both the
							-- inlined fast path and a generic-call slow path.
							for p = t.first, t.last do chainSkip[p] = true end
							bakedFns[fn] = true
							inlineInfo[i] = {
								plan = plan, store = ops[i][4] == 2 or ops[i][4] == 0,
								callee = objectValueU64(fn),
							}
						end
					end
				end
			end
		end
	end

	-- Validate every op, find the frame's register usage, and collect the
	-- jump targets: a jump at pc i lands on i + 1 + offset. Dynamic ops
	-- (multiret CALL, dynamic VARARG/RET, SETLIST) track the frame's stack
	-- top in a dedicated slot at runtime.
	local maxReg = 0
	local function touch(r) if r > maxReg then maxReg = r end end
	-- The prologue writes the parameters into slots 1..numParams.
	if not region then for p = 1, proto.numParams do touch(p) end end
	local targets = {}
	local needsTop = false          -- a runtime slot holds the frame top
	local needsCls = proto.numUpvals > 0   -- upvalue ops need the closure (r8)
	local hasClosure = false        -- CLOSURE ops: an open-upvalue list lives in the frame
	local needsScratch = false      -- an inlined call marshals integer-class arguments
	for i = first, last do
		if chainSkip[i] then goto continue end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if op == Op.CALL then
			if inlineInfo[i] then
				touch(a)
				for r = a + 1, a + inlineInfo[i].plan.nargs do touch(r) end
				for _, ty in ipairs(inlineInfo[i].plan.args) do
					if ty ~= F_DOUBLE and ty ~= F_F32 then needsScratch = true end
				end
			else
				if not rt then error("jit: unsupported op CALL", 0) end
				-- A static call runs to completion through the runtime helper;
				-- exact bails make its side effects safe in a region.  A
				-- dynamic call tracks the frame top, which a region has no way
				-- to observe, so it stays whole-chunk only.
				if region and (b == 0 or c == 0) then
					error("jit: dynamic CALL inside a hot loop is not supported", 0)
				end
				usesRt = true
				touch(a)
				if b > 0 then
					for r = a + 1, a + b - 1 do touch(r) end
				else
					needsTop = true   -- arguments run up to the frame top
				end
				if c > 0 then
					for r = a, a + c - 2 do touch(r) end
				else
					needsTop = true   -- the results become the frame top
				end
			end
		elseif RT_OPS[op] then
			if not rt then error("jit: unsupported op " .. NAMES[op], 0) end
			-- A runtime call may write a table or run a metamethod.  Exact
			-- bails resume at the failing op, so regions may contain them.
			usesRt = true
			touch(a)
			if op ~= Op.NEWTAB then touch(b) end          -- LEN reads only b
			if op ~= Op.NEWTAB and op ~= Op.LEN then touch(c) end
		elseif op == Op.CLOSURE then
			if not rt then error("jit: unsupported op CLOSURE", 0) end
			-- The captured slots live in the generated frame; a region frame is
			-- re-created on every back-edge, so closures cannot capture it.
			if region then error("jit: CLOSURE inside a hot loop is not supported", 0) end
			-- The sub-proto's raw Value is only known when reflecting a live
			-- proto; an ljbc image has no live objects.
			if not (b >= 1 and b <= #consts and consts[b] and not strs[b]) then
				error("jit: CLOSURE needs a live chunk (jit.compile of source with nested functions is not supported)", 0)
			end
			usesRt = true
			hasClosure = true
			needsCls = true
			touch(a)
		elseif op == Op.GETUPV then
			needsCls = true
			touch(a)
		elseif op == Op.SETUPV then
			-- A write through an upvalue escapes the frame; a region bail does
			-- not roll it back.
			if region then error("jit: SETUPV inside a hot loop is not supported", 0) end
			needsCls = true
			touch(b)
		elseif op == Op.CLOSE then
			if not rt then error("jit: unsupported op CLOSE", 0) end
			if region then error("jit: CLOSE inside a hot loop is not supported", 0) end
			-- Without a CLOSURE op in the same chunk the frame's open-upvalue
			-- list is always empty, so the CLOSE emits nothing.
		elseif op == Op.SETLIST then
			if not rt then error("jit: unsupported op SETLIST", 0) end
			if region then error("jit: SETLIST inside a hot loop is not supported", 0) end
			usesRt = true
			needsTop = true
			touch(a) touch(b) touch(c)
		elseif not SUPPORTED[op] then
			error("jit: unsupported op " .. (NAMES[op] or tostring(op)), 0)
		elseif op == Op.VARARG then
			if region then error("jit: varargs inside a hot loop are not supported", 0) end
			if b < 2 then
				if not rt then error("jit: dynamic varargs are not supported", 0) end
				usesRt = true
				if b == 0 then needsTop = true end
				touch(a)
			else
				for r = a, a + b - 2 do touch(r) end
			end
		elseif op == Op.RET then
			if region then error("jit: returns inside a hot loop are not supported", 0) end
			if b == 0 then
				needsTop = true
			else
				for r = a, a + b - 2 do touch(r) end
			end
		elseif op == Op.LOADK then
			if b >= 1 and b <= #consts and not consts[b] and not (rt and strs[b]) then
				error("jit: only number, boolean, nil and string constants are supported", 0)
			end
			touch(a)
		elseif op == Op.JMP then
			targets[i + 1 + b] = true
		elseif op == Op.JF then
			touch(a)
			targets[i + 1 + b] = true
		elseif op == Op.FPREP or op == Op.FLOOP then
			touch(a) touch(a + 1) touch(a + 2)
			targets[i + 1 + b] = true
		elseif op == Op.NOT or op == Op.BNOT then
			touch(a) touch(b)
		elseif op == Op.POW then
			-- pow is a bare libm call (its address comes from jit.rt, like the
			-- runtime helpers), but it is pure: no side effects, no errors, so
			-- loop regions may contain it.
			if not rt then error("jit: unsupported op POW", 0) end
			touch(a) touch(b) touch(c)
		elseif op == Op.IDIV or op == Op.MOD or BITALU[op] or BITSH[op] then
			touch(a) touch(b) touch(c)
		elseif op == Op.EQ or op == Op.LT then
			touch(a) touch(b) touch(c)
		else
			touch(a) touch(b)
			if BINARY[op] then touch(c) end
		end
		::continue::
	end
	for t in pairs(targets) do
		if region then
			-- Inside the region, or the loop exit (hi + 1): the region's
			-- "leave the loop" edge.
			if t < first or t > last + 1 then error("jit: jump target out of range", 0) end
		elseif t < 1 or t > nops then
			error("jit: jump target out of range", 0)
		end
	end
	-- Where a jump to bytecode pc t lands; in a region, the loop exit is the
	-- write-back-and-return stub.
	local function targetLabel(t)
		if region and t == last + 1 then return "rexit" end
		return "pc" .. t
	end

	-- Extra frame slots, below the register slots: the runtime frame top and
	-- nres (dynamic ops), the closure pointer (upvalue ops), the open-
	-- upvalue list head (CLOSURE ops), and the integer-argument marshalling
	-- scratch of inlined foreign calls. With dynamic ops the frame covers
	-- the full register file, because the runtime top can run past the
	-- statically touched registers.
	local frameReg = needsTop and 255 or maxReg
	local extra = 0
	local function extraSlot()
		extra = extra + 1
		return -(SAVED + 8 * (frameReg + 1 + extra))
	end
	local topOff = needsTop and extraSlot() or nil
	local nresOff = needsTop and extraSlot() or nil
	local clsOff = needsCls and extraSlot() or nil
	local openOff = hasClosure and extraSlot() or nil
	local scrOff = needsScratch and extraSlot() or nil
	if needsScratch then extra = extra + 5 end   -- 6 u64 at scrOff - 8*j

	local m = asm.new()
	local raw = (frameReg + 1) * 8 + extra * 8
	local frame = ceil((SAVED + raw + 8) / 16) * 16 - 8   -- ≡ 8 (mod 16)
	m:push(rbp)
	m:mov(rbp, rsp)
	m:push(rbx)
	m:push(r12)
	m:push(r13)
	m:push(r14)
	m:push(r15)
	m:sub(rsp, frame)
	m:mov(rbx, rdx)      -- result slot
	m:mov(r12, rcx)      -- constant Values
	m:mov(r13, rdi)      -- argument Values (region: the register array)
	m:mov(r14, rsi)      -- nargs
	m:mov(r15, QNAN)     -- the NaN-box tag, for every number guard
	if topOff then
		m:bxor(rax, rax)
		m:store(rbp, topOff, rax)     -- the frame top starts at 0
		m:store(rbp, nresOff, asm.r9) -- for truncating dynamic returns
	end
	if clsOff then m:store(rbp, clsOff, asm.r8) end   -- the compiled-from closure
	if openOff then
		m:bxor(rax, rax)
		m:store(rbp, openOff, rax)    -- the open-upvalue list starts empty
	end
	if rt and usesRt and not region then
		-- R[0] is the globals table: fetch it from the VM, so GETTAB/SETTAB
		-- on globals work exactly like in the interpreter.
		m:mov(rax, rt.globals)
		m:call(rax)
		m:store(rbp, slot(0), rax)
	end
	if not region then
		-- R[1..numParams] are the declared arguments, padded with nil when
		-- the call passed fewer. Values load unguarded: every use site that
		-- needs a number checks the tag itself.
		for p = 1, proto.numParams do
			m:cmp(r14, p)
			m:jl("param" .. p)
			m:load(rax, r13, 8 * (p - 1))
			m:jmp("paramd" .. p)
			m:label("param" .. p)
			m:mov(rax, r15)
			m:add(rax, 1)   -- the boxed nil
			m:label("paramd" .. p)
			m:store(rbp, slot(p), rax)
		end
	end
	if region then
		-- OSR entry: pull every register the region touches out of the
		-- interpreter's array into the private slots.
		for r = 0, maxReg do
			m:load(rax, r13, 8 * r)
			m:store(rbp, slot(r), rax)
		end
	end

	-- rax = the raw bits of the slot at rbp+off; bails when not a number.
	-- In a region, a bail reports the current op so the interpreter resumes
	-- exactly there: the region may have committed side effects, so it must
	-- never be re-run from the loop head.
	local bailSeq = 0
	local function bailAt()
		m:mov(rax, curOp)   -- the 1-based op to resume at
		m:jmp("bail")
	end
	local function guardNum(off)
		m:load(rax, rbp, off)
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		if region then
			bailSeq = bailSeq + 1
			local ok = "gok" .. bailSeq
			m:jne(ok)
			bailAt()
			m:label(ok)
		else
			m:je("bail")
		end
	end

	-- reg = the boxed nil / boolean Value (QNAN|1, QNAN|2, QNAN|3).
	local function loadBoxed(reg, low) m:mov(reg, r15) m:add(reg, low) end

	-- If `reg` holds a non-number, bail at the current op (EQ's slow path:
	-- raw-unequal values may have metamethods, so the interpreter decides).
	local function guardNonNum(reg)
		m:mov(r11, reg)
		m:band(r11, r15)
		m:cmp(r11, r15)
		if region then
			bailSeq = bailSeq + 1
			local ok = "gok" .. bailSeq
			m:jne(ok)
			bailAt()
			m:label(ok)
		else
			m:je("bail")
		end
	end

	-- Like guardNum, but jumps to a given label instead of bailing (the
	-- slow path of an inlined foreign call).
	local function guardNumTo(off, label)
		m:load(rax, rbp, off)
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		m:je(label)
	end

	-- Closes every upvalue the frame's CLOSURE ops opened (none when the
	-- chunk has none). Runs before every exit from the generated code, like
	-- the interpreter's frame teardown.
	local function closeAll()
		if not hasClosure then return end
		m:mov(rdi, rbp)
		m:add(rdi, openOff)
		m:bxor(rsi, rsi)
		m:mov(rax, rt.close)
		m:call(rax)
	end

	-- Emits a generic CALL through the runtime helper:
	-- jitRtCall(fn, &slot(a+1), nargs, &slot(a), want, maxout). A dynamic
	-- argument count reads the frame top; a multiret call stores the new top.
	local function emitCall(i, a, b, c, imm)
		if imm then
			m:mov(rdi, imm)   -- the known callee, baked as an immediate
		else
			m:load(rdi, rbp, slot(a))
		end
		m:mov(rsi, rbp)
		m:add(rsi, slot(a + 1))
		if b > 0 then
			m:mov(rdx, b - 1)
		else
			m:load(rdx, rbp, topOff)
			m:sub(rdx, a + 1)
		end
		m:mov(rcx, rbp)
		m:add(rcx, slot(a))
		if c > 0 then m:mov(asm.r8, c - 1) else m:mov(asm.r8, -1) end
		m:mov(asm.r9, frameReg - a + 1)
		m:mov(rax, rt.call)
		m:call(rax)
		if c == 0 then
			m:add(rax, a)
			m:store(rbp, topOff, rax)
		end
	end

	-- The SysV integer-argument registers, in order.
	local INTREG = { rdi, rsi, rdx, rcx, asm.r8, asm.r9 }
	-- The marshalling temp: never an argument register (those are xmm0-7).
	local xmmT = { n = 8 }
	local PAYL = 2 ^ 48 - 1   -- the object-pointer mask

	-- Emits an inlined foreign call: the arguments marshal straight into the
	-- SysV registers with type checks, the call is a bare call to the
	-- function's address, and the result is boxed per the signature. Any
	-- value outside the inline-supported kinds jumps to a slow path that
	-- re-does the call through the generic runtime helper — exact, because
	-- the helper applies the full conversions (and produces the proper
	-- errors) itself.
	local function emitInlineCall(i, a, b, c)
		local info = inlineInfo[i]
		local plan = info.plan
		local slow, done = "fsl" .. i, "fdn" .. i
		local si, ii = 0, 0   -- SSE and integer register counts
		for j = 1, plan.nargs do
			local ty = plan.args[j]
			local roff = slot(a + j)
			local pfx = "fp" .. i .. "_" .. j
			if ty == F_DOUBLE then
				guardNumTo(roff, slow)
				m:loadsd(XMM[si], rbp, roff)
				si = si + 1
			elseif ty == F_F32 then
				guardNumTo(roff, slow)
				m:loadsd(XMM[si], rbp, roff)
				m:cvtsd2ss(XMM[si], XMM[si])
				si = si + 1
			elseif ty == F_INT or ty == F_I64 or ty == F_U64 then
				-- (int64_t)x is cvttsd2si, exactly toInt of a plain number.
				guardNumTo(roff, slow)
				m:loadsd(xmmT, rbp, roff)
				m:cvttsd2si(rax, xmmT)
				m:store(rbp, scrOff - 8 * ii, rax)
				ii = ii + 1
			elseif ty == F_BOOL then
				-- 0 for nil/false, 1 for anything else: the same unsigned
				-- trick as the falsy() check.
				m:load(rax, rbp, roff)
				loadBoxed(r10, 1)
				m:sub(rax, r10)
				m:bxor(r10, r10)
				m:cmp(rax, 2)      -- CF iff the value is falsy
				m:sbb(r10, r10)    -- -CF
				m:add(r10, 1)      -- 0 falsy, 1 truthy
				m:store(rbp, scrOff - 8 * ii, r10)
				ii = ii + 1
			elseif ty == F_PTR or ty == F_STR then
				-- valueToPtr: nil -> NULL (pointers only), a number converts
				-- like (void*)(int64_t)x (pointers only), a string passes its
				-- data, a ptr cdata unboxes, any other cdata passes the
				-- address of its payload. Anything else takes the slow path.
				m:load(rax, rbp, roff)
				if ty == F_PTR then
					loadBoxed(r10, 1)
					m:cmp(rax, r10)
					m:je(pfx .. "nil")
					m:mov(r10, rax)
					m:band(r10, r15)
					m:cmp(r10, r15)
					m:jne(pfx .. "num")
				end
				-- An object Value is SIGN|QNAN|ptr48: sign-extending the top
				-- 16 bits gives -4 exactly for objects.
				m:mov(r10, rax)
				m:sar(r10, 48)
				m:cmp(r10, -4)
				m:jne(slow)
				m:mov(r10, PAYL)
				m:band(r10, rax)         -- the raw object pointer
				m:loadb(r11, r10, 0)     -- the object kind
				m:cmp(r11, 0)            -- O_STR
				m:je(pfx .. "str")
				m:cmp(r11, 7)            -- O_CD
				m:jne(slow)
				m:load(r11, r10, 16)     -- cdata->ct
				m:loadb(r11, r11, 16)    -- ct->ct
				m:cmp(r11, 10)           -- CT_PTR
				m:jne(pfx .. "ref")
				m:load(r10, r10, 32)     -- unbox the pointer payload
				m:jmp(pfx .. "st")
				m:label(pfx .. "ref")
				m:add(r10, 32)           -- the payload's address
				m:jmp(pfx .. "st")
				m:label(pfx .. "str")
				m:load(r10, r10, 24)     -- str->data
				m:jmp(pfx .. "st")
				if ty == F_PTR then
					m:label(pfx .. "nil")
					m:bxor(r10, r10)
					m:jmp(pfx .. "st")
					m:label(pfx .. "num")
					m:loadsd(xmmT, rbp, roff)
					m:cvttsd2si(r10, xmmT)
				end
				m:label(pfx .. "st")
				m:store(rbp, scrOff - 8 * ii, r10)
				ii = ii + 1
			else
				m:jmp(slow)   -- an F_* type the jit doesn't marshal
			end
		end
		for k = 0, ii - 1 do m:load(INTREG[k + 1], rbp, scrOff - 8 * k) end
		m:mov(rax, si)      -- al: live vector registers, for variadic callees
		m:mov(r11, plan.addr)
		m:call(r11)
		local r = plan.ret
		local dst = slot(a)
		if r == F_VOID then
			-- The interpreter pads the wanted result with nil.
			if info.store then loadBoxed(rax, 1) m:store(rbp, dst, rax) end
		elseif r == F_DOUBLE then
			if info.store then m:storesd(rbp, dst, xmm0) end
		elseif r == F_F32 then
			if info.store then m:cvtss2sd(xmm0, xmm0) m:storesd(rbp, dst, xmm0) end
		elseif r == F_INT then
			if info.store then
				m:movsxd(rax, rax)
				m:cvtsi2sd(xmm0, rax)
				m:storesd(rbp, dst, xmm0)
			end
		elseif r == F_I64 then
			if info.store then
				m:cvtsi2sd(xmm0, rax)
				m:storesd(rbp, dst, xmm0)
			end
		elseif r == F_U64 then
			if info.store then
				-- (double)(uint64_t)x: halve-and-double for the sign-bit case.
				m:test(rax, rax)
				m:js("fu" .. i)
				m:cvtsi2sd(xmm0, rax)
				m:jmp("fud" .. i)
				m:label("fu" .. i)
				m:mov(r10, rax)
				m:shr(r10, 1)
				m:band(rax, 1)
				m:bor(r10, rax)
				m:cvtsi2sd(xmm0, r10)
				m:addsd(xmm0, xmm0)
				m:label("fud" .. i)
				m:storesd(rbp, dst, xmm0)
			end
		elseif r == F_BOOL then
			if info.store then
				m:test(rax, rax)
				m:jne("fb" .. i)
				loadBoxed(rax, 2)
				m:jmp("fbd" .. i)
				m:label("fb" .. i)
				loadBoxed(rax, 3)
				m:label("fbd" .. i)
				m:store(rbp, dst, rax)
			end
		elseif r == F_PTR or r == F_STR then
			-- NULL boxes as nil, anything else as a ptr cdata / a string.
			m:mov(rdi, rax)
			m:mov(rax, r == F_PTR and rt.ptrbox or rt.strbox)
			m:call(rax)
			if info.store then m:store(rbp, dst, rax) end
		end
		if c == 0 then
			m:mov(rax, a + 1)
			m:store(rbp, topOff, rax)
		end
		m:jmp(done)
		-- The slow path: the callee is known (the plan resolved it), so its
		-- Value is baked as an immediate; jitRtCall applies the full
		-- argument conversions.
		m:label(slow)
		emitCall(i, a, b, c, info.callee)
		m:label(done)
	end

	-- Flags for "R[r] is falsy": nil and false are QNAN|1 and QNAN|2, so
	-- bits - (QNAN|1) <= 1 (unsigned) exactly for the falsy values.
	local function falsy(r)
		m:load(rax, rbp, slot(r))
		loadBoxed(r10, 1)
		m:sub(rax, r10)
		m:cmp(rax, 1)
	end

	-- 0.0 in xmm3, for the step-sign compares of the for ops.
	local function zero3()
		m:bxor(rax, rax)
		m:cvtsi2sd(xmm3, rax)
	end

	local function epilogue()
		m:mov(rsp, rbp)
		m:sub(rsp, SAVED)
		m:pop(r15)
		m:pop(r14)
		m:pop(r13)
		m:pop(r12)
		m:pop(rbx)
		m:pop(rbp)
		m:ret()
	end
	-- Loads a GETFIELD/SETFIELD key constant (index k, 1-based) into dst,
	-- exactly like LOADK: direct for number/boolean/nil and live-chunk
	-- strings, runtime interning for image-compiled string constants, nil
	-- for an out-of-range index (the interpreter's convention). rdi is
	-- preserved: the caller holds the table operand there.
	local function loadKeyConst(dst, k)
		if k >= 1 and k <= #consts and consts[k] then
			m:load(dst, r12, 8 * (k - 1))
		elseif k >= 1 and k <= #consts and strs[k] then
			m:mov(r10, r12)
			m:add(r10, strOff[k])
			m:mov(rsi, #strs[k])
			m:mov(rax, rt.str)
			m:mov(rdi, r10)
			m:call(rax)
			m:mov(dst, rax)
		else
			loadBoxed(dst, 1)   -- nil
		end
	end

	-- The registers an op writes (nil when a dynamic op may write any).
	-- Used to prove the numeric-for state survives the region body, so the
	-- FLOOP's per-iteration number guards can be dropped.
	local function opWrites(ins)
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if op == Op.CALL then
			if c == 0 then return nil end   -- dynamic result count
			local t = {}
			for r = a, a + c - 2 do t[r] = true end
			return t
		elseif op == Op.VARARG then
			if b < 2 then return nil end   -- dynamic or packing
			local t = {}
			for r = a, a + b - 2 do t[r] = true end
			return t
		elseif DST[op] then
			return { [a] = true }
		end
		return {}
	end

	-- Inline array fast path for GETTAB: rax = t->arr[ai-1] when t is a
	-- plain table (no metatable involved for a hit) and k is a dense
	-- integer key within alen holding a non-nil value.  Otherwise falls
	-- through to `slow` (the runtime helper); success leaves the value in
	-- rax and jumps to `done`.  Mirrors tabGet's array fast path exactly.
	-- rdi/rsi keep the boxed operands for the slow path; r10 is the
	-- extracted table pointer.
	local function emitFastGetTab(slow, done, keySlot)
		-- Table layout (vm/value.h): kind@0, n@16, alen@24, acap@28, arr@32,
		-- meta@112; O_TAB = 1.  SIGN|QNAN as a signed i64 is -(2^50) and the
		-- pointer mask is 2^48-1 (parentheses: unary minus binds tighter
		-- than ^ in this parser).
		m:mov(r11, -(2 ^ 50))
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:cmp(r10, r11)
		m:jne(slow)
		m:mov(r11, 2 ^ 48 - 1)   -- the object-pointer mask
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 1)
		m:jne(slow)
		m:mov(r11, rsi)
		m:band(r11, r15)
		m:cmp(r11, r15)
		m:je(slow)
		m:loadsd(xmm0, rbp, keySlot)
		m:cvttsd2si(rax, xmm0)
		m:cmp(rax, 1)
		m:jl(slow)
		m:mov(r11, 4294967296)
		m:cmp(rax, r11)
		m:jae(slow)
		m:cvtsi2sd(xmm1, rax)
		m:ucomisd(xmm1, xmm0)
		m:jne(slow)
		m:load(r11, r10, 24)   -- alen (zero-extend the low 32 bits)
		m:shl(r11, 32)
		m:shr(r11, 32)
		m:cmp(rax, r11)
		m:ja(slow)
		m:load(r11, r10, 32)   -- t->arr
		m:dec(rax)
		m:shl(rax, 3)
		m:add(r11, rax)
		m:load(rax, r11, 0)
		loadBoxed(r11, 1)
		m:cmp(rax, r11)
		m:je(slow)
		m:jmp(done)
	end

	-- Inline array fast path for SETTAB: arr[ai-1] = v for an occupied
	-- slot, or a plain append at alen+1 when the table has no hash entries
	-- and room to grow.  Falls through to `slow` (the runtime helper)
	-- otherwise; success jumps to `done`.  Mirrors settabFast's array
	-- writes exactly (a metatable routes stores through __newindex, so it
	-- always takes the slow path).
	local function emitFastSetTab(slow, done, keySlot)
		m:mov(r11, -(2 ^ 50))
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:cmp(r10, r11)
		m:jne(slow)
		m:mov(r11, 2 ^ 48 - 1)   -- the object-pointer mask
		m:mov(r10, rdi)
		m:band(r10, r11)
		m:loadb(r11, r10, 0)
		m:cmp(r11, 1)
		m:jne(slow)
		m:mov(r11, rsi)
		m:band(r11, r15)
		m:cmp(r11, r15)
		m:je(slow)
		m:loadsd(xmm0, rbp, keySlot)
		m:cvttsd2si(rax, xmm0)
		m:cmp(rax, 1)
		m:jl(slow)
		m:mov(r11, 4294967296)
		m:cmp(rax, r11)
		m:jae(slow)
		m:cvtsi2sd(xmm1, rax)
		m:ucomisd(xmm1, xmm0)
		m:jne(slow)
		m:load(r11, r10, 112)  -- t->meta
		m:test(r11, r11)
		m:jne(slow)
		m:load(r11, r10, 24)   -- alen
		m:shl(r11, 32)
		m:shr(r11, 32)
		m:cmp(rax, r11)
		m:jbe(done .. "w")    -- occupied slot: raw write
		m:inc(r11)             -- alen + 1
		m:cmp(rax, r11)
		m:jne(slow)            -- sparse key
		-- Append: no hash entries (a sparse write could have parked this
		-- key there), a non-nil value, and room in the array.
		m:load(r11, r10, 16)   -- t->n
		m:shl(r11, 32)
		m:shr(r11, 32)
		m:test(r11, r11)
		m:jne(slow)
		loadBoxed(r11, 1)
		m:cmp(rdx, r11)
		m:je(slow)
		m:load(r11, r10, 28)   -- t->acap
		m:shl(r11, 32)
		m:shr(r11, 32)
		m:cmp(rax, r11)
		m:ja(slow)             -- needs growth: the helper reallocs
		m:storel(r10, 24, rax) -- alen = ai
		m:label(done .. "w")
		m:load(r11, r10, 32)   -- t->arr
		m:dec(rax)
		m:shl(rax, 3)
		m:add(r11, rax)
		m:store(r11, 0, rdx)   -- arr[ai-1] = v
		m:jmp(done)
	end

	for i = first, last do
		curOp = i
		if targets[i] and (not region or i <= last) then m:label("pc" .. i) end
		if chainSkip[i] then goto next end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if op == Op.CALL and inlineInfo[i] then
			emitInlineCall(i, a, b, c)
		elseif op == Op.CALL then
			emitCall(i, a, b, c)
		elseif op == Op.VARARG then
			if b == 1 then
				-- Pack the varargs into a table (`function f(...xs)`).
				m:mov(rdi, r13)
				if proto.numParams > 0 then m:add(rdi, 8 * proto.numParams) end
				m:mov(rsi, r14)
				if proto.numParams > 0 then m:sub(rsi, proto.numParams) end
				m:mov(rax, rt.vpack)
				m:call(rax)
				m:store(rbp, slot(a), rax)
			elseif b == 0 then
				-- All of the varargs; the count becomes the frame top.
				m:mov(rdi, rbp)
				m:add(rdi, slot(a))
				m:mov(rsi, r13)
				if proto.numParams > 0 then m:add(rsi, 8 * proto.numParams) end
				m:mov(rdx, r14)
				if proto.numParams > 0 then m:sub(rdx, proto.numParams) end
				m:mov(rax, rt.vararg)
				m:call(rax)
				m:add(rax, a)
				m:store(rbp, topOff, rax)
			else
				local n = b - 1
				-- The varargs are the arguments past the declared parameters.
				-- Fewer than wanted: bail; the interpreter pads with nil and
				-- raises the proper error. Values load unguarded: every use site
				-- that needs a number checks the tag itself.
				if proto.numParams > 0 then
					m:mov(r10, r14)
					m:sub(r10, proto.numParams)
					m:cmp(r10, n)
				else
					m:cmp(r14, n)
				end
				m:jl("bail")
				for j = 0, n - 1 do
					m:load(rax, r13, 8 * (proto.numParams + j))
					m:store(rbp, slot(a + j), rax)
				end
			end
		elseif op == Op.LOADK then
			if b >= 1 and b <= #consts and consts[b] then
				m:load(rax, r12, 8 * (b - 1))
			elseif b >= 1 and b <= #consts and strs[b] then
				-- A string constant: intern the text stored after the Values.
				-- Interned strings are immortal, so the result needs no guard.
				m:mov(rdi, r12)
				m:add(rdi, strOff[b])
				m:mov(rsi, #strs[b])
				m:mov(rax, rt.str)
				m:call(rax)
			else
				loadBoxed(rax, 1)   -- the VM reads out-of-range constants as nil
			end
			m:store(rbp, slot(a), rax)
		elseif op == Op.GETTAB then
			m:load(rdi, rbp, slot(b))
			m:load(rsi, rbp, slot(c))
			emitFastGetTab("gts" .. i, "gtd" .. i, slot(c))
			m:label("gts" .. i)
			m:mov(rax, rt.gettab)
			m:call(rax)
			m:label("gtd" .. i)
			m:store(rbp, slot(a), rax)
		elseif op == Op.GETFIELD then
			-- The key is a constant: load it like LOADK does (directly for
			-- live chunks, interning the text for image-compiled ones). The
			-- intern call clobbers rdi, so it runs before the table loads.
			loadKeyConst(rsi, c)
			m:load(rdi, rbp, slot(b))
			m:mov(rax, rt.gettab)
			m:call(rax)
			m:store(rbp, slot(a), rax)
		elseif op == Op.SETTAB then
			m:load(rdi, rbp, slot(a))
			m:load(rsi, rbp, slot(b))
			m:load(rdx, rbp, slot(c))
			emitFastSetTab("sts" .. i, "std" .. i, slot(b))
			m:label("sts" .. i)
			m:mov(rax, rt.settab)
			m:call(rax)
			m:label("std" .. i)
		elseif op == Op.SETFIELD then
			loadKeyConst(rsi, c)
			m:load(rdi, rbp, slot(a))
			m:load(rdx, rbp, slot(b))
			m:mov(rax, rt.settab)
			m:call(rax)
		elseif op == Op.NEWTAB then
			m:mov(rax, rt.newtab)
			m:call(rax)
			m:store(rbp, slot(a), rax)
		elseif op == Op.CONCAT then
			m:load(rdi, rbp, slot(b))
			m:load(rsi, rbp, slot(c))
			m:mov(rax, rt.concat)
			m:call(rax)
			m:store(rbp, slot(a), rax)
		elseif op == Op.LEN then
			m:load(rdi, rbp, slot(b))
			m:mov(rax, rt.len)
			m:call(rax)
			m:store(rbp, slot(a), rax)
		elseif op == Op.CLOSURE then
			-- jitRtClosure(proto, parent, &slot(0), &open): the sub-proto's
			-- Value sits in the consts blob; the captured registers are
			-- addressed off slot 0.
			m:load(rdi, r12, 8 * (b - 1))
			m:load(rsi, rbp, clsOff)
			m:mov(rdx, rbp)
			m:add(rdx, slot(0))
			m:mov(rcx, rbp)
			m:add(rcx, openOff)
			m:mov(rax, rt.closure)
			m:call(rax)
			m:store(rbp, slot(a), rax)
		elseif op == Op.GETUPV then
			-- R[a] = *cl->upvals[b - 1]->slot (offsets: vm/value.h).
			m:load(rax, rbp, clsOff)
			m:load(rax, rax, 24)            -- cl->upvals
			m:load(rax, rax, 8 * (b - 1))   -- the Upval
			m:load(rax, rax, 16)            -- u->slot
			m:load(rax, rax, 0)
			m:store(rbp, slot(a), rax)
		elseif op == Op.SETUPV then
			-- *cl->upvals[a - 1]->slot = R[b].
			m:load(r10, rbp, clsOff)
			m:load(r10, r10, 24)
			m:load(r10, r10, 8 * (a - 1))
			m:load(r10, r10, 16)
			m:load(rax, rbp, slot(b))
			m:store(r10, 0, rax)
		elseif op == Op.CLOSE then
			-- Close the open upvalues at or above slot a (only reachable when
			-- a CLOSURE op exists; otherwise the list is always empty).
			if hasClosure then
				m:mov(rdi, rbp)
				m:add(rdi, openOff)
				m:mov(rsi, rbp)
				m:add(rsi, slot(a))
				m:mov(rax, rt.close)
				m:call(rax)
			end
		elseif op == Op.SETLIST then
			-- jitRtSetlist(t, idx, &slot(b), top - b).
			m:load(rdi, rbp, slot(a))
			m:load(rsi, rbp, slot(c))
			m:mov(rdx, rbp)
			m:add(rdx, slot(b))
			m:load(rcx, rbp, topOff)
			m:sub(rcx, b)
			m:mov(rax, rt.setlist)
			m:call(rax)
		elseif op == Op.MOVE then
			m:load(rax, rbp, slot(b))
			m:store(rbp, slot(a), rax)
		elseif BINARY[op] then
			guardNum(slot(b))
			guardNum(slot(c))
			m:loadsd(xmm0, rbp, slot(b))
			m:loadsd(xmm1, rbp, slot(c))
			m[BINARY[op]](m, xmm0, xmm1)
			m:storesd(rbp, slot(a), xmm0)
		elseif op == Op.UNM then
			guardNum(slot(b))
			m:mov(r10, SIGN)
			m:load(rax, rbp, slot(b))
			m:bxor(rax, r10)
			m:store(rbp, slot(a), rax)
		elseif op == Op.IDIV or op == Op.MOD then
			-- floor(x/y), and x - floor(x/y)*y: exactly the interpreter's
			-- formulas, so the results are bit-identical.
			guardNum(slot(b))
			guardNum(slot(c))
			m:loadsd(xmm0, rbp, slot(b))
			m:loadsd(xmm1, rbp, slot(c))
			m:divsd(xmm0, xmm1)
			m:roundsd(xmm0, xmm0, 1)   -- toward -inf
			if op == Op.MOD then
				m:mulsd(xmm0, xmm1)
				m:loadsd(xmm2, rbp, slot(b))
				m:subsd(xmm2, xmm0)
				m:storesd(rbp, slot(a), xmm2)
			else
				m:storesd(rbp, slot(a), xmm0)
			end
		elseif op == Op.POW then
			-- A bare call to libm's pow (rt.pow), the same function the
			-- interpreter's ARITH macro calls: bit-identical results. The
			-- operand/result registers are the SysV f64 ones, as for the
			-- inlined foreign calls.
			guardNum(slot(b))
			guardNum(slot(c))
			m:loadsd(xmm0, rbp, slot(b))
			m:loadsd(xmm1, rbp, slot(c))
			m:mov(rax, rt.pow)
			m:call(rax)
			m:storesd(rbp, slot(a), xmm0)
		elseif BITALU[op] or BITSH[op] then
			-- The interpreter's BITOP: toInt() both operands ((int64_t)x is
			-- cvttsd2si), operate, box (double)res (cvtsi2sd). A non-number
			-- operand bails to the interpreter, whose coercion, cdata and
			-- metamethod paths then apply.
			guardNum(slot(b))
			guardNum(slot(c))
			m:loadsd(xmm0, rbp, slot(b))
			m:cvttsd2si(rax, xmm0)
			m:loadsd(xmm1, rbp, slot(c))
			m:cvttsd2si(r10, xmm1)
			if BITALU[op] then
				m[BITALU[op]](m, rax, r10)
			else
				-- The count must be in cl; the hardware masks it to 6 bits,
				-- exactly the interpreter's y & 63.
				m:mov(rcx, r10)
				m[BITSH[op]](m, rax, "cl")
			end
			m:cvtsi2sd(xmm0, rax)
			m:storesd(rbp, slot(a), xmm0)
		elseif op == Op.BNOT then
			guardNum(slot(b))
			m:loadsd(xmm0, rbp, slot(b))
			m:cvttsd2si(rax, xmm0)
			m:bnot(rax)
			m:cvtsi2sd(xmm0, rax)
			m:storesd(rbp, slot(a), xmm0)
		elseif op == Op.NOT then
			falsy(b)
			m:jbe("not" .. i)   -- falsy -> true
			loadBoxed(rax, 2)
			m:jmp("notd" .. i)
			m:label("not" .. i)
			loadBoxed(rax, 3)
			m:label("notd" .. i)
			m:store(rbp, slot(a), rax)
		elseif op == Op.EQ then
			-- Bit equality, exactly the interpreter's first check; raw-unequal
			-- numbers are unequal, anything else may have metamethods: bail.
			m:load(rax, rbp, slot(b))
			m:load(r10, rbp, slot(c))
			m:cmp(rax, r10)
			m:je("eq" .. i)
			guardNonNum(rax)
			guardNonNum(r10)
			loadBoxed(rax, 2)
			m:jmp("eqd" .. i)
			m:label("eq" .. i)
			loadBoxed(rax, 3)
			m:label("eqd" .. i)
			m:store(rbp, slot(a), rax)
		elseif op == Op.LT then
			guardNum(slot(b))
			guardNum(slot(c))
			m:loadsd(xmm0, rbp, slot(b))
			m:loadsd(xmm1, rbp, slot(c))
			m:ucomisd(xmm0, xmm1)
			m:jp("ltf" .. i)   -- NaN: the compare is false
			m:jb("lt" .. i)
			m:label("ltf" .. i)
			loadBoxed(rax, 2)
			m:jmp("ltd" .. i)
			m:label("lt" .. i)
			loadBoxed(rax, 3)
			m:label("ltd" .. i)
			m:store(rbp, slot(a), rax)
		elseif op == Op.JMP then
			m:jmp(targetLabel(i + 1 + b))
		elseif op == Op.JF then
			falsy(a)
			m:jbe(targetLabel(i + 1 + b))
		elseif op == Op.FPREP then
			-- Skip the body when the range is empty; the C ternary treats a
			-- NaN step as positive (jp before jb matches it).
			guardNum(slot(a))      -- it
			guardNum(slot(a + 1))  -- fin
			guardNum(slot(a + 2))  -- step
			m:loadsd(xmm0, rbp, slot(a))
			m:loadsd(xmm2, rbp, slot(a + 1))
			m:loadsd(xmm1, rbp, slot(a + 2))
			zero3()
			m:ucomisd(xmm1, xmm3)
			m:jp("fpp" .. i)
			m:jb("fpn" .. i)
			m:label("fpp" .. i)
			m:ucomisd(xmm0, xmm2)
			m:ja(targetLabel(i + 1 + b))   -- it > fin: empty range
			m:jmp("fpd" .. i)
			m:label("fpn" .. i)
			m:ucomisd(xmm0, xmm2)
			m:jp("fpd" .. i)            -- NaN: the compare is false, run the body
			m:jb(targetLabel(i + 1 + b))   -- it < fin: empty range
			m:label("fpd" .. i)
		elseif op == Op.FLOOP then
			-- The FPREP (the region's first op) validated and coerced the
			-- loop state, and when the body never writes it, the counter,
			-- limit and step stay numbers for the whole loop — the guards
			-- are pure per-iteration overhead.
			local stateSafe = false
			if region then
				stateSafe = true
				for j = first + 1, i - 1 do
					local w = opWrites(ops[j])
					if not w or w[a] or w[a + 1] or w[a + 2] then
						stateSafe = false
						break
					end
				end
			end
			if not stateSafe then
				guardNum(slot(a))
				guardNum(slot(a + 1))
				guardNum(slot(a + 2))
			end
			m:loadsd(xmm0, rbp, slot(a))
			m:loadsd(xmm2, rbp, slot(a + 1))
			m:loadsd(xmm1, rbp, slot(a + 2))
			m:addsd(xmm0, xmm1)
			m:storesd(rbp, slot(a), xmm0)
			zero3()
			m:ucomisd(xmm1, xmm3)
			m:jp("flp" .. i)
			m:jb("fln" .. i)
			m:label("flp" .. i)
			m:ucomisd(xmm0, xmm2)
			m:jp("fld" .. i)            -- NaN: stop looping
			m:jbe(targetLabel(i + 1 + b))  -- it <= fin: loop
			m:jmp("fld" .. i)
			m:label("fln" .. i)
			m:ucomisd(xmm0, xmm2)
			m:jae(targetLabel(i + 1 + b))  -- it >= fin: loop
			m:label("fld" .. i)
			if region and i == last then m:jmp("rexit") end
		elseif op == Op.RET then
			if b >= 1 then
				local n = b - 1
				for j = 0, n - 1 do
					m:load(rax, rbp, slot(a + j))
					m:store(rbx, 8 * j, rax)
				end
				closeAll()
				m:mov(rax, n)
				epilogue()
			else
				-- A dynamic return: n = top - a, truncated to nres like the
				-- interpreter (nres < 0 keeps everything).
				m:load(r10, rbp, topOff)
				m:sub(r10, a)
				m:load(r11, rbp, nresOff)
				m:test(r11, r11)
				m:js("rtn" .. i)
				m:cmp(r10, r11)
				m:jle("rtn" .. i)
				m:mov(r10, r11)
				m:label("rtn" .. i)
				m:bxor(r11, r11)
				m:label("rtl" .. i)
				m:cmp(r11, r10)
				m:jae("rtd" .. i)
				m:mov(rcx, r11)
				m:shl(rcx, 3)
				m:mov(rax, rbx)
				m:add(rax, rcx)                -- &ret[j]
				m:mov(rdx, rbp)
				m:sub(rdx, rcx)
				m:load(rdx, rdx, slot(a))      -- slot(a + j)
				m:store(rax, 0, rdx)
				m:inc(r11)
				m:jmp("rtl" .. i)
				m:label("rtd" .. i)
				closeAll()
				m:mov(rax, r10)
				epilogue()
			end
		end
		::next::
	end

	if region then
		-- The loop finished: write the registers back and continue in the
		-- interpreter right after the FLOOP.
		m:label("rexit")
		for r = 0, maxReg do
			m:load(rax, rbp, slot(r))
			m:store(r13, 8 * r, rax)
		end
		m:mov(rax, last + 1)
		epilogue()
		-- A guard failed: write the registers back and return the op to
		-- resume at (1-based, in rax).  The interpreter continues exactly
		-- there, so side effects the region already committed are never
		-- re-run; the failing op itself has none (guards sit on pure ops).
		m:label("bail")
		for r = 0, maxReg do
			m:load(r10, rbp, slot(r))
			m:store(r13, 8 * r, r10)
		end
		epilogue()
	else
		-- The bailout: -1 sends the call to the interpreted closure. Open
		-- upvalues close first: the frame is about to go away, and the
		-- interpreted re-run creates its own closures.
		m:label("bail")
		closeAll()
		m:mov(rax, -1)
		epilogue()
	end

	local blob = {}
	for i = 1, #consts do
		blob[i] = consts[i] or "\0\0\0\0\0\0\0\0"
	end
	-- The string constants' text after the Values, in strOff order.
	for i = 1, #consts do
		if not consts[i] and strs[i] then blob[#blob + 1] = strs[i] end
	end
	return m:bytes(), table.concat(blob)
end

-- ============================================================================
-- Executable memory and the callable struct (lj VM only)
-- ============================================================================

-- Only lj's ffi has ffi.lib; under a foreign Lua (the host toolchain) the
-- module still loads, but only the pure half above is usable.
onLj = type(ffi) == "table" and type(ffi.lib) == "function"

local JitFn, C, MAP_FAILED

-- Every value jit.compile produced (directly or through jit._hot), for
-- jit.iscompiled.
local compiledFns = {}

local function setup()
	if C then return end
	C = ffi.lib("c", {
		mmap = ffi.fn({ ffi.ptr, ffi.u64, ffi.i32, ffi.i32, ffi.i32, ffi.i64 }, ffi.ptr),
		mprotect = ffi.fn({ ffi.ptr, ffi.u64, ffi.i32 }, ffi.i32),
		munmap = ffi.fn({ ffi.ptr, ffi.u64 }, ffi.i32),
	})
	MAP_FAILED = ffi.cast(ffi.ptr, -1)
	-- The layout is a contract with the VM (see callJit in vm/interp.c);
	-- the field order must not change.
	JitFn = ffi.struct({
		{ "code", ffi.ptr },      -- machine code with the jit calling convention
		{ "fallback", ffi.ptr },  -- the interpreted closure (written by ffi.jitbind, traced by the GC)
		{ "consts", ffi.ptr },    -- the constant Values the code loads
		{ "calls", ffi.i64 },     -- how often the machine code ran (written by the VM)
		{ "bails", ffi.i64 },     -- how often it bailed out (written by the VM)
	})
end

--- Copies code and constants onto one executable page.
---@return cdata page, number size, number constsOffset
local function exec(code, consts)
	local pad = #code % 8 == 0 and 0 or 8 - #code % 8
	local coff = #code + pad
	local size = ceil((coff + #consts) / 4096) * 4096
	local flags = ffi.os == "macos" and 0x1002 or 0x22   -- MAP_PRIVATE | MAP_ANONYMOUS
	local page = C.mmap(nil, size, 3, flags, -1, 0)      -- PROT_READ | PROT_WRITE
	if page == MAP_FAILED then error("jit: mmap failed", 0) end
	ffi.copy(page, code .. string.rep("\0", pad) .. consts, coff + #consts)
	if C.mprotect(page, size, 5) ~= 0 then error("jit: mprotect failed", 0) end   -- PROT_READ | PROT_EXEC
	return page, size, coff
end

--- Compiles chunk source (or an ljbc image) to machine code and returns it
--- as a callable value. Calls run the machine code; a guard failure bails
--- out to an interpreted copy of the chunk.
---@param src string
---@return cdata
function M.compile(src)
	if not onLj then error("jit.compile only works on the lj VM", 0) end
	setup()
	if type(src) ~= "string" then error("jit.compile expects a source string or an ljbc image", 0) end
	local bc = src
	if bc:sub(1, 4) ~= "ljbc" then
		local err
		bc, err = loadbc(src, "=(jit)")
		if not bc then error(err, 0) end
	end
	local code, consts = compileProto(readChunk(bc))
	local page, size, coff = exec(code, consts)
	local fn = JitFn()
	fn.code = page
	fn.consts = page + coff
	local fallback = assert(load(bc, "=(jit)"))
	ffi.jitbind(fn, fallback)
	-- The finalizer closure keeps the page alive as long as the function
	-- and hands it back to the OS when the function dies.
	ffi.gc(fn, function() C.munmap(page, size) end)
	compiledFns[fn] = true
	return fn
end

--- The VM's hot-call trigger (see jitHot in vm/interp.c): compiles the hot
--- closure's proto and returns the callable jit struct, with the closure as
--- the interpreted fallback. Returns nil when the proto is outside the
--- supported subset — the VM then blacklists it and stays interpreted.
--- The Closure layout is in vm/value.h; the proto pointer sits at offset 16.
---@return cdata?
function M._hot(closure, fromLoop)
	if not onLj then return nil end
	local ok, fn = pcall(function()
		setup()
		local proto = reflectProto(peekPtr(ffi.addr(closure), 16))
		if M.debug then
			io.stderr:write("jit: hot fromLoop=", tostring(fromLoop), " params=", proto.numParams, " upvals=", proto.numUpvals, " ops=", #proto.ops, "\n")
			for i = 1, #proto.ops do
				local o = proto.ops[i]
				io.stderr:write("  ", i, " ", NAMES[o[1]] or o[1], " ", o[2], " ", o[3], " ", o[4], "\n")
			end
		end
		local code, consts = compileProto(proto)
		local page, size, coff = exec(code, consts)
		local f = JitFn()
		f.code = page
		f.consts = page + coff
		ffi.jitbind(f, closure)
		ffi.gc(f, function() C.munmap(page, size) end)
		compiledFns[f] = true
		return f
	end)
	if ok then return fn end
	if M.debug then io.stderr:write("jit: ", tostring(fn), "\n") end
	return nil
end

--- The VM's hot-loop trigger (see jitHotLoop in vm/interp.c): compiles the
--- numeric for-loop whose FLOOP is at floopPc (1-based) into a machine-code
--- region and returns it as a jit struct. The VM enters the region on the
--- loop's back-edge (on-stack replacement); the region runs the loop to
--- completion and hands control back to the interpreter right after the
--- loop, so ops outside the loop (calls, prints, ...) need no support.
--- Returns nil when the loop is outside the supported subset.
---@return cdata?
function M._hotloop(closure, floopPc)
	if not onLj then return nil end
	local ok, fn = pcall(function()
		setup()
		local proto = reflectProto(peekPtr(ffi.addr(closure), 16))
		local ops = proto.ops
		local hi = floopPc
		if not ops[hi] or ops[hi][1] ~= Op.FLOOP then error("jit: not a for-loop edge", 0) end
		-- The FLOOP jumps back to the body's first op; the FPREP precedes it
		-- and skips to hi + 1 when the range is empty.
		local lo = hi + ops[hi][3]
		if lo < 1 or ops[lo][1] ~= Op.FPREP or ops[lo][3] ~= hi - lo then
			error("jit: no matching FPREP for the FLOOP", 0)
		end
		if M.debug then
			io.stderr:write("jit: hotloop lo=", lo, " hi=", hi, " params=", proto.numParams, " upvals=", proto.numUpvals, " ops=", #proto.ops, "\n")
			for i = lo, hi do
				local o = proto.ops[i]
				io.stderr:write("  ", i, " ", NAMES[o[1]] or o[1], " ", o[2], " ", o[3], " ", o[4], "\n")
			end
		end
		local code, consts = compileProto(proto, { lo = lo, hi = hi })
		local page, size, coff = exec(code, consts)
		local f = JitFn()
		f.code = page
		f.consts = page + coff
		ffi.jitbind(f, closure)
		ffi.gc(f, function() C.munmap(page, size) end)
		compiledFns[f] = true
		return f
	end)
	if ok then return fn end
	if M.debug then io.stderr:write("jit: ", tostring(fn), "\n") end
	return nil
end

--- True when jit.compile produced this value, or — for a closure — when its
--- proto's hot trigger compiled it (the proto's jit/region slots at offsets
--- 80/88, see vm/value.h, then hold the jit struct cdata instead of
--- NIL/FALSE).
---@return boolean
function M.iscompiled(fn)
	if compiledFns[fn] ~= nil then return true end
	if not onLj or type(fn) ~= "function" then return false end
	local base = ffi.addr(fn)
	if peek4(base, 0) % 256 ~= 2 then return false end   -- O_CLO
	-- The closure's proto pointer sits at offset 16 (vm/value.h); an object
	-- Value is SIGN|QNAN|ptr48, so its top byte is 0xFF (NIL and FALSE are
	-- QNAN|1 / QNAN|2 with a 0x7F top byte).
	ptrTypes()
	local proto = peekPtr(base, 16)
	local v = ffi.cast(u8p, proto)
	return v[80 + 7] == 0xFF or v[88 + 7] == 0xFF
end

-- jit.on()/jit.off(): the VM publishes the natives on the `jit` global
-- before this module loads (see openLibs); the bundle then replaces the
-- global with this module, so capture them here. Off turns off both the hot
-- counters and dispatch into already-compiled machine code, for
-- before/after benchmark comparisons.
local nativeOn, nativeOff
do
	local g = type(jit) == "table" and jit or nil
	if g and g.version == nil then   -- not LuaJIT's own jit table (host toolchain)
		nativeOn, nativeOff, nativeRt = g.on, g.off, g.rt
	end
end

--- Turns the JIT on (the default; LJ_NOJIT starts it off).
function M.on() if onLj and nativeOn then nativeOn() end end

--- Turns the JIT off: no hot compilation, and compiled functions run their
--- interpreted fallback.
function M.off(fn) if onLj and nativeOff then nativeOff(fn) end end

--- The compilation counter (stage 3): returns a wrapper that interprets the
--- chunk for the first n calls and then compiles it to machine code, so a
--- hot function starts paying its compile cost only once it is known hot.
--- A chunk that fails to compile stays interpreted.
---@param src string  chunk source or an ljbc image
---@param n? number   calls before compiling (default 16)
---@return function
function M.watch(src, n)
	if not onLj then error("jit.watch only works on the lj VM", 0) end
	local budget = n or 16
	local compiled, failed
	local fallback = assert(load(src, "=(jit.watch)"))
	return function(...)
		if compiled then return compiled(...) end
		if not failed then
			budget = budget - 1
			if budget < 0 then
				failed = true   -- one compile attempt; failure blacklists
				local ok, f = pcall(M.compile, src)
				if ok then compiled = f return compiled(...) end
			end
		end
		return fallback(...)
	end
end

-- Exposed for the tests running on the host toolchain.
M._decode = readChunk
M._compileProto = compileProto

return M
