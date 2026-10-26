-- The assembler's control-flow emitters: stack ops, returns, labels, calls
-- and the conditional jumps.  Labels and fixups live on the buffer table;
-- the byte sink and the encoders are bound to locals once, so no emitted
-- instruction hops through a module table.
--
-- UNITS.md U28.  init.lua merges this table into `lj.asm`.

local buffer = require("lj.asm.buffer")
local encode = require("lj.asm.encode")

local u8, un, pos, rn = buffer.u8, buffer.un, buffer.pos, buffer.rn
local rex, rx = encode.rex, encode.rx

local M = {}

-- Condition codes for jcc (0F 80+cc).
local CC = {
	o = 0, no = 1, b = 2, c = 2, nae = 2, ae = 3, nb = 3, nc = 3,
	e = 4, z = 4, ne = 5, nz = 5, be = 6, na = 6, a = 7, nbe = 7,
	s = 8, ns = 9, p = 10, pe = 10, np = 11, po = 11,
	l = 12, nge = 12, ge = 13, nl = 13, le = 14, ng = 14, g = 15, nle = 15,
}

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

return M
