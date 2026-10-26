-- The assembler's data-movement and integer-ALU emitters: mov/load/store,
-- add/sub/and/or/xor/cmp/sbb, test, the multiply/divide group, unary integer
-- ops and shifts.  Every helper and byte sink it needs is bound to a local at
-- load time, so an instruction's bytes are emitted without a module lookup.
--
-- UNITS.md U28.  init.lua merges this table into `lj.asm`.

local buffer = require("lj.asm.buffer")
local encode = require("lj.asm.encode")

local u8, un, rn, fits32 = buffer.u8, buffer.un, buffer.rn, buffer.fits32
local rex, rx, modrm, mform = encode.rex, encode.rx, encode.modrm, encode.mform

local M = {}

-- -------------------------------------------------------- data movement

--- mov rd, rs | mov rd, imm (imm32 sign-extended, or movabs when wider).
function M.mov(a, rd, x)
	local dst = rn(rd)
	if type(x) == "cdata" then
		-- lj's ffi.u64 holds an exact address: copy its payload byte by byte
		-- rather than rounding it through a Lua double.
		local p = ffi.cast(ffi.ptr(ffi.u8), ffi.addr(x) + 32)
		rx(a, true, 0, dst)
		u8(a, 0xB8 + dst % 8)       -- B8+r io: movabs r64, imm64
		for i = 0, 7 do u8(a, p[i]) end
	elseif type(x) == "number" then
		rx(a, true, 0, dst)
		if fits32(x) then
			u8(a, 0xC7)             -- C7 /0 id: mov r64, sext(imm32)
			u8(a, 192 + dst % 8)
			un(a, x, 4)
		else
			u8(a, 0xB8 + dst % 8)   -- B8+r io: movabs r64, imm64
			un(a, x, 8)
		end
	else
		local src = rn(x)
		rx(a, true, src, dst)       -- 89 /r: rm-dst, reg-src
		u8(a, 0x89)
		u8(a, 192 + (src % 8) * 8 + (dst % 8))
	end
end

--- load rd, [base + disp] (base nil: absolute address).
function M.load(a, rd, base, disp)
	rx(a, true, rn(rd), base and rn(base) or 0)
	u8(a, 0x8B)
	mform(a, rn(rd), base, disp or 0)
end

--- store [base + disp], rs.
function M.store(a, base, disp, rs)
	rx(a, true, rn(rs), base and rn(base) or 0)
	u8(a, 0x89)
	mform(a, rn(rs), base, disp or 0)
end

--- storel [base + disp], rs: 32-bit store (no REX.W), for uint32 fields.
function M.storel(a, base, disp, rs)
	rx(a, false, rn(rs), base and rn(base) or 0)
	u8(a, 0x89)
	mform(a, rn(rs), base, disp or 0)
end

--- loadb rd, byte [base + disp], zero-extended (movzx).
function M.loadb(a, rd, base, disp)
	rx(a, false, rn(rd), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, 0xB6)
	mform(a, rn(rd), base, disp or 0)
end

--- loadl rd, dword [base + disp]: 32-bit load (no REX.W), zero-extended.
function M.loadl(a, rd, base, disp)
	rx(a, false, rn(rd), base and rn(base) or 0)
	u8(a, 0x8B)
	mform(a, rn(rd), base, disp or 0)
end

-- ------------------------------------------------------------ arithmetic

-- add sub band bor bxor cmp sbb: dst, reg|imm32. The second field is the /ext.
local ALU = { add = { 0x01, 0 }, sub = { 0x29, 5 }, band = { 0x21, 4 },
              bor = { 0x09, 1 }, bxor = { 0x31, 6 }, cmp = { 0x39, 7 },
              sbb = { 0x19, 3 } }

for name, op in pairs(ALU) do
	M[name] = function(a, rd, x)
		if type(x) == "number" then
			rx(a, true, 0, rn(rd))                      -- 81 /ext id
			u8(a, 0x81)
			u8(a, 192 + op[2] * 8 + rn(rd) % 8)
			un(a, x, 4)
		else
			local dst, src = rn(rd), rn(x)
			rx(a, true, src, dst)                       -- 01-39 /r
			u8(a, op[1])
			u8(a, 192 + (src % 8) * 8 + (dst % 8))
		end
	end
end

function M.test(a, rd, x)
	if type(x) == "number" then
		rx(a, true, 0, rn(rd))
		u8(a, 0xF7) u8(a, 192 + rn(rd) % 8) un(a, x, 4)
	else
		local dst, src = rn(rd), rn(x)
		rx(a, true, dst, src)
		u8(a, 0x85)
		u8(a, 192 + (src % 8) * 8 + (dst % 8))
	end
end

--- imul rd, rs (two-operand form).
function M.imul(a, rd, rs)
	rex(a, true, rd, rs)
	u8(a, 0x0F) u8(a, 0xAF)
	u8(a, modrm(3, rd, rs))
end

--- idiv by rs; the dividend is rdx:rax (use cqo first).
function M.idiv(a, rs)
	rex(a, true, 0, rs)
	u8(a, 0xF7) u8(a, modrm(3, 7, rs))
end

--- cqo: sign-extend rax into rdx.
function M.cqo(a) u8(a, 0x48) u8(a, 0x99) end

--- movsxd rd, rs: sign-extend the low 32 bits of rs.
function M.movsxd(a, rd, rs)
	local dst, src = rn(rd), rn(rs)
	rx(a, true, dst, src)
	u8(a, 0x63)
	u8(a, 192 + (dst % 8) * 8 + (src % 8))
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

--- Shifts by an immediate, or by cl when imm == "cl": the hardware masks the
--- count to 6 bits, which is exactly C's & 63 on a 64-bit operand.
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

return M
