-- Instructions are stored as flat 4-element arrays (no named fields) so they
-- live entirely in the table's array part. This avoids hash-part allocation and
-- the per-field hashing cost, which dominated codegen time and GC pressure.
--
-- Slot layout:
--   [1] op
--   [2] a  -- first operand:  dst / cond / upvalue idx
--   [3] b  -- second operand: src / a / const idx / n / off / count
--   [4] c  -- third operand:  b (0 when unused)
--
---@alias lj.Instruction { [1]: number, [2]: number, [3]: number, [4]: number }

local Op = {
	MOVE     = 0,
	LOADK    = 1,
	LOADBOOL = 2,
	LOADNIL  = 3,
	ADD      = 4,
	SUB      = 5,
	MUL      = 6,
	DIV      = 7,
	EQ       = 8,
	LT       = 9,
	NOT      = 10,
	JMP      = 11,
	JF       = 12,
	RETURN   = 13,
	CALL     = 14,
	NEWTABLE = 15,
	SETFIELD = 16,
	GETFIELD = 17,
	SETTABLE = 18,
	GETTABLE = 19,
	CONCAT   = 20,
	UNM      = 21,
	LEN      = 22,
	MOD      = 23,
	POW      = 24,
	BOR      = 25,
	BAND     = 26,
	BXOR     = 27,
	SHL      = 28,
	SHR      = 29,
	VARARG   = 30,
	GETUPVAL = 31,
	SETUPVAL = 32,
	CLOSURE  = 33,
	CLOSE    = 34,
	TFORCALL = 35,
	TFORLOOP = 36,
	-- LuaJIT 3.0 extensions
	IDIV     = 37,
	SAR      = 38,
	BNOT     = 39,
}

---@class lj.Proto  compiled bytecode for a function or top-level chunk
---@field constants any[]
---@field ops lj.Instruction[]
---@field opCount number
---@field numParams number
---@field hasVararg boolean
---@field upvalues number[]  list of outer register numbers (neg = indirect)
---@field maxRegisters number?  highest register slot used (set by analyzeProto)
---@field childProtos lj.Proto[]?  nested protos referenced by CLOSURE
---@field upvalueDescs {reg: number, indirect: boolean}[]?  classified upvalue metadata
---@field varargReg number?  register for named vararg table (...name)
---@field varargName string?  name of the named vararg parameter
local Proto = {}
Proto.__index = Proto

Proto.Op = Op

---@param constants? any[]
function Proto.new(constants)
	return setmetatable({ ops = {}, constants = constants or {}, opCount = 0 }, Proto)
end

---@private
function Proto:emit()
	return self
end

--- R[dst] = R[src]
---@param dst number
---@param src number
function Proto:move(dst, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.MOVE, dst, src, 0 }
	return self
end

--- R[dst] = CONST[idx]
---@param dst number
---@param idx number
function Proto:loadConstant(dst, idx)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LOADK, dst, idx, 0 }
	return self
end

--- R[dst] = val ~= 0
---@param dst number  register
---@param val number  0 for false, 1 for true
function Proto:loadBool(dst, val)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LOADBOOL, dst, val, 0 }
	return self
end

--- R[dst] through R[dst + n - 1] = nil
---@param dst number  first register
---@param n number  count
function Proto:loadNil(dst, n)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LOADNIL, dst, n, 0 }
	return self
end

--- R[dst] = R[a] + R[b]
---@param dst number
---@param a number
---@param b number
function Proto:add(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.ADD, dst, a, b }
	return self
end

--- R[dst] = R[a] - R[b]
---@param dst number
---@param a number
---@param b number
function Proto:sub(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SUB, dst, a, b }
	return self
end

--- R[dst] = R[a] * R[b]
---@param dst number
---@param a number
---@param b number
function Proto:mul(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.MUL, dst, a, b }
	return self
end

--- R[dst] = R[a] / R[b]
---@param dst number
---@param a number
---@param b number
function Proto:div(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.DIV, dst, a, b }
	return self
end

--- R[dst] = R[a] == R[b]
---@param dst number
---@param a number
---@param b number
function Proto:equals(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.EQ, dst, a, b }
	return self
end

--- R[dst] = R[a] < R[b]
---@param dst number
---@param a number
---@param b number
function Proto:lessThan(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LT, dst, a, b }
	return self
end

--- R[dst] = not R[src]
---@param dst number
---@param src number
function Proto:logicalNot(dst, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.NOT, dst, src, 0 }
	return self
end

--- pc += off
---@param offset number
function Proto:jmp(offset)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.JMP, 0, offset, 0 }
	return self
end

--- if falsy R[cond] then pc += off
---@param cond number
---@param offset number
function Proto:jmpIfFalse(cond, offset)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.JF, cond, offset, 0 }
	return self
end

--- return R[val], ..., R[val+count-1]
---@param val number  first return register
---@param count number  number of values
function Proto:ret(val, count)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.RETURN, val, count or 1, 0 }
	return self
end

--- R[dst], ..., R[dst + b - 1] = R[dst](R[dst + 1], ..., R[dst + n - 1])
---@param dst number  function register (also first result)
---@param n number    number of arguments
---@param b number    number of results
function Proto:call(dst, n, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.CALL, dst, n, b }
	return self
end

--- R[dst] = {}
---@param dst number
function Proto:newTable(dst)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.NEWTABLE, dst, 0, 0 }
	return self
end

--- R[dst][K[a]] = R[b]
---@param dst number  table register
---@param a number     constant index for field name
---@param b number     value register
function Proto:setField(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SETFIELD, dst, a, b }
	return self
end

--- R[dst] = R[a][K[b]]
---@param dst number  result register
---@param a number     table register
---@param b number     constant index for field name
function Proto:getField(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.GETFIELD, dst, a, b }
	return self
end

--- R[dst][R[a]] = R[b]
---@param dst number  table register
---@param a number     key register
---@param b number     value register
function Proto:setTable(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SETTABLE, dst, a, b }
	return self
end

--- R[dst] = R[a][R[b]]
---@param dst number  result register
---@param a number     table register
---@param b number     key register
function Proto:getTable(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.GETTABLE, dst, a, b }
	return self
end

--- R[dst] = R[a] .. R[a + 1] .. ... .. R[b]
---@param dst number  result register
---@param a number     first source register
---@param b number     last source register
function Proto:concat(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.CONCAT, dst, a, b }
	return self
end

--- R[dst] = -R[src]
---@param dst number
---@param src number
function Proto:unm(dst, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.UNM, dst, src, 0 }
	return self
end

--- R[dst] = #R[src]
---@param dst number
---@param src number
function Proto:length(dst, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LEN, dst, src, 0 }
	return self
end

--- R[dst] = R[a] % R[b]
---@param dst number
---@param a number
---@param b number
function Proto:mod(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.MOD, dst, a, b }
	return self
end

--- R[dst] = R[a] ^ R[b]
---@param dst number
---@param a number
---@param b number
function Proto:pow(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.POW, dst, a, b }
	return self
end

--- R[dst] = R[a] | R[b]
---@param dst number
---@param a number
---@param b number
function Proto:bor(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.BOR, dst, a, b }
	return self
end

--- R[dst] = R[a] & R[b]
---@param dst number
---@param a number
---@param b number
function Proto:band(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.BAND, dst, a, b }
	return self
end

--- R[dst] = R[a] ~ R[b]
---@param dst number
---@param a number
---@param b number
function Proto:bxor(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.BXOR, dst, a, b }
	return self
end

--- R[dst] = R[a] << R[b]
---@param dst number
---@param a number
---@param b number
function Proto:shl(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SHL, dst, a, b }
	return self
end

--- R[dst] = R[a] >> R[b] (logical)
---@param dst number
---@param a number
---@param b number
function Proto:shr(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SHR, dst, a, b }
	return self
end

--- R[dst] = R[a] ~>> R[b] (arithmetic)
---@param dst number
---@param a number
---@param b number
function Proto:sar(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SAR, dst, a, b }
	return self
end

--- R[dst] = R[a] // R[b] (floor division)
---@param dst number
---@param a number
---@param b number
function Proto:idiv(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.IDIV, dst, a, b }
	return self
end

--- R[dst] = ~R[src] (bitwise not)
---@param dst number
---@param src number
function Proto:bnot(dst, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.BNOT, dst, src, 0 }
	return self
end

--- Copy varargs to R[dst] through R[dst + count - 1]
---@param dst number  first destination register
---@param count number  number of varargs to copy (0 = all)
---@param fixed number  number of fixed expressions before varargs
function Proto:vararg(dst, count, fixed)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.VARARG, dst, count, fixed or 0 }
	return self
end

--- R[dst] = upvalues[idx].value (or outerR[reg] if open)
---@param dst number
---@param idx number  upvalue index into closure's upvalues list
function Proto:getUpval(dst, idx)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.GETUPVAL, dst, idx, 0 }
	return self
end

--- upvalues[idx].value = R[src] (or outerR[reg] = R[src] if open)
---@param idx number  upvalue index into closure's upvalues list
---@param src number
function Proto:setUpval(idx, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SETUPVAL, idx, src, 0 }
	return self
end

--- Create a closure from constant[idx], capturing upvalues
---@param dst number  destination register
---@param idx number   constant index of the sub-Proto
function Proto:closure(dst, idx)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.CLOSURE, dst, idx, 0 }
	return self
end

--- Close the upvalue at upvalues[idx] (copy value from register, mark closed)
---@param idx number  upvalue index into closure's upvalues list
function Proto:closeUpval(idx)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.CLOSE, idx, 0, 0 }
	return self
end

--- R(base+3)..R(base+2+nvars) = R(base)(R(base+1), R(base+2))
---@param base number  register holding iterator function (state at base+1, var at base+2)
---@param nvars number  number of loop variables
function Proto:tforCall(base, nvars)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.TFORCALL, base, nvars, 0 }
	return self
end

--- if R(base+3) ~= nil then R(base+2) = R(base+3); pc += offset end
---@param base number  same base as TFORCALL
---@param offset number  jump offset (negative to loop back)
function Proto:tforLoop(base, offset)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.TFORLOOP, base, offset, 0 }
	return self
end

---@param v any
---@param out string[]
local function write(v, out)
	if v == nil then
		out[#out + 1] = 'nil'
	elseif type(v) == 'boolean' then
		out[#out + 1] = v and 'true' or 'false'
	elseif type(v) == 'number' then
		out[#out + 1] = tostring(v)
	elseif type(v) == 'string' then
		out[#out + 1] = string.format('%q', v)
	elseif v.ops then
		local c = v.constants
		out[#out + 1] = '{constants={'
		for i = 1, #c do
			if i > 1 then out[#out + 1] = ',' end
			write(c[i], out)
		end
		out[#out + 1] = '},ops={'
		for i, ins in ipairs(v.ops) do
			if i > 1 then out[#out + 1] = ',' end
			out[#out + 1] = '{' .. ins[1] .. ',' .. ins[2] .. ',' .. ins[3] .. ',' .. ins[4] .. '}'
		end
		out[#out + 1] = '},opCount=' .. v.opCount .. ',numParams=' .. (v.numParams or 0)
		out[#out + 1] = ',hasVararg=' .. tostring(v.hasVararg or false)
		if v.upvalues and #v.upvalues > 0 then
			out[#out + 1] = ',upvalues={' .. table.concat(v.upvalues, ',') .. '}'
		end
		if v.maxRegisters then
			out[#out + 1] = ',maxRegisters=' .. v.maxRegisters
		end
		out[#out + 1] = '}'
	else
		error('cannot serialize ' .. type(v))
	end
end

---@return string
function Proto:dump()
	local out = { 'return ' }
	write(self, out)
	return table.concat(out)
end

---@param str string
---@return lj.Proto?
---@return string? err
function Proto.load(str)
	local fn, err = load(str, '=proto')
	if not fn then return nil, err end
	local ok, val = pcall(fn)
	if not ok then return nil, val end
	return setmetatable(val, Proto)
end

return Proto
