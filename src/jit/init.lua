-- jit — the method JIT: compiles a chunk's bytecode straight to x86-64
-- machine code (stage 2 of docs/jit.md: leaf arithmetic on numbers).
--
-- jit.compile(src) takes chunk source (or an ljbc image) and returns a
-- callable struct cdata. The VM's call() recognizes the struct type (the
-- first ffi.jitbind registers it) and runs the machine code directly; when
-- the code bails out (a non-number argument) the call falls back to the
-- interpreted closure.
--
-- Supported subset: MOVE, LOADK of number constants, VARARG with a fixed
-- count, ADD/SUB/MUL/DIV, UNM, RET with a fixed count. Anything else is a
-- compile error ("jit: unsupported op ...") until later stages land.
--
-- The pure half (ljbc decoding and code generation) has no dependencies
-- beyond the assembler and also runs on the host toolchain, which is how
-- the unit tests execute generated code. jit.compile itself needs the lj
-- ffi and therefore only works on the lj VM.

local asm = require("lj.asm")

local M = {}

-- Mirrors src/compiler/opcode.lua. Keep in the same order.
local Op = {
	MOVE = 0, LOADK = 1, GETTAB = 2, SETTAB = 3, NEWTAB = 4, LEN = 5,
	NOT = 6, UNM = 7, BNOT = 8,
	ADD = 9, SUB = 10, MUL = 11, DIV = 12, IDIV = 13, MOD = 14, POW = 15,
	BAND = 16, BOR = 17, BXOR = 18, SHL = 19, SHR = 20, SAR = 21,
	CONCAT = 22, EQ = 23, LT = 24, JMP = 25, JF = 26, CALL = 27, RET = 28,
	CLOSURE = 29, GETUPV = 30, SETUPV = 31, CLOSE = 32, VARARG = 33, SETLIST = 34,
}

local NAMES = {}
for name, code in pairs(Op) do NAMES[code] = name end

-- Ops with a 16-bit b operand, for decoding.
local WIDE = { [Op.LOADK] = true, [Op.JMP] = true, [Op.JF] = true, [Op.CLOSURE] = true }

-- ============================================================================
-- ljbc decoding
--
-- A decoded proto keeps every number constant as its raw 8 bytes: a number's
-- Value bits are the double itself, so the bytes go into the consts buffer
-- verbatim. Non-number constants are false.
-- ============================================================================

---@class lj.jit.Proto
---@field numParams number
---@field hasVararg boolean
---@field numUpvals number
---@field consts (string|false)[]
---@field ops lj.Instruction[]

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
		local consts = {}
		for i = 1, nconsts do
			local tag = u8()
			if tag == 3 then          -- f64
				consts[i] = img:sub(p, p + 7)
				p = p + 8
			elseif tag == 4 then      -- string
				local len = u16()
				p = p + len
				consts[i] = false
			elseif tag == 5 then      -- nested proto: skip; CLOSURE is unsupported anyway
				readProto()
				consts[i] = false
			else                      -- 0 nil, 1 false, 2 true
				consts[i] = false
			end
		end
		local ops = {}
		for i = 1, nops do
			local op, a, b, c = img:byte(p, p + 3)
			p = p + 4
			if WIDE[op] then ops[i] = { op, a, b + c * 256, 0 }
			else ops[i] = { op, a, b, c } end
		end
		return {
			numParams = numParams, hasVararg = hasVararg, numUpvals = nupv,
			consts = consts, ops = ops,
		}
	end
	return readProto()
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
-- interpreter. Every VM register gets a stack slot at [rbp - 8*(r+1)] that
-- holds its raw Value. All values in a supported chunk are numbers — the
-- arguments are tag-checked, constants are numbers, arithmetic produces
-- numbers — so slots load straight into xmm registers.
-- ============================================================================

local rax, rcx, rdx, rsi, rdi, rsp, rbp, r10, r11 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rsp, asm.rbp, asm.r10, asm.r11
-- SSE instructions use the same register numbers: xmm0 is rax, xmm1 is rcx.
local xmm0, xmm1 = asm.rax, asm.rcx

local QNAN = 0x7FFC * 2 ^ 48   -- the NaN-box tag: (v & QNAN) == QNAN means "not a number"
local SIGN = 2 ^ 63            -- the sign bit, flipped by UNM

local SUPPORTED = {
	[Op.MOVE] = true, [Op.LOADK] = true,
	[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
	[Op.UNM] = true, [Op.VARARG] = true, [Op.RET] = true,
}

local BINARY = { [Op.ADD] = "addsd", [Op.SUB] = "subsd", [Op.MUL] = "mulsd", [Op.DIV] = "divsd" }

local function slot(r) return -8 * (r + 1) end

--- Compiles a decoded proto to machine code. Returns the code as a string
--- and the constant Values as one 8-bytes-each blob.
---@param proto lj.jit.Proto
---@return string code
---@return string consts
local function compileProto(proto)
	if proto.numParams > 0 then error("jit: only chunks without parameters are supported", 0) end
	if proto.numUpvals > 0 then error("jit: upvalues are not supported", 0) end

	-- Validate every op and find the frame's register usage.
	local maxReg = 0
	local function touch(r) if r > maxReg then maxReg = r end end
	for i = 1, #proto.ops do
		local ins = proto.ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if not SUPPORTED[op] then error("jit: unsupported op " .. (NAMES[op] or tostring(op)), 0) end
		if op == Op.VARARG then
			if b < 2 then error("jit: dynamic varargs are not supported", 0) end
			for r = a, a + b - 2 do touch(r) end
		elseif op == Op.RET then
			if b == 0 then error("jit: dynamic returns are not supported", 0) end
			for r = a, a + b - 2 do touch(r) end
		elseif op == Op.LOADK then
			if b < 1 or not proto.consts[b] then error("jit: non-number constants are not supported", 0) end
			touch(a)
		else
			touch(a) touch(b)
			if BINARY[op] then touch(c) end
		end
	end

	local m = asm.new()
	local frame = math.floor(((maxReg + 1) * 8 + 15) / 16) * 16
	m:push(rbp)
	m:mov(rbp, rsp)
	if frame > 0 then m:sub(rsp, frame) end

	for i = 1, #proto.ops do
		local ins = proto.ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if op == Op.VARARG then
			local n = b - 1
			-- Fewer arguments than wanted: bail; the interpreter pads with
			-- nil and raises the proper error.
			m:cmp(rsi, n)
			m:jl("bail")
			m:mov(r11, QNAN)
			for j = 0, n - 1 do
				m:load(rax, rdi, 8 * j)
				m:mov(r10, rax)
				m:band(r10, r11)
				m:cmp(r10, r11)
				m:je("bail")   -- not a number: bail out
				m:store(rbp, slot(a + j), rax)
			end
		elseif op == Op.LOADK then
			m:load(rax, rcx, 8 * (b - 1))
			m:store(rbp, slot(a), rax)
		elseif op == Op.MOVE then
			m:load(rax, rbp, slot(b))
			m:store(rbp, slot(a), rax)
		elseif BINARY[op] then
			m:loadsd(xmm0, rbp, slot(b))
			m:loadsd(xmm1, rbp, slot(c))
			m[BINARY[op]](m, xmm0, xmm1)
			m:storesd(rbp, slot(a), xmm0)
		elseif op == Op.UNM then
			m:mov(r10, SIGN)
			m:load(rax, rbp, slot(b))
			m:bxor(rax, r10)
			m:store(rbp, slot(a), rax)
		elseif op == Op.RET then
			for j = 0, b - 2 do
				m:load(rax, rbp, slot(a + j))
				m:store(rdx, 8 * j, rax)
			end
			m:mov(rax, b - 1)
			m:mov(rsp, rbp)
			m:pop(rbp)
			m:ret()
		end
	end

	-- The bailout: -1 sends the call to the interpreted closure.
	m:label("bail")
	m:mov(rax, -1)
	m:mov(rsp, rbp)
	m:pop(rbp)
	m:ret()

	local blob = {}
	for i = 1, #proto.consts do
		blob[i] = proto.consts[i] or "\0\0\0\0\0\0\0\0"
	end
	return m:bytes(), table.concat(blob)
end

-- ============================================================================
-- Executable memory and the callable struct (lj VM only)
-- ============================================================================

-- Only lj's ffi has ffi.lib; under a foreign Lua (the host toolchain) the
-- module still loads, but only the pure half above is usable.
local onLj = type(ffi) == "table" and type(ffi.lib) == "function"

local JitFn, C, MAP_FAILED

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
--- as a callable value. Calls run the machine code; a non-number argument
--- bails out to an interpreted copy of the chunk.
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
	return fn
end

-- Exposed for the tests running on the host toolchain.
M._decode = readChunk
M._compileProto = compileProto

return M
