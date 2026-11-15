-- A small x86-64 (SysV) assembler for the method JIT: one code buffer per
-- function, table-driven encoders, labels and forward references.  It is plain
-- Lua over a table of bytes, so it runs inside lj and on the LuaJIT host;
-- `buf:bytes()` returns the string `vm.mcode` copies into executable memory.
--
-- Registers are x64.rax .. x64.r15 (kind "gpr") and x64.xmm0 .. x64.xmm15
-- (kind "xmm"); GPR instructions are 64-bit.  Memory operands come from
-- x64.mem(base, disp) or x64.mem(base, index, scale, disp); a nil base is an
-- absolute disp32.  Immediates are a Lua number when exact (mov uses C7 /0 for
-- an imm32 and movabs otherwise), a 0x hex string, or x64.imm64(hi, lo) with
-- 32-bit halves, because a double cannot represent every 64-bit integer.
--
-- Labels are objects from newLabel(); bind(label) marks the offset and
-- labelPos returns it (the JIT records OSR entry offsets).  jmp/call/jcc take
-- labels and patch forward references in bytes(); an optional `short` selects
-- rel8.  The keyword-named bitwise ops are `band` and `bor` (as in the old
-- assembler), beside bxor/add/sub/cmp/test.
local M = {}
local mt = { __index = M }
local GPR = {
	"rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
	"r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15",
}
for i, name in ipairs(GPR) do M[name] = { kind = "gpr", n = i - 1, name = name } end
for i = 0, 15 do M["xmm" .. i] = { kind = "xmm", n = i, name = "xmm" .. i } end
local MIN32, MAX32, MAXU32 = -2147483648, 2147483647, 4294967295
local TWO32, MAX_SAFE = 4294967296, 9007199254740992
local SCALE = { [1] = 0, [2] = 1, [4] = 2, [8] = 3 }
local CHAR = {}
for i = 0, 255 do CHAR[i] = string.char(i) end
local function fail(message) error("x64: " .. message, 3) end
local function describe(x)
	if type(x) ~= "table" then
		return type(x) == "string" and string.format("%q", x) or tostring(x)
	end
	return x.name or x.kind or "table"
end
local function isGpr(x) return type(x) == "table" and x.kind == "gpr" end
local function isXmm(x) return type(x) == "table" and x.kind == "xmm" end
local function isMem(x) return type(x) == "table" and x.kind == "mem" end
local function isLabel(x) return type(x) == "table" and x.kind == "label" end
local function isInteger(x) return type(x) == "number" and x == math.floor(x) end
local function gprNum(x)
	if isGpr(x) then return x.n end
	fail("expected a GPR, got " .. describe(x))
end
local function xmmNum(x)
	if isXmm(x) then return x.n end
	fail("expected an XMM register, got " .. describe(x))
end
local function imm32(x)
	if isInteger(x) and x >= MIN32 and x <= MAX32 then return x end
	fail("expected a signed imm32, got " .. describe(x))
end
local function checkDisp(x)
	if isInteger(x) and x >= MIN32 and x <= MAX32 then return x end
	fail("displacement must fit a signed disp32, got " .. describe(x))
end
local function u8(a, v)
	a.len = a.len + 1
	a.data[a.len] = v % 256
end
-- Little-endian n bytes; Lua's % is non-negative, so negatives produce their
-- two's-complement bytes and large values split exactly.
local function un(a, v, n)
	local i = a.len + 1
	for k = 0, n - 1 do
		local lo = v % 256
		a.data[i + k] = lo
		v = (v - lo) / 256
	end
	a.len = i + n - 1
end
local function modrmReg(a, reg, rm) u8(a, 192 + (reg % 8) * 8 + rm % 8) end
local function modrmExt(a, ext, rm) u8(a, 192 + ext * 8 + rm % 8) end
-- A [base + index*scale + disp] operand; without an index the second argument
-- is the displacement, and a nil base means absolute disp32.
function M.mem(base, index, scale, disp)
	if base ~= nil and not isGpr(base) then
		fail("memory base must be a GPR, got " .. describe(base))
	end
	if type(index) == "table" then
		if not isGpr(index) then fail("memory index must be a GPR, got " .. describe(index)) end
		if index.n % 8 == 4 then fail("rsp/r12 cannot be an index register") end
		if scale ~= nil and not SCALE[scale] then fail("index scale must be 1, 2, 4 or 8") end
		disp = checkDisp(disp or 0)
		return { kind = "mem", base = base, index = index, scale = scale or 1, disp = disp }
	end
	return { kind = "mem", base = base, disp = checkDisp(index or 0) }
end
-- ModRM (+ SIB + displacement) with `reg` in the register field.
local function memModrm(a, reg, m)
	local b = m.base and m.base.n or nil
	local i = m.index and m.index.n or nil
	local sib = i ~= nil or b == nil or b % 8 == 4
	local rm = sib and 4 or b % 8
	local disp = m.disp
	local mod
	if b == nil then mod = 0
	elseif disp == 0 and b % 8 ~= 5 then mod = 0
	elseif disp >= -128 and disp <= 127 then mod = 1
	else mod = 2 end
	u8(a, mod * 64 + (reg % 8) * 8 + rm)
	if sib then
		u8(a, (i and SCALE[m.scale] * 64 or 0) + (i and (i % 8) * 8 or 32) + (b and b % 8 or 5))
	end
	if mod == 1 then un(a, disp, 1)
	elseif mod == 2 or b == nil then un(a, disp, 4) end
end
-- REX: W, R (reg field), X (SIB index), B (rm/base).  `force` emits 0x40 with
-- no bits set, which the spl/bpl/sil/dil byte forms need.
local function rex(a, w, r, b, x, force)
	local v = 0x40
	if w then v = v + 8 end
	if r and r >= 8 then v = v + 4 end
	if x and x >= 8 then v = v + 2 end
	if b and b >= 8 then v = v + 1 end
	if v ~= 0x40 or force then u8(a, v) end
end
local function rexMem(a, w, reg, m)
	rex(a, w, reg, m.base and m.base.n or nil, m.index and m.index.n or nil)
end
-- A register/memory r/m operand with `reg` in the register field; op1-op3 are
-- opcode bytes.  `force` asks for a REX byte on a byte-register source.
local function rmOp(a, w, reg, src, op1, op2, op3, force)
	local n = (isGpr(src) or isXmm(src)) and src.n or nil
	if not n and not isMem(src) then
		fail("expected a register or memory operand, got " .. describe(src))
	end
	if n then rex(a, w, reg, n, nil, force and n >= 4 and n <= 7)
	else rexMem(a, w, reg, src) end
	u8(a, op1)
	if op2 then u8(a, op2) end
	if op3 then u8(a, op3) end
	if n then modrmReg(a, reg, n) else memModrm(a, reg, src) end
end
-- The same with an extension opcode (/0../7) and the operand in the r/m field.
local function extOp(a, w, ext, dst, op1, op2, force)
	local n = isGpr(dst) and dst.n or nil
	if not n and not isMem(dst) then
		fail("expected a register or memory operand, got " .. describe(dst))
	end
	if n then rex(a, w, nil, n, nil, force and n >= 4 and n <= 7)
	else rexMem(a, w, nil, dst) end
	u8(a, op1)
	if op2 then u8(a, op2) end
	if n then modrmExt(a, ext, n) else memModrm(a, ext, dst) end
end
function M.pos(a) return a.len end
function M.new()
	return setmetatable({ data = {}, len = 0, fixups = {} }, mt)
end
local labelCount = 0
--- A jump target; `name` is only for error messages.  Usable as
--- x64.newLabel(name) or buf:newLabel(name).
function M.newLabel(a, name)
	if type(a) == "string" then a, name = nil, a end
	labelCount = labelCount + 1
	return { kind = "label", name = name or ("L" .. labelCount) }
end
--- Marks the current offset with `label` and returns it.
function M.bind(a, label)
	if not isLabel(label) then fail("bind expects a label, got " .. describe(label)) end
	if label.pos then fail("label '" .. label.name .. "' bound twice") end
	label.pos = a.len
	return a.len
end
--- The offset `label` was bound to.
function M.labelPos(a, label)
	if not isLabel(label) then fail("labelPos expects a label, got " .. describe(label)) end
	if label.pos == nil then fail("label '" .. label.name .. "' is not bound") end
	return label.pos
end
local function rel(a, label, size)
	if not isLabel(label) then fail("expected a label, got " .. describe(label)) end
	a.fixups[#a.fixups + 1] = { at = a.len, label = label, size = size }
	un(a, 0, size)
end
local function resolve(a)
	for _, fixup in ipairs(a.fixups) do
		local pos = fixup.label.pos
		if pos == nil then fail("undefined label '" .. fixup.label.name .. "'") end
		local delta = pos - (fixup.at + fixup.size)
		if fixup.size == 1 and (delta < -128 or delta > 127) then
			fail("short jump to '" .. fixup.label.name .. "' is out of range")
		end
		for k = 0, fixup.size - 1 do
			local lo = delta % 256
			a.data[fixup.at + 1 + k] = lo
			delta = (delta - lo) / 256
		end
	end
	a.fixups = {}
end
--- Patches label fixups and returns the code as a Lua string.
function M.bytes(a)
	resolve(a)
	local chars = {}
	for i = 1, a.len do chars[i] = CHAR[a.data[i]] end
	return table.concat(chars)
end
--- The code as spaced hex, for tests and debugging.
function M.hex(a)
	local hex = M.bytes(a):gsub(".", function(c) return string.format("%02x ", c:byte()) end)
	return (hex:gsub(" $", ""))
end
--- An exact 64-bit immediate from two 32-bit halves (hi first).
function M.imm64(hi, lo)
	if not isInteger(hi) or not isInteger(lo) or hi < MIN32 or hi > MAXU32
		or lo < MIN32 or lo > MAXU32 then
		fail("imm64 halves must be 32-bit integers")
	end
	return { kind = "imm64", hi = hi, lo = lo }
end
local function imm64Parts(x)
	if type(x) == "string" then
		local hex = x:match("^0[xX](%x+)$")
		if not hex or #hex > 16 then fail("imm64 string must be 0x and at most 16 hex digits") end
		hex = string.rep("0", 16 - #hex) .. hex
		return tonumber(hex:sub(1, 8), 16), tonumber(hex:sub(9, 16), 16)
	end
	if type(x) == "table" and x.kind == "imm64" then return x.hi, x.lo end
	if isInteger(x) and x >= -MAX_SAFE and x <= MAX_SAFE then
		local lo = x % TWO32
		return (x - lo) / TWO32, lo
	end
	fail("expected an integer, 0x string or x64.imm64(hi, lo), got " .. describe(x))
end
--- mov r64, imm64 through B8+r, for values an imm32 cannot hold.
function M.movabs(a, dst, imm)
	local n = gprNum(dst)
	local hi, lo = imm64Parts(imm)
	rex(a, true, nil, n)
	u8(a, 0xB8 + n % 8)
	un(a, lo, 4)
	un(a, hi, 4)
end
-- One emitter for r,r / r,[m] / [m],r / r,imm32 / [m],imm32: rr is the opcode
-- with the register in ModRM.reg and the destination in r/m, rm the reverse.
local function gprOp(a, spec, dst, src)
	if not isGpr(dst) and not isMem(dst) then
		fail("expected a register or memory destination, got " .. describe(dst))
	end
	if isGpr(src) then
		local r = src.n
		if isGpr(dst) then rex(a, spec.w, r, dst.n) else rexMem(a, spec.w, r, dst) end
		u8(a, spec.rr)
		if isGpr(dst) then modrmReg(a, r, dst.n) else memModrm(a, r, dst) end
	elseif isMem(src) then
		local d = gprNum(dst)
		rexMem(a, spec.w, d, src)
		u8(a, spec.rm)
		memModrm(a, d, src)
	else
		if isGpr(dst) then
			rex(a, spec.w, nil, dst.n)
			u8(a, spec.imm)
			modrmExt(a, spec.ext, dst.n)
		elseif isMem(dst) then
			rexMem(a, spec.w, nil, dst)
			u8(a, spec.imm)
			memModrm(a, spec.ext, dst)
		else
			fail("expected a register or memory destination, got " .. describe(dst))
		end
		un(a, imm32(src), 4)
	end
end
local MOV = { w = true, rr = 0x89, rm = 0x8B, ext = 0, imm = 0xC7 }
--- mov: r,r / r,[m] / [m],r / r,imm32 (else movabs) / [m],imm32.
function M.mov(a, dst, src)
	if isGpr(dst) and not isGpr(src) and not isMem(src)
		and not (isInteger(src) and src >= MIN32 and src <= MAX32) then
		return M.movabs(a, dst, src)
	end
	gprOp(a, MOV, dst, src)
end
--- movzx r64, r/m8 (no REX.W: a 32-bit destination already zero-extends).
function M.movzxb(a, dst, src) rmOp(a, false, gprNum(dst), src, 0x0F, 0xB6, nil, true) end
--- movzx r64, r/m16.
function M.movzxw(a, dst, src) rmOp(a, false, gprNum(dst), src, 0x0F, 0xB7) end
--- movsx r64, r/m8.
function M.movsxb(a, dst, src) rmOp(a, true, gprNum(dst), src, 0x0F, 0xBE, nil, true) end
--- movsx r64, r/m16.
function M.movsxw(a, dst, src) rmOp(a, true, gprNum(dst), src, 0x0F, 0xBF) end
--- movsxd r64, r/m32.
function M.movsxd(a, dst, src) rmOp(a, true, gprNum(dst), src, 0x63) end
--- lea r64, [m].
function M.lea(a, dst, m)
	if not isMem(m) then fail("lea needs a memory operand, got " .. describe(m)) end
	rmOp(a, true, gprNum(dst), m, 0x8D)
end
local BIN = {
	add = { rr = 0x01, rm = 0x03, ext = 0, imm = 0x81 },
	sub = { rr = 0x29, rm = 0x2B, ext = 5, imm = 0x81 },
	band = { rr = 0x21, rm = 0x23, ext = 4, imm = 0x81 },
	bor = { rr = 0x09, rm = 0x0B, ext = 1, imm = 0x81 },
	bxor = { rr = 0x31, rm = 0x33, ext = 6, imm = 0x81 },
	cmp = { rr = 0x39, rm = 0x3B, ext = 7, imm = 0x81 },
	test = { rr = 0x85, rm = 0x85, ext = 0, imm = 0xF7 },
}
for name, spec in pairs(BIN) do
	spec.w = true
	M[name] = function(a, dst, src) gprOp(a, spec, dst, src) end
end
--- imul r64, r/m64 [, imm32]: two- or three-operand form.
function M.imul(a, dst, src, imm)
	local d = gprNum(dst)
	if imm == nil then
		rmOp(a, true, d, src, 0x0F, 0xAF)
		return
	end
	rmOp(a, true, d, src, 0x69)
	un(a, imm32(imm), 4)
end
for name, ext in pairs({ inc = 0, dec = 1 }) do
	M[name] = function(a, dst) extOp(a, true, ext, dst, 0xFF) end
end
for name, ext in pairs({ shl = 4, shr = 5, sar = 7 }) do
	M[name] = function(a, dst, count)
		if count == "cl" or (isGpr(count) and count.n == 1) then
			extOp(a, true, ext, dst, 0xD3)
			return
		end
		if not isInteger(count) or count < 0 or count > 63 then
			fail("shift count must be 0..63 or \"cl\", got " .. describe(count))
		end
		extOp(a, true, ext, dst, 0xC1)
		u8(a, count)
	end
end
for name, opcode in pairs({ push = 0x50, pop = 0x58 }) do
	M[name] = function(a, r)
		local n = gprNum(r)
		rex(a, false, nil, n)
		u8(a, opcode + n % 8)
	end
end
function M.ret(a) u8(a, 0xC3) end
function M.nop(a) u8(a, 0x90) end
-- Condition codes, with the usual aliases.
local CC = {
	o = 0, no = 1, b = 2, c = 2, nae = 2, ae = 3, nb = 3, nc = 3,
	e = 4, z = 4, ne = 5, nz = 5, be = 6, na = 6, a = 7, nbe = 7,
	s = 8, ns = 9, p = 10, pe = 10, np = 11, po = 11,
	l = 12, nge = 12, ge = 13, nl = 13, le = 14, ng = 14, g = 15, nle = 15,
}
local function ccCode(cond)
	local code = CC[cond]
	if code == nil and isInteger(cond) then code = cond end
	if not code or code < 0 or code > 15 then
		fail("unknown condition '" .. tostring(cond) .. "'")
	end
	return code
end
local function setcc(a, cond, dst)
	local code = ccCode(cond)
	extOp(a, false, 0, dst, 0x0F, 0x90 + code, true)
end
local function cmovcc(a, cond, dst, src)
	local code = ccCode(cond)
	rmOp(a, true, gprNum(dst), src, 0x0F, 0x40 + code)
end
local function indirect(a, ext, target) extOp(a, false, ext, target, 0xFF) end
local function jcc(a, cond, label, short)
	local code = ccCode(cond)
	if short then
		u8(a, 0x70 + code)
		rel(a, label, 1)
	else
		u8(a, 0x0F)
		u8(a, 0x80 + code)
		rel(a, label, 4)
	end
end
for name, code in pairs(CC) do
	M["j" .. name] = function(a, label, short) jcc(a, code, label, short) end
	M["set" .. name] = function(a, dst) setcc(a, code, dst) end
	M["cmov" .. name] = function(a, dst, src) cmovcc(a, code, dst, src) end
end
M.jcc, M.setcc, M.cmovcc = jcc, setcc, cmovcc
--- call label (rel32), call r64/[m], or an absolute address through rax.
function M.call(a, target)
	if isLabel(target) then
		u8(a, 0xE8)
		rel(a, target, 4)
	elseif isGpr(target) or isMem(target) then
		indirect(a, 2, target)
	else
		M.callAbs(a, target)
	end
end
--- mov rax, imm64; call rax.
function M.callAbs(a, target)
	M.movabs(a, M.rax, target)
	M.call(a, M.rax)
end
--- jmp label (rel32, or rel8 when `short`), jmp r64/[m].
function M.jmp(a, target, short)
	if isGpr(target) or isMem(target) then
		indirect(a, 4, target)
	elseif isLabel(target) then
		u8(a, short and 0xEB or 0xE9)
		rel(a, target, short and 1 or 4)
	else
		fail("jmp target must be a label, GPR or memory, got " .. describe(target))
	end
end
-- Intel's recommended multi-byte NOPs.
local NOPS = {
	[1] = { 0x90 },
	[2] = { 0x66, 0x90 },
	[3] = { 0x0F, 0x1F, 0x00 },
	[4] = { 0x0F, 0x1F, 0x40, 0x00 },
	[5] = { 0x0F, 0x1F, 0x44, 0x00, 0x00 },
	[6] = { 0x66, 0x0F, 0x1F, 0x44, 0x00, 0x00 },
	[7] = { 0x0F, 0x1F, 0x80, 0x00, 0x00, 0x00, 0x00 },
	[8] = { 0x0F, 0x1F, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00 },
	[9] = { 0x66, 0x0F, 0x1F, 0x84, 0x00, 0x00, 0x00, 0x00, 0x00 },
}
--- Pads with multi-byte NOPs up to the next multiple of `n`.
function M.align(a, n)
	if not isInteger(n) or n < 2 or n % 2 ~= 0 then
		fail("alignment must be a power of two, got " .. describe(n))
	end
	local pad = (n - a.len % n) % n
	while pad > 0 do
		local size = pad > 9 and 9 or pad
		for _, byte in ipairs(NOPS[size]) do u8(a, byte) end
		pad = pad - size
	end
end
local function sseOp(a, prefix, opcode, dst, src)
	u8(a, prefix)
	rmOp(a, false, xmmNum(dst), src, 0x0F, opcode)
end
--- movsd: xmm,xmm / xmm,[m] (load) / [m],xmm (store).
function M.movsd(a, dst, src)
	if isXmm(dst) and (isXmm(src) or isMem(src)) then
		u8(a, 0xF2)
		rmOp(a, false, dst.n, src, 0x0F, 0x10)
	elseif isMem(dst) and isXmm(src) then
		u8(a, 0xF2)
		rmOp(a, false, src.n, dst, 0x0F, 0x11)
	else
		fail("movsd needs an XMM register or memory pair, got " .. describe(dst))
	end
end
--- movq xmm, r64 / movq r64, xmm: the raw 64 bits.
function M.movq(a, dst, src)
	if isXmm(dst) and isGpr(src) then
		u8(a, 0x66)
		rmOp(a, true, dst.n, src, 0x0F, 0x6E)
	elseif isGpr(dst) and isXmm(src) then
		u8(a, 0x66)
		rmOp(a, true, src.n, dst, 0x0F, 0x7E)
	else
		fail("movq needs an XMM/GPR pair, got " .. describe(dst) .. ", " .. describe(src))
	end
end
local SSE = {
	addsd = { 0xF2, 0x58 }, subsd = { 0xF2, 0x5C }, mulsd = { 0xF2, 0x59 },
	divsd = { 0xF2, 0x5E }, minsd = { 0xF2, 0x5D }, maxsd = { 0xF2, 0x5F },
	sqrtsd = { 0xF2, 0x51 }, ucomisd = { 0x66, 0x2E }, xorpd = { 0x66, 0x57 },
	andpd = { 0x66, 0x54 },
}
for name, spec in pairs(SSE) do
	M[name] = function(a, dst, src) sseOp(a, spec[1], spec[2], dst, src) end
end
--- cvtsi2sd xmm, r64/[m]: signed integer to double.
function M.cvtsi2sd(a, dst, src)
	if not isGpr(src) and not isMem(src) then
		fail("cvtsi2sd source must be a GPR or memory, got " .. describe(src))
	end
	u8(a, 0xF2)
	rmOp(a, true, xmmNum(dst), src, 0x0F, 0x2A)
end
--- cvttsd2si r64, xmm/[m]: double to signed integer, truncating toward zero.
function M.cvttsd2si(a, dst, src)
	if not isXmm(src) and not isMem(src) then
		fail("cvttsd2si source must be an XMM register or memory, got " .. describe(src))
	end
	u8(a, 0xF2)
	rmOp(a, true, gprNum(dst), src, 0x0F, 0x2C)
end
local ROUND = { nearest = 0, floor = 1, ceil = 2, trunc = 3 }
--- roundsd xmm, xmm/[m], mode (SSE4.1): nearest/floor/ceil/trunc or a raw
--- imm8 (its low two bits are the mode, bit 3 suppresses precision faults).
function M.roundsd(a, dst, src, mode)
	local imm = ROUND[mode]
	if imm == nil and isInteger(mode) then imm = mode end
	if imm == nil or imm < 0 or imm > 15 then
		fail("roundsd mode must be nearest/floor/ceil/trunc or 0..15")
	end
	u8(a, 0x66)
	rmOp(a, false, xmmNum(dst), src, 0x0F, 0x3A, 0x0B)
	u8(a, imm)
end
return M
