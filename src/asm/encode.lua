-- Instruction-encoding primitives shared by every asm emitter: REX prefixes,
-- ModRM and the [base + disp] SIB form.  The byte sink is bound once here, so
-- a prefix or displacement byte is a direct local call, not a module lookup.
--
-- This module has no public emitters of its own; init.lua merges only mem,
-- sse and control into the `lj.asm` table.  UNITS.md U28.

local buffer = require("lj.asm.buffer")

local u8, un, rn, fits8 = buffer.u8, buffer.un, buffer.rn, buffer.fits8

local M = {}

-- REX prefix: W=64-bit operand, R=high reg field, B=high rm/base field.
-- Emitted only when a bit is set. The hot emitters duplicate this through
-- rx() to skip the rn() type checks.
---@param a table
---@param w any
---@param r any
---@param b any
function M.rex(a, w, r, b)
	local v = 0x40
	if w then v = v + 8 end
	if r and rn(r) >= 8 then v = v + 4 end
	if b and rn(b) >= 8 then v = v + 1 end
	if v ~= 0x40 then u8(a, v) end
end

-- The same REX byte for arguments that are already register numbers.
---@param a table
---@param w any
---@param r number
---@param b number
function M.rx(a, w, r, b)
	local v = 0x40
	if w then v = v + 8 end
	if r >= 8 then v = v + 4 end
	if b >= 8 then v = v + 1 end
	if v ~= 0x40 then u8(a, v) end
end

--- Builds a ModRM byte; reg/rm may be register objects or numbers.
---@param mod number
---@param reg any
---@param rm any
---@return number
function M.modrm(mod, reg, rm)
	return mod * 64 + (rn(reg) % 8) * 8 + (rn(rm) % 8)
end

-- The [base + disp] address form: ModRM + SIB + displacement, with reg already
-- a register number.
---@param a table
---@param reg number
---@param base any
---@param disp number
function M.mform(a, reg, base, disp)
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

return M
