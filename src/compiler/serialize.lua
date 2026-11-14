-- ljb4 image writer.  The format is normative in src/ops.lua:
--
--   "ljb4", u8 flags (bit 0: debug runs), u16 nstrings,
--   nstrings * (u16 len, raw bytes), then the root proto.
--   proto := u8 numparams, u8 isvararg, u8 framesize, u16 nupvals, u16 nk,
--            u32 ncode, nupvals*i16 uvdesc, nk*const, ncode*u32 code, runs.
--
-- Only the pure-Lua IEEE-754 writer exists: the compiler must produce the same
-- bytes on every host, including a host without ffi.
---
---@module "lj.compiler.serialize"

local MAX_U8, MAX_U16 = 0xFF, 0xFFFF

-- Captured at load time from the table the standard library stashed; user code
-- may shadow math.floor while the compiler is running.
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor = rawmath.floor

local function writeByte(out, value)
	out[#out + 1] = string.char(value % 256)
end

local function writeU16(out, value)
	out[#out + 1] = string.char(value % 256, floor(value / 256) % 256)
end

local function writeU32(out, value)
	out[#out + 1] = string.char(value % 256, floor(value / 256) % 256,
		floor(value / 65536) % 256, floor(value / 16777216) % 256)
end

--- Unsigned LEB128.
local function writeVarint(out, value)
	while value >= 128 do
		out[#out + 1] = string.char(value % 128 + 128)
		value = floor(value / 128)
	end
	out[#out + 1] = string.char(value)
end

--- Zigzag then LEB128: a delta either way maps to a small unsigned number.
local function writeZigzag(out, value)
	writeVarint(out, value >= 0 and value * 2 or -value * 2 - 1)
end

--- Little-endian IEEE-754 encoding of `value`, exact for every double.  The
--- bit extraction uses only exact powers of two: `frac52` is an integer below
--- 2^52, and splitting it into two halves is exact.
local function f64bytes(value)
	local sign = 0
	-- NaN and ±0 do not survive the numeric comparisons below.
	if not (value > 0 or value <= 0) then
		return string.char(0, 0, 0, 0, 0, 0, 0xF8, 0x7F)   -- canonical qNaN
	end
	if value <= 0 and value >= 0 then
		if 1 / value < 0 then sign = 0x80 end
		return string.char(0, 0, 0, 0, 0, 0, 0, sign)
	end
	if value < 0 then sign = 0x80; value = -value end
	if value == 1 / 0 then
		return string.char(0, 0, 0, 0, 0, 0, 0xF0, 0x7F + sign)
	end

	-- value = mantissa * 2^exponent with mantissa in [1, 2).
	local mantissa, exponent = value, 0
	while mantissa >= 2 do mantissa = mantissa / 2; exponent = exponent + 1 end
	while mantissa < 1 do mantissa = mantissa * 2; exponent = exponent - 1 end

	local biased = exponent + 1023
	local frac52
	if biased <= 0 then
		-- Denormal: value = frac52 * 2^-1074.
		local scaled = mantissa
		for _ = 1, exponent + 1074 do scaled = scaled * 2 end
		frac52 = scaled
		biased = 0
	else
		-- mantissa - 1 has at most 52 fractional bits; the product is exact.
		frac52 = (mantissa - 1) * 2 ^ 52
	end
	local lo = frac52 % 4294967296
	local hi = floor(frac52 / 4294967296)
	return string.char(
		lo % 256, floor(lo / 256) % 256, floor(lo / 65536) % 256, floor(lo / 16777216) % 256,
		hi % 256, floor(hi / 256) % 256, floor(hi / 65536) % 16 + (biased % 16) * 16,
		floor(biased / 16) + sign)
end

--- One proto, recursively.  `pool` maps string -> 1-based pool index.
local function writeProto(out, proto, pool, debug)
	local upvalueCount = #proto.uvdesc
	local constantCount = proto.nk
	local codeCount = proto.ncode
	if proto.numparams > MAX_U8 or proto.framesize > MAX_U8 then
		error("serialize: proto header does not fit its byte fields", 0)
	end
	if upvalueCount > MAX_U16 or constantCount > MAX_U16 then
		error("serialize: too many upvalues or constants", 0)
	end
	writeByte(out, proto.numparams)
	writeByte(out, proto.isvararg)
	writeByte(out, proto.framesize)
	writeU16(out, upvalueCount)
	writeU16(out, constantCount)
	writeU32(out, codeCount)

	for i = 1, upvalueCount do
		local desc = proto.uvdesc[i]
		writeU16(out, desc >= 0 and desc or desc + 65536)
	end
	for i = 1, constantCount do
		local tag = proto.kt[i]
		writeByte(out, tag)
		if tag == 3 then
			out[#out + 1] = f64bytes(proto.k[i])
		elseif tag == 4 then
			local index = pool[proto.k[i]]
			if not index then error("serialize: string missing from the pool", 0) end
			writeU16(out, index)
		elseif tag == 5 then
			writeProto(out, proto.k[i], pool, debug)
		end
	end
	for pc = 1, codeCount do writeU32(out, proto.code[pc]) end

	if not debug then return end
	local pc, previousLine, previousCol = 1, 0, 0
	while pc <= codeCount do
		local line, col = proto.lines[pc] or 0, proto.cols[pc] or 0
		local last = pc
		while last < codeCount
			and (proto.lines[last + 1] or 0) == line
			and (proto.cols[last + 1] or 0) == col do
			last = last + 1
		end
		writeVarint(out, last - pc + 1)
		writeZigzag(out, line - previousLine)
		writeZigzag(out, col - previousCol)
		previousLine, previousCol = line, col
		pc = last + 1
	end
end

--- Every string constant of the tree, once, in serialization order.
local function collectStrings(proto, pool, list)
	for i = 1, proto.nk do
		local value = proto.k[i]
		local tag = proto.kt[i]
		if tag == 4 then
			if not pool[value] then
				pool[value] = #list + 1
				list[#list + 1] = value
			end
		elseif tag == 5 then
			collectStrings(value, pool, list)
		end
	end
end

--- Serializes a complete, loadable ljb4 image.  `opts.debug == false` strips
--- the source-position runs (embedded images).
---@param opts? { debug?: boolean }
---@return string
local function bytecode(proto, opts)
	local debug = not opts or opts.debug ~= false
	local pool, list = {}, {}
	collectStrings(proto, pool, list)
	if #list > MAX_U16 then error("serialize: too many distinct strings", 0) end
	local out = { "ljb4", string.char(debug and 1 or 0) }
	writeU16(out, #list)
	for i = 1, #list do
		local s = list[i]
		if #s > MAX_U16 then error("serialize: string constant too long", 0) end
		writeU16(out, #s)
		out[#out + 1] = s
	end
	writeProto(out, proto, pool, debug)
	return table.concat(out)
end

--- Attaches the image methods to the Proto class.
local function attach(ProtoClass)
	function ProtoClass:bytecode(opts) return bytecode(self, opts) end
end

return { attach = attach, f64bytes = f64bytes }
