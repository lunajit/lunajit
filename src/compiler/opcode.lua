---@class lj.Instruction.Base
---@field op number

---@class lj.Instruction.DstIdx: lj.Instruction.Base
---@field dst number
---@field idx number

---@class lj.Instruction.DstSrc: lj.Instruction.Base
---@field dst number
---@field src number

---@class lj.Instruction.DstAB: lj.Instruction.Base
---@field dst number
---@field a number
---@field b number

---@class lj.Instruction.DstNAB: lj.Instruction.Base
---@field dst number
---@field n number
---@field b number

---@class lj.Instruction.DstOff: lj.Instruction.Base
---@field dst number
---@field off number

---@class lj.Instruction.Cond: lj.Instruction.Base
---@field cond number
---@field off number

---@alias lj.Instruction
--- | lj.Instruction.DstIdx
--- | lj.Instruction.DstSrc
--- | lj.Instruction.DstAB
--- | lj.Instruction.DstNAB
--- | lj.Instruction.DstOff
--- | lj.Instruction.Cond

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
}

---@class lj.Chunk
---@field constants any[]
---@field ops lj.Instruction[]
---@field opCount number
---@field numParams number
---@field hasVararg boolean
---@field upvalues number[]  list of outer register numbers for captured upvalues
local Chunk = {}
Chunk.__index = Chunk

Chunk.Op = Op

---@param constants? any[]
function Chunk.new(constants)
	return setmetatable({ ops = {}, constants = constants or {}, opCount = 0 }, Chunk)
end

---@private
function Chunk:emit()
	return self
end

---@private
---@param ins lj.Instruction
function Chunk:_emit(ins)
	self.opCount = self.opCount + 1
	self.ops[self.opCount] = ins
end

--- R[dst] = R[src]
---@param dst number
---@param src number
function Chunk:move(dst, src)
	self:_emit({ op = Op.MOVE, dst = dst, src = src })
	return self
end

--- R[dst] = CONST[idx]
---@param dst number
---@param idx number
function Chunk:loadConstant(dst, idx)
	self:_emit({ op = Op.LOADK, dst = dst, idx = idx })
	return self
end

--- R[dst] = val ~= 0
---@param dst number  register
---@param val number  0 for false, 1 for true
function Chunk:loadBool(dst, val)
	self:_emit({ op = Op.LOADBOOL, dst = dst, idx = val })
	return self
end

--- R[dst] through R[dst + n - 1] = nil
---@param dst number  first register
---@param n number  count
function Chunk:loadNil(dst, n)
	self:_emit({ op = Op.LOADNIL, dst = dst, n = n, b = 0 })
	return self
end

--- R[dst] = R[a] + R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:add(dst, a, b)
	self:_emit({ op = Op.ADD, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] - R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:sub(dst, a, b)
	self:_emit({ op = Op.SUB, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] * R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:mul(dst, a, b)
	self:_emit({ op = Op.MUL, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] / R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:div(dst, a, b)
	self:_emit({ op = Op.DIV, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] == R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:equals(dst, a, b)
	self:_emit({ op = Op.EQ, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] < R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:lessThan(dst, a, b)
	self:_emit({ op = Op.LT, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = not R[src]
---@param dst number
---@param src number
function Chunk:logicalNot(dst, src)
	self:_emit({ op = Op.NOT, dst = dst, src = src })
	return self
end

--- pc += off
---@param offset number
function Chunk:jmp(offset)
	self:_emit({ op = Op.JMP, dst = 0, off = offset })
	return self
end

--- if falsy R[cond] then pc += off
---@param cond number
---@param offset number
function Chunk:jmpIfFalse(cond, offset)
	self:_emit({ op = Op.JF, cond = cond, off = offset })
	return self
end

--- return R[val], ..., R[val+count-1]
---@param val number  first return register
---@param count number  number of values
function Chunk:ret(val, count)
	self:_emit({ op = Op.RETURN, dst = val, src = count or 1 })
	return self
end

--- R[dst], ..., R[dst + b - 1] = R[dst](R[dst + 1], ..., R[dst + n - 1])
---@param dst number  function register (also first result)
---@param n number    number of arguments
---@param b number    number of results
function Chunk:call(dst, n, b)
	self:_emit({ op = Op.CALL, dst = dst, n = n, b = b })
	return self
end

--- R[dst] = {}
---@param dst number
function Chunk:newTable(dst)
	self:_emit({ op = Op.NEWTABLE, dst = dst, src = 0 })
	return self
end

--- R[dst][K[a]] = R[b]
---@param dst number  table register
---@param a number     constant index for field name
---@param b number     value register
function Chunk:setField(dst, a, b)
	self:_emit({ op = Op.SETFIELD, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a][K[b]]
---@param dst number  result register
---@param a number     table register
---@param b number     constant index for field name
function Chunk:getField(dst, a, b)
	self:_emit({ op = Op.GETFIELD, dst = dst, a = a, b = b })
	return self
end

--- R[dst][R[a]] = R[b]
---@param dst number  table register
---@param a number     key register
---@param b number     value register
function Chunk:setTable(dst, a, b)
	self:_emit({ op = Op.SETTABLE, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a][R[b]]
---@param dst number  result register
---@param a number     table register
---@param b number     key register
function Chunk:getTable(dst, a, b)
	self:_emit({ op = Op.GETTABLE, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] .. R[a + 1] .. ... .. R[b]
---@param dst number  result register
---@param a number     first source register
---@param b number     last source register
function Chunk:concat(dst, a, b)
	self:_emit({ op = Op.CONCAT, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = -R[src]
---@param dst number
---@param src number
function Chunk:unm(dst, src)
	self:_emit({ op = Op.UNM, dst = dst, src = src })
	return self
end

--- R[dst] = #R[src]
---@param dst number
---@param src number
function Chunk:length(dst, src)
	self:_emit({ op = Op.LEN, dst = dst, src = src })
	return self
end

--- R[dst] = R[a] % R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:mod(dst, a, b)
	self:_emit({ op = Op.MOD, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] ^ R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:pow(dst, a, b)
	self:_emit({ op = Op.POW, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] | R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:bor(dst, a, b)
	self:_emit({ op = Op.BOR, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] & R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:band(dst, a, b)
	self:_emit({ op = Op.BAND, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] ~ R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:bxor(dst, a, b)
	self:_emit({ op = Op.BXOR, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] << R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:shl(dst, a, b)
	self:_emit({ op = Op.SHL, dst = dst, a = a, b = b })
	return self
end

--- R[dst] = R[a] >> R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:shr(dst, a, b)
	self:_emit({ op = Op.SHR, dst = dst, a = a, b = b })
	return self
end

--- Copy varargs to R[dst] through R[dst + count - 1]
---@param dst number  first destination register
---@param count number  number of varargs to copy (0 = all)
---@param fixed number  number of fixed expressions before varargs
function Chunk:vararg(dst, count, fixed)
	self:_emit({ op = Op.VARARG, dst = dst, a = count, b = fixed or 0 })
	return self
end

--- R[dst] = upvalues[idx].value (or outerR[reg] if open)
---@param dst number
---@param idx number  upvalue index into closure's upvalues list
function Chunk:getUpval(dst, idx)
	self:_emit({ op = Op.GETUPVAL, dst = dst, src = idx })
	return self
end

--- upvalues[idx].value = R[src] (or outerR[reg] = R[src] if open)
---@param idx number  upvalue index into closure's upvalues list
---@param src number
function Chunk:setUpval(idx, src)
	self:_emit({ op = Op.SETUPVAL, dst = idx, src = src })
	return self
end

--- Create a closure from chunk constant[idx], capturing upvalues
---@param dst number  destination register
---@param idx number   constant index of the sub-chunk
function Chunk:closure(dst, idx)
	self:_emit({ op = Op.CLOSURE, dst = dst, idx = idx })
	return self
end

--- Close the upvalue at upvalues[idx] (copy value from register, mark closed)
---@param idx number  upvalue index into closure's upvalues list
function Chunk:closeUpval(idx)
	self:_emit({ op = Op.CLOSE, dst = idx, src = 0 })
	return self
end

return Chunk
