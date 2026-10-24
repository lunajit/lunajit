-- An instruction lives in the table's array part -- [1] op [2] a [3] b [4] c --
-- so emitting one never touches a hash part.
--
-- It encodes to a fixed 4 bytes: op, a, b, c.  A WIDE op (LOADK, JMP, JF,
-- CLOSURE, FPREP, FLOOP, FFLOOP) instead puts b in a little-endian 16-bit
-- field over bytes 3-4, signed for the five jumps.
--
-- Constant indexes are 1-based, and index 0 always reads back as nil, so
-- `LOADK dst, 0` is the nil load and no LOADNIL op exists.
---
---@alias lj.Instruction { [1]: number, [2]: number, [3]: number, [4]: number }

local bit = require("bit")
-- Only LuaJIT's ffi has cdef; the pure-Lua float encoder covers lj's own ffi.
local hasFfi, ffi = pcall(require, "ffi")
hasFfi = hasFfi and type(ffi.cdef) == "function"
if hasFfi then
	ffi.cdef("typedef union { double d; uint8_t b[8]; } dbl_u;")
end

-- Captured at load time: user code can shadow math.floor while the compiler is
-- running (jit.compile of source), and the encoded bytes must not change.
local floor = math.floor

-- ============================================================================
-- Opcodes
-- ============================================================================

local Op = {
	MOVE    = 0,  -- R[a] = R[b]
	LOADK   = 1,  -- R[a] = K[b]                        (WIDE)
	GETTAB  = 2,  -- R[a] = R[b][R[c]]
	SETTAB  = 3,  -- R[a][R[b]] = R[c]
	GETFIELD = 4, -- R[a] = R[b][K[c]]
	SETFIELD = 5, -- R[a][K[c]] = R[b]
	NEWTAB  = 6,  -- R[a] = {}
	LEN     = 7,  -- R[a] = #R[b]
	NOT     = 8,  -- R[a] = not R[b]
	UNM     = 9,  -- R[a] = -R[b]
	BNOT    = 10, -- R[a] = ~R[b]
	ADD     = 11, -- R[a] = R[b] + R[c]
	SUB     = 12,
	MUL     = 13,
	DIV     = 14,
	IDIV    = 15,
	MOD     = 16,
	POW     = 17,
	BAND    = 18,
	BOR     = 19,
	BXOR    = 20,
	SHL     = 21,
	SHR     = 22, -- logical right shift
	SAR     = 23, -- arithmetic right shift
	CONCAT  = 24, -- R[a] = R[b] .. R[c]
	EQ      = 25, -- R[a] = R[b] == R[c]
	LT      = 26, -- R[a] = R[b] < R[c]
	LE      = 27, -- R[a] = R[b] <= R[c]
	JMP     = 28, -- pc += b                             (WIDE, signed)
	JF      = 29, -- if not R[a] then pc += b            (WIDE, signed)
	CALL    = 30, -- R[a],... = R[a](R[a+1]..R[a+b-1]); b/c biased, see :call
	RET     = 31, -- return R[a]..R[a+b-2]; b biased, see :ret
	CLOSURE = 32, -- R[a] = closure(K[b])                (WIDE)
	GETUPV  = 33, -- R[a] = upvalue[b]
	SETUPV  = 34, -- upvalue[a] = R[b]
	CLOSE   = 35, -- close every open upvalue pointing at R[a] or above
	VARARG  = 36, -- R[a],... = ...; b biased, see :vararg
	SETLIST = 37, -- R[a][R[c] + i] = R[b + i] for every value up to the stack top
	FPREP   = 38, -- numeric-for entry: if R[a] crosses limit R[a+1] (step R[a+2]), pc += b  (WIDE, signed)
	FLOOP   = 39, -- R[a] += R[a+2]; while R[a] has not crossed R[a+1], pc += b  (WIDE, signed)
	ADDK    = 40, -- R[a] = R[b] + K[c]
	SUBK    = 41, -- R[a] = R[b] - K[c]
	MULK    = 42, -- R[a] = R[b] * K[c]
	FFLOOP  = 43, -- FLOOP for a body that cannot write R[a..a+2], so the
	              -- interpreter skips its per-iteration type checks  (WIDE, signed)
	MODK    = 44, -- R[a] = R[b] %% K[c]
	SELF    = 45, -- R[a] = R[b][K[c]]; R[a+1] = R[b]   (a method call's two halves)
	SETLISTK = 46, -- R[a][1..c] = R[b..b+c-1], a known count (table literal prefix)
	NEWREC  = 47, -- R[a+1] = record(R[a], R[a+2..a+1+b], K[c])  (see Proto:newRecord)
}

--- Ops whose b operand is a 16-bit field spanning encoded bytes 3-4.
local WIDE = {
	[Op.LOADK] = true,
	[Op.JMP] = true,
	[Op.JF] = true,
	[Op.FPREP] = true,
	[Op.FLOOP] = true,
	[Op.FFLOOP] = true,
	[Op.CLOSURE] = true,
}

local OP_NAMES = {}
for name, code in pairs(Op) do OP_NAMES[code] = name end

---@class lj.Proto  compiled bytecode for a function or top-level chunk
---@field constants any[]
---@field ops lj.Instruction[]
---@field opCount number
---@field numParams number
---@field hasVararg boolean
---@field numRegs? number  registers the chunk can touch (0 = unknown, VM clears all)
---@field upvalues number[]  positive = enclosing register, negative = enclosing upvalue index
local Proto = {}
Proto.__index = Proto

Proto.Op = Op
Proto.WIDE = WIDE

---@param constants? any[]
function Proto.new(constants)
	return setmetatable({ ops = {}, constants = constants or {}, opCount = 0, lines = {}, cols = {} }, Proto)
end

-- ============================================================================
-- Emitters
-- ============================================================================

---@private
function Proto:emit(op, a, b, c)
	local path = self.opCount + 1
	self.opCount = path
	self.ops[path] = { op, a or 0, b or 0, c or 0 }
	-- The source position most recently set with :mark applies to every op
	-- emitted until the next mark; 0,0 means no information.
	self.lines[path] = self.markLine or 0
	self.cols[path] = self.markCol or 0
	return self
end

--- Records the source position subsequently emitted ops belong to.
---@param line integer
---@param col integer
function Proto:mark(line, col)
	self.markLine, self.markCol = line, col
	return self
end

--- R[dst] = R[src]
---
--- A move onto itself is dropped rather than emitted: callers copy a value into
--- the register they were asked to fill without always knowing it is already
--- there, and applyPatches records absolute op indexes, so an emitted-then-
--- dropped instruction would never get one.
function Proto:move(dst, src)
	if dst == src then return self end
	return self:emit(Op.MOVE, dst, src)
end

--- R[dst] = K[idx]  (idx 0 loads nil)
function Proto:loadConstant(dst, idx) return self:emit(Op.LOADK, dst, idx) end

--- R[dst] = nil
function Proto:loadNil(dst) return self:emit(Op.LOADK, dst, 0) end

--- R[dst] = R[tbl][R[key]]
function Proto:getTable(dst, tbl, key) return self:emit(Op.GETTAB, dst, tbl, key) end

--- R[tbl][R[key]] = R[val]
function Proto:setTable(tbl, key, val) return self:emit(Op.SETTAB, tbl, key, val) end

--- R[dst] = R[tbl][K[k]]  (k must be 1..255)
function Proto:getFieldConst(dst, tbl, k) return self:emit(Op.GETFIELD, dst, tbl, k) end

--- R[tbl][K[k]] = R[val]  (k must be 1..255)
function Proto:setFieldConst(tbl, val, k) return self:emit(Op.SETFIELD, tbl, val, k) end

--- R[dst] = R[tbl][K[k]] and R[dst+1] = R[tbl]  (k must be 1..255)
---
--- Both halves of a method call in one instruction: the method in the call's
--- base register and the receiver in the slot after it.  The receiver is the
--- table itself, not the result of the lookup, so a method reached through
--- __index still receives the original object as self.
function Proto:selfGet(dst, tbl, k) return self:emit(Op.SELF, dst, tbl, k) end

--- R[dst] = {}, with room for `asize` array entries and `hsize` hash entries.
--- Both fields are one byte; a larger table is hinted at 255 and grows.
function Proto:newTableSized(dst, asize, hsize)
	return self:emit(Op.NEWTAB, dst, math.min(asize, 255), math.min(hsize, 255))
end

--- R[dst] = {} with no size hint.
function Proto:newTable(dst) return self:emit(Op.NEWTAB, dst, 0, 0) end

--- R[dst] = #R[src]
function Proto:length(dst, src) return self:emit(Op.LEN, dst, src) end

--- R[dst] = not R[src]
function Proto:logicalNot(dst, src) return self:emit(Op.NOT, dst, src) end

--- R[dst] = -R[src]
function Proto:unm(dst, src) return self:emit(Op.UNM, dst, src) end

--- R[dst] = ~R[src]
function Proto:bnot(dst, src) return self:emit(Op.BNOT, dst, src) end

--- Defines one emit method per name -> opcode pair.  `constantOperand` selects
--- the R[a] <op> K[k] form, whose last operand is a constant index rather than
--- a register.
local function defineOps(methodOps, constantOperand)
	for methodName, op in pairs(methodOps) do
		if constantOperand then
			--- R[dst] = R[src] <op> K[k]  (k must be 1..255)
			Proto[methodName] = function(self, dst, src, k) return self:emit(op, dst, src, k) end
		else
			--- R[dst] = R[a] <op> R[b]
			Proto[methodName] = function(self, dst, a, b) return self:emit(op, dst, a, b) end
		end
	end
end

defineOps({
	add = Op.ADD, sub = Op.SUB, mul = Op.MUL, div = Op.DIV, idiv = Op.IDIV,
	mod = Op.MOD, pow = Op.POW, band = Op.BAND, bor = Op.BOR, bxor = Op.BXOR,
	shl = Op.SHL, shr = Op.SHR, sar = Op.SAR, concat = Op.CONCAT,
	equals = Op.EQ, lessThan = Op.LT, lessEqual = Op.LE,
})

-- Constant-operand arithmetic, so a hot loop never re-loads the constant.
defineOps({ addK = Op.ADDK, subK = Op.SUBK, mulK = Op.MULK, modK = Op.MODK }, true)

--- pc += offset
function Proto:jmp(offset) return self:emit(Op.JMP, 0, offset) end

--- Numeric-for entry: R[a] is the counter, R[a+1] the limit, R[a+2] the step;
--- skip the body (pc += offset) when the range is empty.
function Proto:fprep(a, offset) return self:emit(Op.FPREP, a, offset) end

--- Numeric-for step: R[a] += R[a+2] and loop back (pc += offset) while the
--- limit R[a+1] has not been crossed.
function Proto:floop(a, offset) return self:emit(Op.FLOOP, a, offset) end

--- FLOOP for a body that cannot write the loop state (see vm/interp.c).
function Proto:ffloop(a, offset) return self:emit(Op.FFLOOP, a, offset) end

--- if not R[cond] then pc += offset end
function Proto:jmpIfFalse(cond, offset) return self:emit(Op.JF, cond, offset) end

--- R[base], ... = R[base](R[base+1], ..., R[base+nargs])
---@param base number   function register, also the first result register
---@param nargs number  argument count, or -1 for "everything up to the stack top"
---@param nres number   result count, or -1 for "all results" (sets the stack top)
function Proto:call(base, nargs, nres) return self:emit(Op.CALL, base, nargs + 1, nres + 1) end

--- return R[base], ..., R[base+n-1]
---@param base number
---@param n number  value count, or -1 for "everything up to the stack top"
function Proto:ret(base, n) return self:emit(Op.RET, base, n + 1) end

--- R[dst] = closure(K[idx])
function Proto:closure(dst, idx) return self:emit(Op.CLOSURE, dst, idx) end

--- R[dst] = upvalue[idx]
function Proto:getUpval(dst, idx) return self:emit(Op.GETUPV, dst, idx) end

--- upvalue[idx] = R[src]
function Proto:setUpval(idx, src) return self:emit(Op.SETUPV, idx, src) end

--- Close every open upvalue pointing at R[reg] or a higher register.
function Proto:closeUpval(reg) return self:emit(Op.CLOSE, reg) end

--- R[dst], ... = ...
---@param dst number
---@param n number  wanted count, -1 for "all" (sets the stack top), 0 to pack them into a table
function Proto:vararg(dst, n) return self:emit(Op.VARARG, dst, n + 1) end

--- R[tbl][1..n] = R[src..src+n-1]: the positional prefix of a table literal,
--- whose count the compiler knows and whose array slots NEWTAB reserved.
function Proto:setListK(tbl, src, n) return self:emit(Op.SETLISTK, tbl, src, n) end

--- The record `R[dst] { name = v, ... }` into R[dst + 1]: field values in
--- R[dst+2..dst+1+n], their names in K[k..k+n-1].  The record lands one slot
--- above the callee, where a call's single argument belongs, so an ordinary
--- CALL follows unchanged (see newRecord in vm/cdata.c).
function Proto:newRecord(dst, n, k) return self:emit(Op.NEWREC, dst, n, k) end

--- Append every value from R[src] up to the stack top to the table in R[tbl],
--- starting at the integer index held in R[idx].
---@param tbl number
---@param src number
---@param idx number
function Proto:setList(tbl, src, idx) return self:emit(Op.SETLIST, tbl, src, idx) end

-- ============================================================================
-- Lua-source dump (Proto:dump)
-- ============================================================================

local function dumpValue(value, out)
	if value == nil then
		out[#out + 1] = 'nil'
	elseif type(value) == 'boolean' then
		out[#out + 1] = value and 'true' or 'false'
	elseif type(value) == 'number' then
		out[#out + 1] = tostring(value)
	elseif type(value) == 'string' then
		out[#out + 1] = string.format('%q', value)
	elseif value.ops then
		out[#out + 1] = dumpProto(value)
	else
		error('cannot serialize ' .. type(value))
	end
end

local function dumpProto(proto)
	local out = {}
	local constants = proto.constants
	out[#out + 1] = '{constants={'
	for i = 1, #constants do
		if i > 1 then out[#out + 1] = ',' end
		dumpValue(constants[i], out)
	end
	out[#out + 1] = '},ops={'
	for i, ins in ipairs(proto.ops) do
		if i > 1 then out[#out + 1] = ',' end
		out[#out + 1] = '{' .. ins[1] .. ',' .. ins[2] .. ',' .. ins[3] .. ',' .. ins[4] .. '}'
	end
	out[#out + 1] = '},opCount=' .. proto.opCount .. ',numParams=' .. (proto.numParams or 0)
	out[#out + 1] = ',hasVararg=' .. tostring(proto.hasVararg or false)
	out[#out + 1] = ',numRegs=' .. (proto.numRegs or 0)
	if proto.lines then
		out[#out + 1] = ',lines={' .. table.concat(proto.lines, ',') .. '}'
	end
	if proto.cols then
		out[#out + 1] = ',cols={' .. table.concat(proto.cols, ',') .. '}'
	end
	if proto.upvalues and #proto.upvalues > 0 then
		out[#out + 1] = ',upvalues={' .. table.concat(proto.upvalues, ',') .. '}'
	end
	out[#out + 1] = '}'
	return table.concat(out)
end

---@return string
function Proto:dump()
	return 'return ' .. dumpProto(self)
end

-- ============================================================================
-- Listings (Proto:disasm)
-- ============================================================================

---@param value any
---@return string
local function constantText(value)
	if type(value) == "string" then return string.format("%q", value) end
	return tostring(value)
end

--- One line of the listing, with whatever a constant operand names appended.
---@param proto lj.Proto
---@param path number
---@return string
local function disasmLine(proto, path)
	local ins = proto.ops[path]
	local op = ins[1]
	local line = string.format("  %4d  %-8s %3d %5d %3d", path, OP_NAMES[op] or "?", ins[2], ins[3], ins[4])
	if op == Op.LOADK or op == Op.CLOSURE then
		return line .. "  ; " .. constantText(proto.constants[ins[3]])
	elseif op == Op.NEWREC then
		local names = {}
		for i = 0, ins[3] - 1 do names[#names + 1] = tostring(proto.constants[ins[4] + i]) end
		return line .. "  ; " .. table.concat(names, ", ")
	elseif op == Op.GETFIELD or op == Op.SETFIELD or op == Op.SELF then
		return line .. "  ; " .. constantText(proto.constants[ins[4]])
	elseif op == Op.JMP or op == Op.JF then
		return line .. "  ; -> " .. (path + 1 + ins[3])
	end
	return line
end

--- Human-readable listing, for debugging the compiler.
---@return string
function Proto:disasm(name)
	local chunkName = name or "main"
	local out = { chunkName .. ": " .. (self.numParams or 0) .. " params, "
		.. #(self.upvalues or {}) .. " upvals" }
	for path = 1, self.opCount do
		out[#out + 1] = disasmLine(self, path)
	end
	for i, constant in ipairs(self.constants) do
		if type(constant) == "table" and constant.ops then
			out[#out + 1] = constant:disasm(chunkName .. "/" .. i)
		end
	end
	return table.concat(out, "\n")
end

-- ============================================================================
-- ljbc images (Proto:serialize / Proto:bytecode)
-- ============================================================================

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
	if value == math.huge then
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
---   const := u8 tag  -- 0 nil, 1 false, 2 true, 3 f64, 4 string (u16 len), 5 proto
---   debug := run*       -- until nops ops are covered
---   run   := leb128 count, zigzag-leb128 dline, zigzag-leb128 dcol
---
--- A debug run covers a maximal stretch of ops sharing a source position; 0,0
--- means no information.
local function writeProto(out, proto)
	writeByte(out, proto.numParams or 0)
	writeByte(out, proto.hasVararg and 1 or 0)
	writeByte(out, proto.numRegs or 0)
	writeU16(out, #(proto.upvalues or {}))
	writeU16(out, #(proto.constants or {}))
	writeU16(out, proto.opCount or 0)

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
			writeU16(out, #constant)
			out[#out + 1] = constant
		elseif constantType == "table" and constant.ops then
			writeByte(out, 5)
			writeProto(out, constant)
		else
			writeByte(out, 0)
		end
	end

	for path = 1, proto.opCount do
		local ins = proto.ops[path]
		writeByte(out, ins[1])
		writeByte(out, ins[2])
		if WIDE[ins[1]] then
			writeU16(out, ins[3])
		else
			writeByte(out, ins[3])
			writeByte(out, ins[4])
		end
	end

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

---@return string
function Proto:serialize()
	local out = {}
	writeProto(out, self)
	return table.concat(out)
end

--- Serialize to a complete, loadable ljbc image.  The magic carries a format
--- version, so an image from an older build fails loudly instead of being
--- misread.
---@return string
function Proto:bytecode()
	return "ljb2" .. self:serialize()
end

---@param str string
---@return lj.Proto?
---@return string? err
function Proto.load(str)
	local fn, err = load(str, '=proto')
	if not fn then return nil, err end
	local ok, value = pcall(fn)
	if not ok then return nil, value end
	return setmetatable(value, Proto)
end

return Proto
