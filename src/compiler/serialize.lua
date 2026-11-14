-- ljbc wire format: Proto:serialize() (body), Proto:bytecode() (magic +
-- body), and Proto.load(source).  The format is documented at writeProto.
---
---@module "lj.compiler.serialize"

local bit = require("bit")
local Proto = require("lj.compiler.opcodes")
local MAX_REGISTERS = require("lj.compiler.context").MAX_REGISTERS
local WIDE = Proto.WIDE

-- The wire format stores these counts in fixed-width fields.  Check before
-- writing so an oversized chunk fails with a compiler limit error instead of
-- emitting a truncated image that the loader (or a register operand) then
-- misreads.
local MAX_U8 = 0xFF
local MAX_U16 = 0xFFFF

-- This is a capability test for the cdef fast path, not a runtime marker:
-- lj's compat front-end exposes ffi.cdef too (when LJ_FFI_COMPAT is enabled,
-- the default), so both runtimes normally take this path.  Runtime detection
-- is `type(lj) == "table"` (the lj-only global).
local hasFfi, ffi = pcall(require, "ffi")
hasFfi = hasFfi and type(ffi.cdef) == "function"
if hasFfi then
	ffi.cdef("typedef union { double d; uint8_t b[8]; } dbl_u;")
end

-- Captured at load time from the table the standard library stashed before any
-- user code ran: user code can shadow math.floor while the compiler is running
-- (compiling source at run time), and the encoded bytes must not change.
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor = rawmath.floor

--- Appends a byte.
local function writeByte(out, value)
	out[#out + 1] = string.char(value % 256)
end

--- Appends a little-endian u16.
local function writeU16(out, value)
	out[#out + 1] = string.char(value % 256, floor(value / 256) % 256)
end

--- Unsigned LEB128: 7 bits per byte, high bit set on every byte but the last.
local function writeVarint(out, value)
	while value >= 0x80 do
		out[#out + 1] = string.char(bit.bor(value % 128, 0x80))
		value = bit.rshift(value, 7)
	end
	out[#out + 1] = string.char(value)
end

--- Zigzag then LEB128: a delta either way maps to a small unsigned number.
local function writeZigzag(out, value)
	writeVarint(out, value >= 0 and value * 2 or -value * 2 - 1)
end

--- Little-endian IEEE-754 encoding of `value`, without ffi.
local function f64bytes(value)
	local sign = 0
	-- lj's ==/~= compare raw Value bits, so the usual NaN (`v ~= v`) and zero
	-- (`v == 0`) tests do not work when this runs on the VM; compare
	-- numerically instead.
	if not (value > 0 or value <= 0) then
		-- NaN: the canonical quiet NaN x86 0/0 produces.
		return string.char(0, 0, 0, 0, 0, 0, 0xF8, 0x7F)
	end
	if value <= 0 and value >= 0 then
		if 1 / value < 0 then sign = 0x80 end
		return string.char(0, 0, 0, 0, 0, 0, 0, sign)
	end
	if value < 0 then sign = 0x80 value = -value end
	if value == 1 / 0 then
		return string.char(0, 0, 0, 0, 0, 0, 0xF0, 0x7F + sign)
	end

	-- frexp: value = mantissa * 2^exponent with the mantissa in [0.5, 1)
	local mantissa, exponent = value, 0
	while mantissa >= 1 do mantissa = mantissa / 2 exponent = exponent + 1 end
	while mantissa < 0.5 do mantissa = mantissa * 2 exponent = exponent - 1 end

	local biasedExponent = exponent + 1022
	-- Denormals flush to zero.
	if biasedExponent <= 0 then return string.char(0, 0, 0, 0, 0, 0, 0, sign) end

	local fraction = mantissa * 2 - 1
	local hi = floor(fraction * 2 ^ 20)
	local lo = floor((fraction * 2 ^ 20 - hi) * 2 ^ 32 + 0.5)
	if lo == 2 ^ 32 then lo = 0 hi = hi + 1 end

	return string.char(
		lo % 256, floor(lo / 256) % 256, floor(lo / 65536) % 256, floor(lo / 16777216) % 256,
		hi % 256, floor(hi / 256) % 256,
		floor(hi / 65536) % 16 + (biasedExponent % 16) * 16,
		floor(biasedExponent / 16) + sign
	)
end

local writeF64
if hasFfi then
	writeF64 = function(out, value)
		local packed = ffi.new("dbl_u")
		packed.d = value
		out[#out + 1] = ffi.string(packed.b, 8)
	end
else
	writeF64 = function(out, value) out[#out + 1] = f64bytes(value) end
end

--- The ljbc wire format, without the leading magic:
---
---   proto := u8 numParams, u8 hasVararg, u8 numRegs,
---            u16 nupvals, u16 nconsts, u16 nops,
---            nupvals * i16, nconsts * const, nops * 4 bytes, runs(debug)
---   const := u8 tag  -- 0 nil, 1 false, 2 true, 3 f64, 4 string, 5 proto
---   debug := run*       -- until nops ops are covered, omitted when stripped
---   run   := leb128 count, zigzag-leb128 dline, zigzag-leb128 dcol
---
--- A debug run covers a maximal stretch of ops sharing a source position; 0,0
--- means no information.
---
--- The `ljb2` body keeps string constants inline (tag 4 followed by a u16
--- length and the bytes).  An `ljb3` image (see Proto:bytecode) carries one
--- image-wide string table and tag 4 is then a u16 index into it, so repeated
--- field names and module names are stored once.  `opts` is nil for the
--- legacy body, else { pool = string->index, debug = boolean }.
---
--- Every fixed-width field is range-checked before it is written: a string
--- constant or count that does not fit its u16 (or numParams/numRegs in a u8)
--- raises a `serialize:` limit error, so an oversized chunk can never produce
--- a truncated image that the loader misreads.
local function writeProto(out, proto, opts)
	local numParams = proto.numParams or 0
	local numRegs = proto.numRegs or 0
	local upvalueCount = #(proto.upvalues or {})
	local constantCount = #(proto.constants or {})
	local opCount = proto.opCount or 0
	-- numParams/numRegs are u8 and a register operand is a byte.  The compiler
	-- caps frames at MAX_REGISTERS; a hand-built proto may not, so reject it
	-- here too rather than wrap R[256] onto R[0].
	if numParams > MAX_U8 then error("serialize: too many parameters (" .. numParams .. ")", 0) end
	if numRegs > MAX_REGISTERS then
		error("serialize: too many registers (" .. numRegs .. " > " .. MAX_REGISTERS .. ")", 0)
	end
	if upvalueCount > MAX_U16 then
		error("serialize: too many upvalues (" .. upvalueCount .. ")", 0)
	end
	if constantCount > MAX_U16 then
		error("serialize: too many constants (" .. constantCount .. ")", 0)
	end
	if opCount > MAX_U16 then
		error("serialize: too many instructions (" .. opCount .. ")", 0)
	end
	writeByte(out, numParams)
	writeByte(out, proto.hasVararg and 1 or 0)
	writeByte(out, numRegs)
	writeU16(out, upvalueCount)
	writeU16(out, constantCount)
	writeU16(out, opCount)

	for _, upvalue in ipairs(proto.upvalues or {}) do
		writeU16(out, upvalue)
	end

	for _, constant in ipairs(proto.constants or {}) do
		local constantType = type(constant)
		if constantType == "boolean" then
			writeByte(out, constant and 2 or 1)
		elseif constantType == "number" then
			writeByte(out, 3)
			writeF64(out, constant)
		elseif constantType == "string" then
			writeByte(out, 4)
			if opts then
				local index = opts.pool[constant]
				if not index then error("serialize: string missing from pool", 0) end
				if index < 1 or index > MAX_U16 then error("serialize: string pool index out of range", 0) end
				writeU16(out, index)
			else
				if #constant > MAX_U16 then
					error("serialize: string constant too long (" .. #constant .. " bytes)", 0)
				end
				writeU16(out, #constant)
				out[#out + 1] = constant
			end
		elseif constantType == "table" and constant.ops then
			writeByte(out, 5)
			writeProto(out, constant, opts)
		else
			writeByte(out, 0)
		end
	end

	-- One string.char per instruction: the four encoded bytes are appended
	-- with a single table store instead of one per writeByte call.
	for path = 1, proto.opCount do
		local ins = proto.ops[path]
		local op, a = ins[1], ins[2]
		if WIDE[op] then
			local b = ins[3]
			out[#out + 1] = string.char(op % 256, a % 256, b % 256, floor(b / 256) % 256)
		else
			out[#out + 1] = string.char(op % 256, a % 256, ins[3] % 256, ins[4] % 256)
		end
	end

	-- Embedded images have no user-visible source positions: a stripped image
	-- omits the table entirely (the reader fills zeros).  User bytecode keeps
	-- it so tracebacks point at the source line.
	if opts and opts.debug == false then return end

	-- One run per stretch of ops sharing a position, each a count and the
	-- position as a delta from the previous run's.
	local path, previousLine, previousCol = 1, 0, 0
	local lines, cols = proto.lines, proto.cols
	while path <= proto.opCount do
		local line = lines and lines[path] or 0
		local col = cols and cols[path] or 0
		local last = path
		while last < proto.opCount
			and (lines and lines[last + 1] or 0) == line
			and (cols and cols[last + 1] or 0) == col do
			last = last + 1
		end
		writeVarint(out, last - path + 1)
		writeZigzag(out, line - previousLine)
		writeZigzag(out, col - previousCol)
		previousLine, previousCol = line, col
		path = last + 1
	end
end

--- Collect every string constant in this proto tree, in serialization order.
--- The map doubles as the constant index for the image-wide table.
local function collectStrings(proto, seen, list)
	for _, constant in ipairs(proto.constants or {}) do
		if type(constant) == "string" then
			if not seen[constant] then
				seen[constant] = #list + 1
				list[#list + 1] = constant
			end
		elseif type(constant) == "table" and constant.ops then
			collectStrings(constant, seen, list)
		end
	end
end

--- Attach the image methods to the Proto class.
---@param ProtoClass table
local function attach(ProtoClass)
	---@return string
	function ProtoClass:serialize()
		local out = {}
		writeProto(out, self)
		return table.concat(out)
	end

	--- Serialize to a complete, loadable ljbc image.  The magic carries a
	--- format version, so an image from an older build fails loudly instead of
	--- being misread.
	---
	--- Without options this is the legacy `ljb2` image: inline string constants
	--- and source-position runs after every proto.  Passing options produces
	--- `ljb3`, with one deduplicated string table for the whole image and an
	--- optional debug table:
	---   { debug = false }  strip source positions (embedded bundles)
	---   { debug = true }   keep them
	---@param opts? { debug?: boolean }
	---@return string
	function ProtoClass:bytecode(opts)
		if not opts then return "ljb2" .. self:serialize() end
		local seen, list = {}, {}
		collectStrings(self, seen, list)
		if #list > 0xFFFF then error("serialize: too many distinct strings", 0) end
		local debug = opts.debug ~= false
		local out = {
			"ljb3",
			string.char(debug and 1 or 0),
			string.char(#list % 256, floor(#list / 256) % 256),
		}
		for _, s in ipairs(list) do
			if #s > MAX_U16 then
				error("serialize: string constant too long (" .. #s .. " bytes)", 0)
			end
			writeU16(out, #s)
			out[#out + 1] = s
		end
		writeProto(out, self, { pool = seen, debug = debug })
		return table.concat(out)
	end

	---@param str string
	---@return lj.Proto?
	---@return string? err
	function ProtoClass.load(str)
		local fn, err = load(str, '=proto')
		if not fn then return nil, err end
		local ok, value = pcall(fn)
		if not ok then return nil, value end
		return setmetatable(value, ProtoClass)
	end
end

return { attach = attach }
