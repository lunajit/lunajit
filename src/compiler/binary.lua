--- Binary bytecode format serializer for the C VM.
---
--- Format (little-endian):
---   Header: "LJ\x01\x00" (4 bytes magic + version)
---   Proto:  (recursive structure)
---     u8   numParams
---     u8   flags (bit 0 = hasVararg)
---     u16  numUpvalues
---     u32  opCount
---     u32  numConstants
---     upvalues[numUpvalues]: i16 each (positive = outer reg, negative = indirect)
---     constants[numConstants]:
---       u8 tag:
---         0 = nil
---         1 = boolean, followed by u8 (0 or 1)
---         2 = number, followed by f64 (IEEE 754 double)
---         3 = string, followed by u32 length + raw bytes
---         4 = proto, followed by recursive Proto encoding
---     ops[opCount]: each is u8 op + i16 a + i16 b + i16 c (7 bytes per op)

-- Bitwise operations: use LuaJIT's bit library if available, otherwise
-- fall back to arithmetic (works in the C VM which has &, |, >> as opcodes
-- but we need the functions for the bootstrap case).
local ok, bit = pcall(require, "bit")
if not ok then
	-- Provide minimal bit operations using arithmetic
	bit = {}
	function bit.band(a, b)
		-- Only need band with 0xFF and 0x1F
		a = a % 4294967296
		b = b % 4294967296
		local result = 0
		local bitval = 1
		for _ = 1, 32 do
			if a % 2 >= 1 and b % 2 >= 1 then
				result = result + bitval
			end
			a = math.floor(a / 2)
			b = math.floor(b / 2)
			bitval = bitval * 2
		end
		return result
	end
	function bit.bor(a, b)
		a = a % 4294967296
		b = b % 4294967296
		local result = 0
		local bitval = 1
		for _ = 1, 32 do
			if a % 2 >= 1 or b % 2 >= 1 then
				result = result + bitval
			end
			a = math.floor(a / 2)
			b = math.floor(b / 2)
			bitval = bitval * 2
		end
		return result
	end
	function bit.rshift(a, n)
		return math.floor((a % 4294967296) / (2 ^ n))
	end
end
local band = bit.band
local bor = bit.bor
local rshift = bit.rshift

local char = string.char
local concat = table.concat

--- Write a u8
local function wu8(out, v)
	out[#out + 1] = char(band(v, 0xFF))
end

--- Write a u16 little-endian
local function wu16(out, v)
	out[#out + 1] = char(band(v, 0xFF), band(rshift(v, 8), 0xFF))
end

--- Write an i16 little-endian (stored as u16, interpreted as signed by reader)
local function wi16(out, v)
	if v < 0 then v = v + 65536 end
	wu16(out, v)
end

--- Write a u32 little-endian
local function wu32(out, v)
	out[#out + 1] = char(
		band(v, 0xFF),
		band(rshift(v, 8), 0xFF),
		band(rshift(v, 16), 0xFF),
		band(rshift(v, 24), 0xFF)
	)
end

--- Write an f64 (IEEE 754 double, little-endian)
--- Uses string.pack if available (Lua 5.3+/LuaJIT 2.1), otherwise manual.
local function wf64(out, v)
	if string.pack then
		out[#out + 1] = string.pack("<d", v)
	else
		-- Use ffi for LuaJIT
		local ffi = require("ffi")
		local buf = ffi.new("double[1]", v)
		out[#out + 1] = ffi.string(buf, 8)
	end
end

--- Write a string (u32 length prefix + raw bytes)
local function wstr(out, s)
	wu32(out, #s)
	out[#out + 1] = s
end

--- Recursively write a Proto
local function writeProto(out, proto)
	-- numParams: u8
	wu8(out, proto.numParams or 0)

	-- flags: u8 (bit 0 = hasVararg)
	local flags = 0
	if proto.hasVararg then flags = bor(flags, 1) end
	wu8(out, flags)

	-- numUpvalues: u16
	local upvalues = proto.upvalues or {}
	wu16(out, #upvalues)

	-- opCount: u32
	wu32(out, proto.opCount)

	-- numConstants: u32
	wu32(out, #proto.constants)

	-- upvalues: i16 each
	for _, uv in ipairs(upvalues) do
		wi16(out, uv)
	end

	-- constants
	for _, k in ipairs(proto.constants) do
		if k == nil then
			wu8(out, 0)
		elseif type(k) == "boolean" then
			wu8(out, 1)
			wu8(out, k and 1 or 0)
		elseif type(k) == "number" then
			wu8(out, 2)
			wf64(out, k)
		elseif type(k) == "string" then
			wu8(out, 3)
			wstr(out, k)
		elseif type(k) == "table" and k.ops then
			-- Sub-proto
			wu8(out, 4)
			writeProto(out, k)
		else
			error("binary: cannot serialize constant of type " .. type(k))
		end
	end

	-- ops: each is u8 op + i16 a + i16 b + i16 c
	for i = 1, proto.opCount do
		local ins = proto.ops[i]
		wu8(out, ins[1])       -- opcode
		wi16(out, ins[2])      -- a
		wi16(out, ins[3])      -- b
		wi16(out, ins[4])      -- c
	end
end

--- Serialize a Proto to binary bytecode format.
---@param proto table  The Proto object from codegen
---@return string      Binary bytecode
local function dumpBinary(proto)
	local out = {}
	-- Magic header
	out[#out + 1] = "LJ\x01\x00"
	writeProto(out, proto)
	return concat(out)
end

return dumpBinary
