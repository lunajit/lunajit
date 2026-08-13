-- asm — a small x86-64 assembler in pure Lua.
--
-- Emits machine code as bytes; bytes() returns the code as a string.
-- Standalone: no dependencies, works on any Lua 5.1+ (lj, LuaJIT, PUC).
--
-- Registers are numbers 0-15 in encoding order (rax=0, rcx=1, ...).
-- All integer operands are 64-bit. Only what a small JIT needs:
--
--   mov / load / store / loadb (movzx)      data movement
--   add sub band bor bxor cmp test          arithmetic (reg or imm32)
--   imul idiv cqo neg bnot inc dec          more arithmetic
--   shl shr sar                             shifts by imm8
--   push pop call jmp jcc ret nop syscall   control flow
--   movsd loadsd storesd addsd subsd        scalar doubles (xmm)
--   mulsd divsd sqrtsd ucomisd
--   cvtsi2sd cvttsd2si                      int <-> double
--
-- Labels are named: label("loop") marks, jmp/jcc/call take the name.
-- Forward references are patched when bytes() runs.
--
-- Example:
--   local asm = require("asm")
--   local a = asm.new()
--   a:mov(asm.rax, 40)
--   a:add(asm.rax, 2)
--   a:ret()
--   local code = a:bytes()   --> "\x48\xc7\xc0\x28\x00\x00\x00..."

local M = {}
M.__index = M

-- Emission uses only bytecode ops (% and //), never the math library, so
-- it works even while user code has shadowed math functions.
-- Whether an ffi byte buffer is available for the code being assembled (lj
-- and LuaJIT); without it the assembler falls back to a number table.
local hasFfi = type(ffi) == "table" and type(ffi.new) == "function" and type(ffi.string) == "function"

-- Registers are opaque objects ({ n = 0-15 }) in encoding order, so an
-- emitter can always tell a register from an immediate. xmm0-15 are the
-- same numbers 0-15 in SSE instructions.
for i, name in ipairs({
	"rax", "rcx", "rdx", "rbx", "rsp", "rbp", "rsi", "rdi",
	"r8", "r9", "r10", "r11", "r12", "r13", "r14", "r15",
}) do
	M[name] = { n = i - 1 }
end

-- Condition codes for jcc (0F 80+cc).
local CC = {
	o = 0, no = 1, b = 2, c = 2, nae = 2, ae = 3, nb = 3, nc = 3,
	e = 4, z = 4, ne = 5, nz = 5, be = 6, na = 6, a = 7, nbe = 7,
	s = 8, ns = 9, p = 10, pe = 10, np = 11, po = 11,
	l = 12, nge = 12, ge = 13, nl = 13, le = 14, ng = 14, g = 15, nle = 15,
}

function M.new()
	local a = { labels = {}, fixups = {} }
	if hasFfi then
		-- Bytes accumulate in a growable ffi byte array: appends are plain
		-- stores, and bytes() copies it into a Lua string in one call — no
		-- Lua-table growth (rehash), no GC pressure mid-emission, and no
		-- second pass converting numbers to chars.
		a.buf = ffi.new("uint8_t[4096]")
		a.cap = 4096
		a.len = 0
	else
		a.b = {}
	end
	return setmetatable(a, M)
end

-- ---------------------------------------------------------------- bytes

local function u8(a, v)
	if v < 0 or v > 255 then v = v % 256 end   -- wrap only when needed
	if a.buf then
		if a.len == a.cap then
			local ncap = a.cap * 2
			local nbuf = ffi.new("uint8_t[?]", ncap)
			ffi.copy(nbuf, a.buf, a.len)
			a.buf, a.cap = nbuf, ncap
		end
		a.buf[a.len] = v
		a.len = a.len + 1
	else
		a.b[#a.b + 1] = v
	end
end

local function un(a, v, n) -- little-endian, n bytes, wraps mod 2^(8n)
	-- Extract the low byte, then shift it off: no pow() per byte, and the
	-- shift is (v - lo) / 256 with lo reused from the % — no floor() call.
	-- Lua's % is non-negative, so negative v wraps to the right
	-- two's-complement bytes and the first n bytes truncate any overflow,
	-- matching the old v % (256 ^ n) exactly.
	for i = 0, n - 1 do
		local lo = v % 256
		u8(a, lo)
		v = (v - lo) / 256
	end
end

local function pos(a) return a.len or #a.b end

-- Register object to its number; plain numbers (opcode extensions) pass
-- through unchanged.
local function rn(r) return type(r) == "table" and r.n or r end

local function fits8(v) return v >= -128 and v <= 127 end
local function fits32(v) return v >= -2147483648 and v <= 2147483647 end

-- ------------------------------------------------------------- encoding

-- REX prefix: W=64-bit operand, R=high reg field, B=high rm/base field.
-- Only emitted when some bit is set.
local function rex(a, w, r, b)
	local v = 0x40
	if w then v = v + 8 end
	if r and rn(r) >= 8 then v = v + 4 end
	if b and rn(b) >= 8 then v = v + 1 end
	if v ~= 0x40 then u8(a, v) end
end

local function modrm(mod, reg, rm)
	return mod * 64 + (rn(reg) % 8) * 8 + (rn(rm) % 8)
end

-- ModRM + SIB + displacement for [base + disp]; base nil is [disp32].
local function mem(a, reg, base, disp)
	disp = disp or 0
	if not base then
		u8(a, modrm(0, reg, 4))
		u8(a, 0x25) -- SIB: no index, no base
		un(a, disp, 4)
	elseif rn(base) % 8 == 4 then -- rsp/r12 always need a SIB
		if disp == 0 then
			u8(a, modrm(0, reg, 4)) u8(a, 0x24)
		elseif fits8(disp) then
			u8(a, modrm(1, reg, 4)) u8(a, 0x24) un(a, disp, 1)
		else
			u8(a, modrm(2, reg, 4)) u8(a, 0x24) un(a, disp, 4)
		end
	elseif disp == 0 and rn(base) % 8 ~= 5 then -- rbp/r13 can't be mod=00
		u8(a, modrm(0, reg, base))
	elseif fits8(disp) then
		u8(a, modrm(1, reg, base)) un(a, disp, 1)
	else
		u8(a, modrm(2, reg, base)) un(a, disp, 4)
	end
end

-- reg-reg op: "dst = dst OP src", using the rm-dst / reg-src form.
local function rr(a, op, dst, src)
	rex(a, true, src, dst)
	u8(a, op)
	u8(a, modrm(3, src, dst))
end

-- imm32 op with an opcode extension: 81 /ext id.
local function ri(a, ext, dst, imm)
	rex(a, true, 0, dst)
	u8(a, 0x81)
	u8(a, modrm(3, ext, dst))
	un(a, imm, 4)
end

-- -------------------------------------------------------- data movement

--- mov rd, rs | mov rd, imm (imm32 sign-extended, or movabs when wider).
function M.mov(a, rd, x)
	if type(x) == "cdata" then
		-- lj's ffi.u64 carries an exact immediate address. Read its payload byte
		-- by byte rather than converting it through a Lua double.
		local p = ffi.cast(ffi.ptr(ffi.u8), ffi.addr(x) + 32)
		rex(a, true, 0, rd)
		u8(a, 0xB8 + rn(rd) % 8)
		for i = 0, 7 do u8(a, p[i]) end
		return
	end
	if type(x) == "number" then
		if fits32(x) then
			rex(a, true, 0, rd)
			u8(a, 0xC7)          -- C7 /0 id: mov r64, sext(imm32)
			u8(a, modrm(3, 0, rd))
			un(a, x, 4)
		else
			rex(a, true, 0, rd)
			u8(a, 0xB8 + rn(rd) % 8) -- B8+r io: movabs r64, imm64
			un(a, x, 8)
		end
		return
	end
	rr(a, 0x89, rd, x)
end

--- load rd, [base + disp] (base nil: absolute address).
function M.load(a, rd, base, disp)
	rex(a, true, rd, base)
	u8(a, 0x8B)
	mem(a, rd, base, disp)
end

--- store [base + disp], rs.
function M.store(a, base, disp, rs)
	rex(a, true, rs, base)
	u8(a, 0x89)
	mem(a, rs, base, disp)
end

--- storel [base + disp], rs: 32-bit store (no REX.W), for the table's
--- uint32 fields (alen/acap).
function M.storel(a, base, disp, rs)
	rex(a, false, rs, base)
	u8(a, 0x89)
	mem(a, rs, base, disp)
end

--- loadb rd, byte [base + disp], zero-extended (movzx).
function M.loadb(a, rd, base, disp)
	rex(a, false, rd, base)
	u8(a, 0x0F) u8(a, 0xB6)
	mem(a, rd, base, disp)
end

-- ------------------------------------------------------------ arithmetic

-- add sub band bor bxor cmp: dst, reg|imm32. test: both regs, or imm via F7.
local ALU = { add = { 0x01, 0 }, sub = { 0x29, 5 }, band = { 0x21, 4 },
              bor = { 0x09, 1 }, bxor = { 0x31, 6 }, cmp = { 0x39, 7 },
              sbb = { 0x19, 3 } }

for name, op in pairs(ALU) do
	M[name] = function(a, rd, x)
		if type(x) == "number" then
			ri(a, op[2], rd, x)
		else
			rr(a, op[1], rd, x)
		end
	end
end

function M.test(a, rd, x)
	if type(x) == "number" then
		rex(a, true, 0, rd)
		u8(a, 0xF7) u8(a, modrm(3, 0, rd)) un(a, x, 4)
	else
		rr(a, 0x85, rd, x)
	end
end

--- imul rd, rs (two-operand form).
function M.imul(a, rd, rs)
	rex(a, true, rd, rs)
	u8(a, 0x0F) u8(a, 0xAF)
	u8(a, modrm(3, rd, rs))
end

--- idiv by rs; dividend is rdx:rax (use cqo first).
function M.idiv(a, rs)
	rex(a, true, 0, rs)
	u8(a, 0xF7) u8(a, modrm(3, 7, rs))
end

--- cqo: sign-extend rax into rdx.
function M.cqo(a)
	u8(a, 0x48) u8(a, 0x99)
end

--- movsxd rd, rs: sign-extend the low 32 bits of rs into rd.
function M.movsxd(a, rd, rs)
	rex(a, true, rd, rs)
	u8(a, 0x63)
	u8(a, modrm(3, rd, rs))
end

function M.neg(a, r)
	rex(a, true, 0, r)
	u8(a, 0xF7) u8(a, modrm(3, 3, r))
end

function M.bnot(a, r)
	rex(a, true, 0, r)
	u8(a, 0xF7) u8(a, modrm(3, 2, r))
end

function M.inc(a, r)
	rex(a, true, 0, r)
	u8(a, 0xFF) u8(a, modrm(3, 0, r))
end

function M.dec(a, r)
	rex(a, true, 0, r)
	u8(a, 0xFF) u8(a, modrm(3, 1, r))
end

--- Shifts by an immediate, or by cl when imm == "cl" (the hardware masks
--- the count to 6 bits, which is exactly C's & 63 on a 64-bit operand).
--- shl / shr (logical) / sar (arithmetic).
for name, ext in pairs({ shl = 4, shr = 5, sar = 7 }) do
	M[name] = function(a, rd, imm)
		rex(a, true, 0, rd)
		if imm == "cl" then
			u8(a, 0xD3) u8(a, modrm(3, ext, rd))
		else
			u8(a, 0xC1) u8(a, modrm(3, ext, rd)) un(a, imm, 1)
		end
	end
end

-- ---------------------------------------------------------- control flow

function M.push(a, r)
	rex(a, false, 0, r)
	u8(a, 0x50 + rn(r) % 8)
end

function M.pop(a, r)
	rex(a, false, 0, r)
	u8(a, 0x58 + rn(r) % 8)
end

function M.ret(a) u8(a, 0xC3) end
function M.nop(a) u8(a, 0x90) end
function M.syscall(a) u8(a, 0x0F) u8(a, 0x05) end

--- Mark the current position with a name.
function M.label(a, name)
	a.labels[name] = pos(a)
end

local function rel32(a, name)
	table.insert(a.fixups, { at = pos(a), name = name })
	un(a, 0, 4)
end

--- jmp to a label (forward or backward).
function M.jmp(a, name)
	u8(a, 0xE9)
	rel32(a, name)
end

--- call a label, or call through a register.
function M.call(a, x)
	if type(x) == "table" then
		rex(a, false, 0, x)
		u8(a, 0xFF) u8(a, modrm(3, 2, x))
	else
		u8(a, 0xE8)
		rel32(a, x)
	end
end

-- jcc: a:je("name"), a:jne("name"), ... (see the CC table).
for cc, code in pairs(CC) do
	M["j" .. cc] = function(a, name)
		u8(a, 0x0F) u8(a, 0x80 + code)
		rel32(a, name)
	end
end

-- ------------------------------------------------------------------ SSE

-- Scalar-double op, reg-reg: F2 0F xx /r with mod=11.
local function sserr(a, prefix, op, dst, src)
	u8(a, prefix)
	rex(a, false, dst, src)
	u8(a, 0x0F) u8(a, op)
	u8(a, modrm(3, dst, src))
end

--- movsd dst, src (xmm).
function M.movsd(a, dst, src) sserr(a, 0xF2, 0x10, dst, src) end
function M.addsd(a, dst, src) sserr(a, 0xF2, 0x58, dst, src) end
function M.subsd(a, dst, src) sserr(a, 0xF2, 0x5C, dst, src) end
function M.mulsd(a, dst, src) sserr(a, 0xF2, 0x59, dst, src) end
function M.divsd(a, dst, src) sserr(a, 0xF2, 0x5E, dst, src) end
function M.sqrtsd(a, dst, src) sserr(a, 0xF2, 0x51, dst, src) end
function M.ucomisd(a, dst, src) sserr(a, 0x66, 0x2E, dst, src) end

--- roundsd dst, src, imm (SSE4.1; imm: 0 nearest, 1 floor, 2 ceil, 3 trunc).
function M.roundsd(a, dst, src, imm)
	u8(a, 0x66)
	rex(a, false, dst, src)
	u8(a, 0x0F) u8(a, 0x3A) u8(a, 0x0B)
	u8(a, modrm(3, dst, src))
	u8(a, imm)
end

--- loadsd dst, [base + disp].
function M.loadsd(a, dst, base, disp)
	u8(a, 0xF2)
	rex(a, false, dst, base)
	u8(a, 0x0F) u8(a, 0x10)
	mem(a, dst, base, disp)
end

--- storesd [base + disp], src.
function M.storesd(a, base, disp, src)
	u8(a, 0xF2)
	rex(a, false, src, base)
	u8(a, 0x0F) u8(a, 0x11)
	mem(a, src, base, disp)
end

--- cvtsi2sd xmm, r64.
function M.cvtsi2sd(a, dst, src)
	u8(a, 0xF2)
	rex(a, true, dst, src)
	u8(a, 0x0F) u8(a, 0x2A)
	u8(a, modrm(3, dst, src))
end

--- cvttsd2si r64, xmm (truncate toward zero).
function M.cvttsd2si(a, dst, src)
	u8(a, 0xF2)
	rex(a, true, dst, src)
	u8(a, 0x0F) u8(a, 0x2C)
	u8(a, modrm(3, dst, src))
end

--- cvtsd2ss xmm, xmm (double to float, low 32 bits).
function M.cvtsd2ss(a, dst, src) sserr(a, 0xF2, 0x5A, dst, src) end

--- cvtss2sd xmm, xmm (float in the low 32 bits to double).
function M.cvtss2sd(a, dst, src) sserr(a, 0xF3, 0x5A, dst, src) end

-- ---------------------------------------------------------------- output

function M.size(a) return pos(a) end

-- Applies label fixups. rel32 is relative to the end of the operand.
local function resolve(a)
	for _, f in ipairs(a.fixups) do
		local target = a.labels[f.name]
		if not target then error("asm: undefined label '" .. f.name .. "'") end
		local rel = target - (f.at + 4)
		if a.buf then
			for i = 0, 3 do
				local lo = rel % 256
				a.buf[f.at + i] = lo
				rel = (rel - lo) / 256
			end
		else
			for i = 0, 3 do
				local lo = rel % 256
				a.b[f.at + 1 + i] = lo
				rel = (rel - lo) / 256
			end
		end
	end
	a.fixups = {}
end

-- Single-character strings for every byte value: bytes() concatenates them
-- instead of calling string.char(unpack(...)), because lj's native unpack
-- caps at 64 values and would silently truncate larger code.
local CHAR = {}
for i = 0, 255 do CHAR[i] = string.char(i) end

--- Applies label fixups and returns the code as a string.
function M.bytes(a)
	resolve(a)
	if a.buf then
		return ffi.string(a.buf, a.len)
	end
	local t = {}
	for i = 1, #a.b do t[i] = CHAR[a.b[i]] end
	return table.concat(t)
end

--- The code as spaced hex, for tests and debugging.
function M.hex(a)
	resolve(a)
	local t = {}
	if a.buf then
		for i = 0, a.len - 1 do t[i + 1] = string.format("%02x", a.buf[i]) end
	else
		for i = 1, #a.b do t[i] = string.format("%02x", a.b[i]) end
	end
	return table.concat(t, " ")
end

return M
