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
-- LuaJIT has ffi.new; lj has ffi.lib instead, and the assembler then
-- mallocs a block behind a byte pointer — appends are plain byte stores
-- either way, and bytes() converts with ffi.string instead of a per-byte
-- CHAR table (~16x faster on the conversion).  Plain Lua (PUC) falls back
-- to a number table.
-- lj's ffi has no ffi.new: the growable byte buffer is a raw malloc'd
-- block, finalized when the assembler is collected.  The binding is built
-- lazily so the module still loads on plain Lua (PUC), where ffi is nil.
local ffiLibc
local function ljLibc()
	if not ffiLibc then
		ffiLibc = ffi.lib("c", {
			malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
			realloc = ffi.fn({ ffi.ptr, ffi.u64 }, ffi.ptr),
			free = ffi.fn({ ffi.ptr }, ffi.void),
		})
	end
	return ffiLibc
end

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
	if type(ffi) == "table" and type(ffi.new) == "function" then
		-- LuaJIT: a growable ffi byte array.  Appends are plain stores, and
		-- bytes() copies it into a Lua string in one call — no Lua-table
		-- growth (rehash), no GC pressure mid-emission, and no second pass
		-- converting numbers to chars.
		a.buf = ffi.new("uint8_t[4096]")
		a.cap = 4096
		a.len = 0
	elseif type(ffi) == "table" and type(ffi.lib) == "function" then
		-- lj: the same layout behind a malloc'd block (realloc grows it in
		-- place; the finalizer returns it to libc with the assembler).
		local libc = ljLibc()
		a.buf = ffi.gc(ffi.cast(ffi.ptr(ffi.u8), libc.malloc(4096)), libc.free)
		a.realloc = libc.realloc
		a.free = libc.free
		a.cap = 4096
		a.len = 0
	else
		a.b = {}
		a.len = 0   -- explicit length: #a.b per append is measurable
	end
	return setmetatable(a, M)
end

-- ---------------------------------------------------------------- bytes

local function u8(a, v)
	if v < 0 or v > 255 then v = v % 256 end   -- wrap only when needed
	if a.buf then
		if a.len == a.cap then
			local ncap = a.cap * 2
			if a.realloc then
				-- lj: grow the malloc'd block in place; disarm the finalizer
				-- first so the old address is not freed after realloc moves it.
				ffi.gc(a.buf, nil)
				a.buf = ffi.gc(ffi.cast(ffi.ptr(ffi.u8), a.realloc(a.buf, ncap)), a.free)
			else
				local nbuf = ffi.new("uint8_t[?]", ncap)
				ffi.copy(nbuf, a.buf, a.len)
				a.buf = nbuf
			end
			a.cap = ncap
		end
		a.buf[a.len] = v
		a.len = a.len + 1
	else
		a.len = a.len + 1
		a.b[a.len] = v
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
-- Only emitted when some bit is set.  Used by the cold emitters (shifts,
-- unary ops, push/pop); the hot data-movement/ALU/SSE emitters inline the
-- same logic via rx().
local function rex(a, w, r, b)
	local v = 0x40
	if w then v = v + 8 end
	if r and rn(r) >= 8 then v = v + 4 end
	if b and rn(b) >= 8 then v = v + 1 end
	if v ~= 0x40 then u8(a, v) end
end

-- The REX byte for arguments that are already register numbers (or an
-- opcode extension 0-7).  Inlined by the hot emitters to skip the rn()
-- type checks and the extra call per emitted instruction.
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

-- The [base + disp] address form: ModRM + SIB + displacement, with reg
-- already a register number.  One call per memory instruction (the old
-- mem() chain added a modrm call and two rn() calls on top).
local function mform(a, reg, base, disp)
	local r = reg % 8
	if not base then
		u8(a, r * 8 + 4)
		u8(a, 0x25) -- SIB: no index, no base
		un(a, disp, 4)
	else
		local b = rn(base) % 8
		if b == 4 then -- rsp/r12 always need a SIB
			if disp == 0 then
				u8(a, r * 8 + 4) u8(a, 0x24)
			elseif fits8(disp) then
				u8(a, 64 + r * 8 + 4) u8(a, 0x24) un(a, disp, 1)
			else
				u8(a, 128 + r * 8 + 4) u8(a, 0x24) un(a, disp, 4)
			end
		elseif disp == 0 and b ~= 5 then -- rbp/r13 can't be mod=00
			u8(a, r * 8 + b)
		elseif fits8(disp) then
			u8(a, 64 + r * 8 + b) un(a, disp, 1)
		else
			u8(a, 128 + r * 8 + b) un(a, disp, 4)
		end
	end
end

-- -------------------------------------------------------- data movement

--- mov rd, rs | mov rd, imm (imm32 sign-extended, or movabs when wider).
function M.mov(a, rd, x)
	local rnR = rn(rd)
	if type(x) == "cdata" then
		-- lj's ffi.u64 carries an exact immediate address. Read its payload byte
		-- by byte rather than converting it through a Lua double.
		local p = ffi.cast(ffi.ptr(ffi.u8), ffi.addr(x) + 32)
		rx(a, true, 0, rnR)
		u8(a, 0xB8 + rnR % 8) -- B8+r io: movabs r64, imm64
		for i = 0, 7 do u8(a, p[i]) end
		return
	end
	if type(x) == "number" then
		if fits32(x) then
			rx(a, true, 0, rnR)
			u8(a, 0xC7)             -- C7 /0 id: mov r64, sext(imm32)
			u8(a, 192 + rnR % 8)    -- modrm(3, 0, rd)
			un(a, x, 4)
		else
			rx(a, true, 0, rnR)
			u8(a, 0xB8 + rnR % 8)   -- B8+r io: movabs r64, imm64
			un(a, x, 8)
		end
		return
	end
	-- mov rd, rs (reg-reg): rm-dst / reg-src.
	local rnX = rn(x)
	rx(a, true, rnX, rnR)
	u8(a, 0x89)
	u8(a, 192 + (rnX % 8) * 8 + (rnR % 8))
end

--- load rd, [base + disp] (base nil: absolute address).
function M.load(a, rd, base, disp)
	disp = disp or 0
	rx(a, true, rn(rd), base and rn(base) or 0)
	u8(a, 0x8B)
	mform(a, rn(rd), base, disp)
end

--- store [base + disp], rs.
function M.store(a, base, disp, rs)
	disp = disp or 0
	rx(a, true, rn(rs), base and rn(base) or 0)
	u8(a, 0x89)
	mform(a, rn(rs), base, disp)
end

--- storel [base + disp], rs: 32-bit store (no REX.W), for the table's
--- uint32 fields (alen/acap).
function M.storel(a, base, disp, rs)
	disp = disp or 0
	rx(a, false, rn(rs), base and rn(base) or 0)
	u8(a, 0x89)
	mform(a, rn(rs), base, disp)
end

--- loadb rd, byte [base + disp], zero-extended (movzx).
function M.loadb(a, rd, base, disp)
	disp = disp or 0
	rx(a, false, rn(rd), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, 0xB6)
	mform(a, rn(rd), base, disp)
end

--- loadl rd, dword [base + disp]: 32-bit load (no REX.W), zero-extended
--- into the full register, for the objects' uint32 fields (Str.len, ...).
function M.loadl(a, rd, base, disp)
	disp = disp or 0
	rx(a, false, rn(rd), base and rn(base) or 0)
	u8(a, 0x8B)
	mform(a, rn(rd), base, disp)
end

-- ------------------------------------------------------------ arithmetic

-- add sub band bor bxor cmp: dst, reg|imm32. test: both regs, or imm via F7.
local ALU = { add = { 0x01, 0 }, sub = { 0x29, 5 }, band = { 0x21, 4 },
              bor = { 0x09, 1 }, bxor = { 0x31, 6 }, cmp = { 0x39, 7 },
              sbb = { 0x19, 3 } }

for name, op in pairs(ALU) do
	M[name] = function(a, rd, x)
		if type(x) == "number" then
			-- 81 /ext id: dst, imm32 (sign-extended).
			rx(a, true, 0, rn(rd))
			u8(a, 0x81)
			u8(a, 192 + op[2] * 8 + rn(rd) % 8)
			un(a, x, 4)
		else
			-- 01-39 /r: dst = dst OP src (rm-dst / reg-src).
			local rnR, rnX = rn(rd), rn(x)
			rx(a, true, rnX, rnR)
			u8(a, op[1])
			u8(a, 192 + (rnX % 8) * 8 + (rnR % 8))
		end
	end
end

function M.test(a, rd, x)
	if type(x) == "number" then
		rx(a, true, 0, rn(rd))
		u8(a, 0xF7) u8(a, 192 + rn(rd) % 8) un(a, x, 4)
	else
		local rnR, rnX = rn(rd), rn(x)
		rx(a, true, rnR, rnX)
		u8(a, 0x85)
		u8(a, 192 + (rnX % 8) * 8 + (rnR % 8))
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
	local rnR, rnS = rn(rd), rn(rs)
	rx(a, true, rnR, rnS)
	u8(a, 0x63)
	u8(a, 192 + (rnR % 8) * 8 + (rnS % 8))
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
		rx(a, false, 0, rn(x))
		u8(a, 0xFF) u8(a, 192 + 2 * 8 + rn(x) % 8)   -- modrm(3, 2, x)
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

-- Scalar-double op, reg-reg: F2 0F xx /r with mod=11.  The rex and modrm
-- are inlined (rx + plain arithmetic), so the SSE emitters are one call
-- deep instead of three.
local function sse(a, prefix, op, dst, src)
	u8(a, prefix)
	local rnD, rnS = rn(dst), rn(src)
	rx(a, false, rnD, rnS)
	u8(a, 0x0F) u8(a, op)
	u8(a, 192 + (rnD % 8) * 8 + (rnS % 8))
end

-- Scalar-double op with a memory source: same prefix and opcode, but the
-- ModRM takes the [base + disp] form.  Two of the operands the emitters reach
-- for are already in memory -- a double in the consts blob (r12) and a value
-- in the frame (rbp) -- so folding the load into the operation removes an
-- instruction and, more to the point, a live register.
local function sseMem(a, prefix, op, dst, base, disp)
	disp = disp or 0
	u8(a, prefix)
	rx(a, false, rn(dst), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, op)
	mform(a, rn(dst), base, disp)
end

--- movsd dst, src (xmm).
function M.movsd(a, dst, src) sse(a, 0xF2, 0x10, dst, src) end
--- The memory-source forms: op xmmDst, [base + disp].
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
	disp = disp or 0
	u8(a, 0xF2)
	rx(a, false, rn(dst), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, 0x10)
	mform(a, rn(dst), base, disp)
end

--- storesd [base + disp], src.
function M.storesd(a, base, disp, src)
	disp = disp or 0
	u8(a, 0xF2)
	rx(a, false, rn(src), base and rn(base) or 0)
	u8(a, 0x0F) u8(a, 0x11)
	mform(a, rn(src), base, disp)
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

--- cvtsd2ss xmm, xmm (double to float, low 32 bits).
function M.cvtsd2ss(a, dst, src) sse(a, 0xF2, 0x5A, dst, src) end

--- cvtss2sd xmm, xmm (float in the low 32 bits to double).
function M.cvtss2sd(a, dst, src) sse(a, 0xF3, 0x5A, dst, src) end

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
	for i = 1, a.len do t[i] = CHAR[a.b[i]] end
	return table.concat(t)
end

--- The code as spaced hex, for tests and debugging.
function M.hex(a)
	resolve(a)
	local t = {}
	if a.buf then
		for i = 0, a.len - 1 do t[i + 1] = string.format("%02x", a.buf[i]) end
	else
		for i = 1, a.len do t[i] = string.format("%02x", a.b[i]) end
	end
	return table.concat(t, " ")
end

return M
