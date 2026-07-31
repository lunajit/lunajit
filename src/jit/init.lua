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
-- VARARG with a fixed count, all of the arithmetic (ADD/SUB/MUL/DIV/IDIV/
-- MOD/POW) and bitwise (BAND/BOR/BXOR/BNOT/SHL/SHR/SAR) ops, UNM, NOT, EQ,
-- LT, JMP, JF, FPREP/FLOOP (numeric for), RET with a fixed count, CALL of
-- a bound foreign function whose arguments and result are all f64 (the
-- stdlib's math library is exactly that, so `math.floor(x)` becomes a bare
-- call to libc; POW likewise becomes a bare call to libm's pow, whose
-- address the jit.rt native publishes), and — on the lj VM only —
-- GETTAB/SETTAB/NEWTAB/CONCAT/LEN, which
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

-- Mirrors src/compiler/opcode.lua. Keep in the same order.
local Op = {
	MOVE = 0, LOADK = 1, GETTAB = 2, SETTAB = 3, NEWTAB = 4, LEN = 5,
	NOT = 6, UNM = 7, BNOT = 8,
	ADD = 9, SUB = 10, MUL = 11, DIV = 12, IDIV = 13, MOD = 14, POW = 15,
	BAND = 16, BOR = 17, BXOR = 18, SHL = 19, SHR = 20, SAR = 21,
	CONCAT = 22, EQ = 23, LT = 24, JMP = 25, JF = 26, CALL = 27, RET = 28,
	CLOSURE = 29, GETUPV = 30, SETUPV = 31, CLOSE = 32, VARARG = 33, SETLIST = 34,
	FPREP = 35, FLOOP = 36,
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
	[Op.MOVE] = true, [Op.LOADK] = true, [Op.GETTAB] = true, [Op.NEWTAB] = true,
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

--- 4 bytes at base+off as a number.
local function peek4(base, off)
	ptrTypes()
	return ffi.cast(u32p, base + off)[0]
end

--- The pointer (48-bit) at base+off as a number.
local function peekPtr(base, off)
	ptrTypes()
	local p = ffi.cast(u32p, base + off)
	return p[0] + p[1] * 2 ^ 32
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

--- If fn is a bound foreign function with an all-f64 signature, returns its
--- code address and arity. Anything else: nil. The FFun layout is in
--- vm/value.h; the F_* type codes are in vm/ffi.h (f64 is 6).
---@return number? addr, number? nargs
local function ffunTarget(fn)
	if type(fn) ~= "function" then return nil end
	local base = tonumber(ffi.addr(fn))
	if peek4(base, 0) % 256 ~= 5 then return nil end   -- not O_FFN
	local sig = peek4(base, 16)
	local ret, na = sig % 256, math.floor(sig / 65536) % 65536
	if ret ~= 6 or na > 8 then return nil end
	local args = ffi.cast(u32p, base + 32)   -- sig[1..na], 4 arg types per word
	for i = 0, na - 1, 4 do
		local v = args[i / 4]
		for j = 0, math.min(4, na - i) - 1 do
			if math.floor(v / 256 ^ j) % 256 ~= 6 then return nil end
		end
	end
	return peekPtr(base, 24), na
end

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
	if j < 4 then return nil end
	local g2, k2, g1, k1 = ops[j], ops[j - 1], ops[j - 2], ops[j - 3]
	if not (g2[1] == Op.GETTAB and g2[2] == a and g2[3] == a + 1 and g2[4] == a + 2) then return nil end
	if not (k2[1] == Op.LOADK and k2[2] == a + 2 and strs[k2[3]]) then return nil end
	if not (g1[1] == Op.GETTAB and g1[2] == a + 1 and g1[3] == 0 and g1[4] == a + 2) then return nil end
	if not (k1[1] == Op.LOADK and k1[2] == a + 2 and strs[k1[3]]) then return nil end
	return { lib = strs[k1[3]], name = strs[k2[3]], first = j - 3, last = j }
end

--- Reads a live Proto into the same decoded shape readChunk produces for an
--- ljbc image. The Proto layout is in vm/value.h.
---@param base number  the Proto's address
---@return lj.jit.Proto
local function reflectProto(base)
	local heads = peek4(base, 16)   -- numParams, hasVararg, numRegs, pad
	local counts = peek4(base, 20)  -- numUpvals | numConsts << 16
	local nconsts = math.floor(counts / 65536)
	local nops = peek4(base, 24) % 65536
	-- The constant Values as raw bytes; consts[0] (nil) sits at offset 1.
	ptrTypes()
	local caddr = peekPtr(base, 40)
	local raw = ffi.cast(u8p, caddr)
	local consts, strs = {}, {}
	for i = 1, nconsts do
		local o = i * 8   -- byte offset of consts[i] in the buffer
		if raw[o + 6] ~= 0xFC or raw[o + 7] ~= 0x7F then
			consts[i] = peekStr(caddr + o, 8)   -- a number: the bytes are the Value
		else
			local lo = raw[o]
			if lo == 1 or lo == 2 or lo == 3 then
				consts[i] = lo == 1 and NIL_BYTES or lo == 2 and FALSE_BYTES or TRUE_BYTES
			else
				-- An object (SIGN|QNAN|ptr48): strings are usable, as text for
				-- the call-chain tracer.
				local addr = 0
				for j = 5, 0, -1 do addr = addr * 256 + raw[o + j] end
				if peek4(addr, 0) % 256 == 0 then   -- O_STR
					strs[i] = peekStr(peekPtr(addr, 24), peek4(addr, 16))
				end
				consts[i] = false
			end
		end
	end
	return {
		numParams = heads % 256, hasVararg = math.floor(heads / 256) % 256 ~= 0,
		numUpvals = counts % 65536, consts = consts, strs = strs,
		ops = decodeOps(peekStr(peekPtr(base, 48), nops * 4), 1, nops),
	}
end

-- ============================================================================
-- Code generation
--
-- The generated function uses the VM's jit calling convention:
--
--   rdi = argument Values, esi = nargs, rdx = result Value slot,
--   rcx = the constant Values (8 bytes each, indexed like LOADK).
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
		gettab = tonumber(t.gettab), settab = tonumber(t.settab),
		newtab = tonumber(t.newtab), concat = tonumber(t.concat),
		len = tonumber(t.len), pow = tonumber(t.pow),
		globals = tonumber(t.globals), str = tonumber(t.str),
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
	if proto.numUpvals > 0 then error("jit: upvalues are not supported", 0) end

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
	-- the call; chainSkip[pc] marks the chain ops that drop out.
	local canFFI = type(ffi) == "table" and type(ffi.addr) == "function"
	local inlineInfo, chainSkip = {}, {}
	if canFFI then
		for i = first, last do
			if ops[i][1] == Op.CALL then
				local t = traceCall(ops, strs, i)
				if t then
					-- The chain ops are validated and emitted as part of the CALL.
					for p = t.first, t.last do chainSkip[p] = true end
					local lib = resolveGlobal(t.lib)
					local fn = type(lib) == "table" and lib[t.name] or nil
					local addr, na
					if fn then addr, na = ffunTarget(fn) end
					if addr and na == ops[i][3] - 1 then
						inlineInfo[i] = { addr = addr, nargs = na, store = ops[i][4] ~= 1 }
					end
				end
			end
		end
	end

	-- Validate every op, find the frame's register usage, and collect the
	-- jump targets: a jump at pc i lands on i + 1 + offset. An inlined call
	-- with "all results" wanted sets the stack top to one value; a dynamic
	-- RET may use that known top.
	local maxReg = 0
	local function touch(r) if r > maxReg then maxReg = r end end
	-- The prologue writes the parameters into slots 1..numParams.
	if not region then for p = 1, proto.numParams do touch(p) end end
	local targets = {}
	local retN = {}
	local dynTop = nil
	for i = first, last do
		if chainSkip[i] then goto continue end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if op == Op.CALL then
			if not inlineInfo[i] then
				error("jit: unsupported op CALL (not an inlinable foreign function)", 0)
			end
			touch(a)
			for r = a + 1, a + b - 1 do touch(r) end
			dynTop = c == 0 and a + 1 or nil
		elseif RT_OPS[op] then
			if not rt then error("jit: unsupported op " .. NAMES[op], 0) end
			-- A runtime call may write a table or run a metamethod, so a bail
			-- that re-runs the region would duplicate the side effect. Only
			-- whole-chunk compilation allows them (its bail restarts the call).
			if region then error("jit: " .. NAMES[op] .. " inside a hot loop is not supported", 0) end
			usesRt = true
			touch(a)
			if op ~= Op.NEWTAB then touch(b) end          -- LEN reads only b
			if op ~= Op.NEWTAB and op ~= Op.LEN then touch(c) end
		elseif not SUPPORTED[op] then
			error("jit: unsupported op " .. (NAMES[op] or tostring(op)), 0)
		elseif op == Op.VARARG then
			if region or b < 2 then error("jit: dynamic varargs are not supported", 0) end
			for r = a, a + b - 2 do touch(r) end
		elseif op == Op.RET then
			if region then error("jit: returns inside a hot loop are not supported", 0) end
			if b == 0 then
				if not dynTop then error("jit: dynamic returns are not supported", 0) end
				retN[i] = dynTop - a
				for r = a, dynTop - 1 do touch(r) end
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

	local m = asm.new()
	local raw = (maxReg + 1) * 8
	local frame = math.ceil((SAVED + raw + 8) / 16) * 16 - 8   -- ≡ 8 (mod 16)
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
	local function guardNum(off)
		m:load(rax, rbp, off)
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		m:je("bail")
	end

	-- reg = the boxed nil / boolean Value (QNAN|1, QNAN|2, QNAN|3).
	local function loadBoxed(reg, low) m:mov(reg, r15) m:add(reg, low) end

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

	for i = first, last do
		if targets[i] and (not region or i <= last) then m:label("pc" .. i) end
		if chainSkip[i] then goto next end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if op == Op.CALL and inlineInfo[i] then
			local info = inlineInfo[i]
			for j = 0, info.nargs - 1 do guardNum(slot(a + 1 + j)) end
			for j = 0, info.nargs - 1 do m:loadsd(XMM[j], rbp, slot(a + 1 + j)) end
			m:mov(rax, info.addr)
			m:call(rax)
			if info.store then m:storesd(rbp, slot(a), xmm0) end
		elseif op == Op.VARARG then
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
			m:mov(rax, rt.gettab)
			m:call(rax)
			m:store(rbp, slot(a), rax)
		elseif op == Op.SETTAB then
			m:load(rdi, rbp, slot(a))
			m:load(rsi, rbp, slot(b))
			m:load(rdx, rbp, slot(c))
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
			m:mov(r11, rax)
			m:band(r11, r15)
			m:cmp(r11, r15)
			m:je("bail")
			m:mov(r11, r10)
			m:band(r11, r15)
			m:cmp(r11, r15)
			m:je("bail")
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
			guardNum(slot(a))
			guardNum(slot(a + 1))
			guardNum(slot(a + 2))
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
			local n = b >= 1 and b - 1 or retN[i]
			for j = 0, n - 1 do
				m:load(rax, rbp, slot(a + j))
				m:store(rbx, 8 * j, rax)
			end
			m:mov(rax, n)
			epilogue()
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
		-- A guard failed: return 0 without touching the registers; the
		-- interpreter re-runs the loop from the FPREP.
		m:label("bail")
		m:bxor(rax, rax)
		epilogue()
	else
		-- The bailout: -1 sends the call to the interpreted closure.
		m:label("bail")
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
	local size = math.ceil((coff + #consts) / 4096) * 4096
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
		local proto = reflectProto(peekPtr(tonumber(ffi.addr(closure)), 16))
		-- Keep ordinary call-hot compilation to the original parameterless
		-- subset. This prevents the compiler/JIT implementation's own
		-- parameterized helpers from becoming hot while compiling a program.
		-- A rejected loop region explicitly opts into whole-function parameter
		-- lowering, which is required for user functions such as sum(t).
		if not fromLoop and proto.numParams > 0 then
			error("jit: only chunks without parameters are supported", 0)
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
		local proto = reflectProto(peekPtr(tonumber(ffi.addr(closure)), 16))
		local ops = proto.ops
		local hi = floopPc
		if not ops[hi] or ops[hi][1] ~= Op.FLOOP then error("jit: not a for-loop edge", 0) end
		-- The FLOOP jumps back to the body's first op; the FPREP precedes it
		-- and skips to hi + 1 when the range is empty.
		local lo = hi + ops[hi][3]
		if lo < 1 or ops[lo][1] ~= Op.FPREP or ops[lo][3] ~= hi - lo then
			error("jit: no matching FPREP for the FLOOP", 0)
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

--- True when jit.compile produced this value, or — for a closure — when the
--- VM's hot trigger compiled it (the closure's jit slot at offset 32, see
--- vm/value.h, then holds the jit struct cdata instead of NIL/FALSE).
---@return boolean
function M.iscompiled(fn)
	if compiledFns[fn] ~= nil then return true end
	if not onLj or type(fn) ~= "function" then return false end
	local base = tonumber(ffi.addr(fn))
	if peek4(base, 0) % 256 ~= 2 then return false end   -- O_CLO
	-- An object Value is SIGN|QNAN|ptr48: the top byte is 0xFF; NIL and
	-- FALSE are QNAN|1 / QNAN|2 with a 0x7F top byte. The jit slot is at
	-- offset 32, the hot-loop region slot at 48 (see vm/value.h).
	ptrTypes()
	local v = ffi.cast(u8p, base)
	return v[32 + 7] == 0xFF or v[48 + 7] == 0xFF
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
function M.off() if onLj and nativeOff then nativeOff() end end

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
