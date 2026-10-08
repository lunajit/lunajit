-- A small x86-64 assembler in pure Lua: emitters append bytes, labels are
-- names, and bytes() patches the forward references.
--
-- Registers are `{ n = 0..15 }` in encoding order (rax=0, rcx=1, ...), so an
-- emitter can tell a register from an immediate. xmm0-15 are the same numbers
-- in SSE instructions. Integer operands are 64-bit.

local M = {}
M.__index = M

-- The byte buffer is an ffi array under LuaJIT, a malloc'd block under lj's
-- ffi, and a plain table under PUC Lua. u8/un/pos below are the only code
-- that knows which.
local ffiLibc
local function libc()
	if not ffiLibc then
		ffiLibc = ffi.lib("c", {
			malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
			realloc = ffi.fn({ ffi.ptr, ffi.u64 }, ffi.ptr),
			free = ffi.fn({ ffi.ptr }, ffi.void),
		})
	end
	return ffiLibc
end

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
	if type(ffi) == "table" and type(ffi.new) == "function" then
		a.buf, a.cap, a.len = ffi.new("uint8_t[4096]"), 4096, 0
	elseif type(ffi) == "table" and type(ffi.lib) == "function" then
		local c = libc()
		a.buf = ffi.gc(ffi.cast(ffi.ptr(ffi.u8), c.malloc(4096)), c.free)
		a.realloc, a.free, a.cap, a.len = c.realloc, c.free, 4096, 0
	else
		a.byteTable, a.len = {}, 0
	end
	return setmetatable(a, M)
end

-- ---------------------------------------------------------------- bytes

local function u8(a, v)
	if v < 0 or v > 255 then v = v % 256 end
	if a.buf then
		if a.len == a.cap then
			local cap = a.cap * 2
			if a.realloc then
				-- Disarm the finalizer first: realloc may move the block, and
				-- the old address must not be freed afterwards.
				ffi.gc(a.buf, nil)
				a.buf = ffi.gc(ffi.cast(ffi.ptr(ffi.u8), a.realloc(a.buf, cap)), a.free)
			else
				local grown = ffi.new("uint8_t[?]", cap)
				ffi.copy(grown, a.buf, a.len)
				a.buf = grown
			end
			a.cap = cap
		end
		a.buf[a.len] = v
		a.len = a.len + 1
	else
		a.len = a.len + 1
		a.byteTable[a.len] = v
	end
end

-- Little-endian, n bytes, wrapping mod 2^(8n): Lua's % is non-negative, so a
-- negative operand produces the right two's-complement bytes.
local function un(a, v, n)
	for _ = 1, n do
		local lo = v % 256
		u8(a, lo)
		v = (v - lo) / 256
	end
end

local function pos(a) return a.len or #a.byteTable end

-- Register object to its number; plain numbers (opcode extensions) pass through.
local function rn(r) return type(r) == "table" and r.n or r end

local function fits8(v) return v >= -128 and v <= 127 end
local function fits32(v) return v >= -2147483648 and v <= 2147483647 end

-- ------------------------------------------------------------- encoding

-- REX prefix: W=64-bit operand, R=high reg field, B=high rm/base field.
-- Emitted only when a bit is set. The hot emitters duplicate this through
-- rx() to skip the rn() type checks.
local function rex(a, w, r, b)
	local v = 0x40
	if w then v = v + 8 end
	if r and rn(r) >= 8 then v = v + 4 end
	if b and rn(b) >= 8 then v = v + 1 end
	if v ~= 0x40 then u8(a, v) end
end

-- The same REX byte for arguments that are already register numbers.
local function rx(a, w, r, b)
	local v = 0x40
	if w then v = v + 8 end
	if r >= 8 then v = v + 4 end
	if b >= 8 then v = v + 1 end
	if v ~= 0x40 then u8(a, v) end
end

local function modrm(mod, reg, rm)
	return mod * 64 + (rn(reg) % 8) * 8 + (rn(rm) % 8)
end

-- The [base + disp] address form: ModRM + SIB + displacement, with reg already
-- a register number.
local function mform(a, reg, base, disp)
	local r = reg % 8
	if not base then
		u8(a, r * 8 + 4)
		u8(a, 0x25)                 -- SIB: no index, no base
		un(a, disp, 4)
		return
	end
	local b = rn(base) % 8
	if b == 4 then                  -- rsp/r12 always need a SIB
		if disp == 0 then
			u8(a, r * 8 + 4) u8(a, 0x24)
		elseif fits8(disp) then
			u8(a, 64 + r * 8 + 4) u8(a, 0x24) un(a, disp, 1)
		else
			u8(a, 128 + r * 8 + 4) u8(a, 0x24) un(a, disp, 4)
		end
	elseif disp == 0 and b ~= 5 then -- rbp/r13 cannot take mod=00
		u8(a, r * 8 + b)
	elseif fits8(disp) then
		u8(a, 64 + r * 8 + b) un(a, disp, 1)
	else
		u8(a, 128 + r * 8 + b) un(a, disp, 4)
	end
end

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
function M.label(a, name) a.labels[name] = pos(a) end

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
		rx(a, false, 0, rn(x))
		u8(a, 0xFF) u8(a, 192 + 2 * 8 + rn(x) % 8)   -- modrm(3, 2, x)
	else
		u8(a, 0xE8)
		rel32(a, x)
	end
end

-- jcc: a:je("name"), a:jne("name"), ... (see CC).
for cc, code in pairs(CC) do
	M["j" .. cc] = function(a, name)
		u8(a, 0x0F) u8(a, 0x80 + code)
		rel32(a, name)
	end
end

-- ------------------------------------------------------------------ SSE

-- Scalar-double reg-reg: F2 0F xx /r with mod=11.
local function sse(a, prefix, op, dst, src)
	u8(a, prefix)
	local rnD, rnS = rn(dst), rn(src)
	rx(a, false, rnD, rnS)
	u8(a, 0x0F) u8(a, op)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
end

-- The same op with a memory source, [base + disp]: folds the load into the
-- operation instead of spending a register on it.
local function sseMem(a, prefix, op, dst, base, disp)
	u8(a, prefix)
	rx(a, false, rn(dst), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, op)
	mform(a, rn(dst), base, disp or 0)
end

function M.movsd(a, dst, src) sse(a, 0xF2, 0x10, dst, src) end
function M.movsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x10, dst, base, disp) end
function M.addsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x58, dst, base, disp) end
function M.subsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x5C, dst, base, disp) end
function M.mulsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x59, dst, base, disp) end
function M.divsdm(a, dst, base, disp) sseMem(a, 0xF2, 0x5E, dst, base, disp) end
function M.addsd(a, dst, src) sse(a, 0xF2, 0x58, dst, src) end
function M.subsd(a, dst, src) sse(a, 0xF2, 0x5C, dst, src) end
function M.mulsd(a, dst, src) sse(a, 0xF2, 0x59, dst, src) end
function M.divsd(a, dst, src) sse(a, 0xF2, 0x5E, dst, src) end
function M.sqrtsd(a, dst, src) sse(a, 0xF2, 0x51, dst, src) end
function M.ucomisd(a, dst, src) sse(a, 0x66, 0x2E, dst, src) end
function M.cvtsd2ss(a, dst, src) sse(a, 0xF2, 0x5A, dst, src) end
function M.cvtss2sd(a, dst, src) sse(a, 0xF3, 0x5A, dst, src) end

--- roundsd dst, src, imm (SSE4.1; imm: 0 nearest, 1 floor, 2 ceil, 3 trunc).
function M.roundsd(a, dst, src, imm)
	local rnD, rnS = rn(dst), rn(src)
	u8(a, 0x66)
	rx(a, false, rnD, rnS)
	u8(a, 0x0F) u8(a, 0x3A) u8(a, 0x0B)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
	u8(a, imm)
end

--- loadsd dst, [base + disp].
function M.loadsd(a, dst, base, disp)
	u8(a, 0xF2)
	rx(a, false, rn(dst), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, 0x10)
	mform(a, rn(dst), base, disp or 0)
end

--- storesd [base + disp], src.
function M.storesd(a, base, disp, src)
	u8(a, 0xF2)
	rx(a, false, rn(src), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, 0x11)
	mform(a, rn(src), base, disp or 0)
end

--- cvtsi2sd xmm, r64.
function M.cvtsi2sd(a, dst, src)
	local rnD, rnS = rn(dst), rn(src)
	u8(a, 0xF2)
	rx(a, true, rnD, rnS)
	u8(a, 0x0F) u8(a, 0x2A)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
end

--- cvttsd2si r64, xmm (truncate toward zero).
function M.cvttsd2si(a, dst, src)
	local rnD, rnS = rn(dst), rn(src)
	u8(a, 0xF2)
	rx(a, true, rnD, rnS)
	u8(a, 0x0F) u8(a, 0x2C)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
end

-- ---------------------------------------------------------------- output

function M.size(a) return pos(a) end

--- Patches the label fixups. rel32 is relative to the end of the operand.
local function resolve(a)
	for _, fixup in ipairs(a.fixups) do
		local target = a.labels[fixup.name]
		if not target then error("asm: undefined label '" .. fixup.name .. "'") end
		local rel = target - (fixup.at + 4)
		for i = 0, 3 do
			local lo = rel % 256
			if a.buf then a.buf[fixup.at + i] = lo else a.byteTable[fixup.at + 1 + i] = lo end
			rel = (rel - lo) / 256
		end
	end
	a.fixups = {}
end

-- One single-character string per byte value: bytes() concatenates these
-- rather than string.char(unpack(...)), because lj's native unpack caps its
-- argument count and would silently truncate a larger chunk of code.
local CHAR = {}
for i = 0, 255 do CHAR[i] = string.char(i) end

--- Applies the fixups and returns the code as a string.
function M.bytes(a)
	resolve(a)
	if a.buf then return ffi.string(a.buf, a.len) end
	local t = {}
	for i = 1, a.len do t[i] = CHAR[a.byteTable[i]] end
	return table.concat(t)
end

--- The code as spaced hex, for tests and debugging.
function M.hex(a)
	resolve(a)
	local t = {}
	if a.buf then
		for i = 0, a.len - 1 do t[i + 1] = string.format("%02x", a.buf[i]) end
	else
		for i = 1, a.len do t[i] = string.format("%02x", a.byteTable[i]) end
	end
	return table.concat(t, " ")
end

return M
