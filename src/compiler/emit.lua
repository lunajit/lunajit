-- The Proto builder: instruction encoding, constant interning, jump patching
-- and source marks.  Every opcode name, operand width and operand kind comes
-- from src/ops.lua, the single source of truth; this module never spells an
-- opcode number.
--
-- A word is `op:8 a:8 b:8 c:8` (ABC) or `op:8 a:8 d:16` (AD).  The ops table
-- marks AD entries with a `d` mode and no `c` mode.  Constants are indexed
-- 1..nk; `k[i]` is the value and `kt[i]` its serialization tag.
---
---@module "lj.compiler.emit"

local ops = require("lj.ops")

--- opcode name -> { idx = 0-based opcode, ad = true when the word is op:8 a:8 d:16 }
local OPMAP = {}
for i, op in ipairs(ops) do
	OPMAP[op.name] = { idx = i - 1, ad = op.d ~= nil }
end

-- Constant tags, matching the ljb4 constant encoding in src/ops.lua.
local T_NIL, T_FALSE, T_TRUE, T_NUM, T_STR, T_PROTO = 0, 1, 2, 3, 4, 5

-- Lua table keys cannot tell NaN from NaN or -0.0 from 0.0; the string forms
-- of those numbers are legal constants, so the sentinels must not be strings.
local NAN_KEY, NEG_ZERO_KEY = {}, {}
local NIL_KEY, TRUE_KEY, FALSE_KEY = {}, {}, {}

--- The interning key for a constant value.
local function constKey(value)
	if value == nil then return NIL_KEY end
	local valueType = type(value)
	if valueType == "boolean" then return value and TRUE_KEY or FALSE_KEY end
	if valueType == "number" and not (value > 0 or value < 0) then
		local reciprocal = 1 / value
		if not (reciprocal > 0 or reciprocal < 0) then return NAN_KEY end
		if reciprocal < 0 then return NEG_ZERO_KEY end
	end
	return value
end

local Proto = {}
Proto.__index = Proto

function Proto.new()
	return setmetatable({
		code = {}, lines = {}, cols = {}, ncode = 0,
		k = {}, kt = {}, nk = 0, kmap = {},
		numparams = 0, isvararg = 0, framesize = 0, uvdesc = {},
		markLine = 0, markCol = 0,
	}, Proto)
end

--- Records the source position of every instruction emitted until the next
--- mark.  (0, 0) means "no information".
function Proto:mark(line, col)
	self.markLine, self.markCol = line, col
end

--- Appends one instruction.  `a` is R[a] or an operand depending on the op;
--- for ABC ops `b` and `c` are the two bytes, for AD ops `c` is the 16-bit
-- d operand and `b` is unused.
---@return integer pc  the 1-based position of the new instruction
function Proto:emit(name, a, b, c)
	local spec = OPMAP[name]
	if not spec then error("emit: unknown opcode '" .. tostring(name) .. "'", 0) end
	local n = self.ncode + 1
	if spec.ad then
		self.code[n] = spec.idx + (a or 0) * 256 + (c or 0) * 65536
	else
		self.code[n] = spec.idx + (a or 0) * 256 + (b or 0) * 65536 + (c or 0) * 16777216
	end
	self.lines[n], self.cols[n] = self.markLine, self.markCol
	self.ncode = n
	return n
end

-- Field accessors; used by patches and the disassembler.
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor = rawmath.floor

function Proto:getOp(pc) return self.code[pc] % 256 end
function Proto:getA(pc) return floor(self.code[pc] / 256) % 256 end
function Proto:getB(pc) return floor(self.code[pc] / 65536) % 256 end
function Proto:getC(pc) return floor(self.code[pc] / 16777216) end
function Proto:getD(pc) return floor(self.code[pc] / 65536) end

function Proto:patchA(pc, a)
	local w = self.code[pc]
	self.code[pc] = w % 256 + a * 256 + (w - w % 65536)
end

function Proto:patchC(pc, c)
	local w = self.code[pc]
	self.code[pc] = w % 16777216 + c * 16777216
end

function Proto:patchB(pc, b)
	local w = self.code[pc]
	self.code[pc] = w % 65536 + b * 65536 + (w - w % 16777216)
end

function Proto:patchD(pc, d)
	local w = self.code[pc]
	self.code[pc] = w % 65536 + d * 65536
end

--- Points the jump at `pc` to instruction `target` (1-based; `ncode + 1` is
--- one past the end and only valid when an instruction is emitted there).
function Proto:patchJump(pc, target)
	local d = target - pc - 1 + 0x8000
	if d < 0 or d > 0xFFFF then
		error("codegen: jump out of range", 0)
	end
	local w = self.code[pc]
	self.code[pc] = w % 65536 + d * 65536
end

--- The target instruction index of the jump at `pc`.
function Proto:jumpTarget(pc)
	return pc + 1 + self:getD(pc) - 0x8000
end

--- Interns `value` (nil, boolean, number, string or Proto) and returns its
--- 1-based constant index.  Equal numbers, strings, booleans and nil share one
--- index, as do identical protos.
function Proto:addConst(value)
	local key = constKey(value)
	local index = self.kmap[key]
	if index then return index end
	index = self.nk + 1
	self.nk = index
	self.k[index] = value
	local valueType = type(value)
	if value == nil then self.kt[index] = T_NIL
	elseif valueType == "boolean" then self.kt[index] = value and T_TRUE or T_FALSE
	elseif valueType == "number" then self.kt[index] = T_NUM
	elseif valueType == "string" then self.kt[index] = T_STR
	elseif valueType == "table" then self.kt[index] = T_PROTO
	else error("emit: cannot intern a " .. valueType, 0) end
	self.kmap[key] = index
	return index
end

--- Interns a nested Proto constant.
function Proto:addProto(sub)
	return self:addConst(sub)
end

--- The constant tag of index `i` (see the T_* values above).
function Proto:constTag(i) return self.kt[i] end

return Proto
