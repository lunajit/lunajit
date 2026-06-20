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
}

---@class lj.Chunk
---@field constants any[]
---@field ops lj.Instruction[]
local Chunk = {}
Chunk.__index = Chunk

Chunk.Op = Op

---@param constants? any[]
function Chunk.new(constants)
	return setmetatable({ ops = {}, constants = constants or {} }, Chunk)
end

---@private
function Chunk:emit()
	return self
end

--- R[dst] = R[src]
---@param dst number
---@param src number
function Chunk:move(dst, src)
	self.ops[#self.ops + 1] = { op = Op.MOVE, dst = dst, src = src }
	return self
end

--- R[dst] = CONST[idx]
---@param dst number
---@param idx number
function Chunk:loadConstant(dst, idx)
	self.ops[#self.ops + 1] = { op = Op.LOADK, dst = dst, idx = idx }
	return self
end

--- R[dst] = val ~= 0
---@param dst number  register
---@param val number  0 for false, 1 for true
function Chunk:loadBool(dst, val)
	self.ops[#self.ops + 1] = { op = Op.LOADBOOL, dst = dst, idx = val }
	return self
end

--- R[dst] through R[dst + n - 1] = nil
---@param dst number  first register
---@param n number  count
function Chunk:loadNil(dst, n)
	self.ops[#self.ops + 1] = { op = Op.LOADNIL, dst = dst, n = n, b = 0 }
	return self
end

--- R[dst] = R[a] + R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:add(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.ADD, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = R[a] - R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:sub(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.SUB, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = R[a] * R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:mul(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.MUL, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = R[a] / R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:div(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.DIV, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = R[a] == R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:equals(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.EQ, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = R[a] < R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:lessThan(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.LT, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = not R[src]
---@param dst number
---@param src number
function Chunk:logicalNot(dst, src)
	self.ops[#self.ops + 1] = { op = Op.NOT, dst = dst, src = src }
	return self
end

--- pc += off
---@param offset number
function Chunk:jmp(offset)
	self.ops[#self.ops + 1] = { op = Op.JMP, dst = 0, off = offset }
	return self
end

--- if falsy R[cond] then pc += off
---@param cond number
---@param offset number
function Chunk:jmpIfFalse(cond, offset)
	self.ops[#self.ops + 1] = { op = Op.JF, cond = cond, off = offset }
	return self
end

--- return R[val]
---@param val number
function Chunk:ret(val)
	self.ops[#self.ops + 1] = { op = Op.RETURN, dst = val, src = 0 }
	return self
end

--- R[dst], ..., R[dst + b - 1] = R[dst](R[dst + 1], ..., R[dst + n - 1])
---@param dst number  function register (also first result)
---@param n number    number of arguments
---@param b number    number of results
function Chunk:call(dst, n, b)
	self.ops[#self.ops + 1] = { op = Op.CALL, dst = dst, n = n, b = b }
	return self
end

--- R[dst] = {}
---@param dst number
function Chunk:newTable(dst)
	self.ops[#self.ops + 1] = { op = Op.NEWTABLE, dst = dst, src = 0 }
	return self
end

--- R[dst][K[a]] = R[b]
---@param dst number  table register
---@param a number     constant index for field name
---@param b number     value register
function Chunk:setField(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.SETFIELD, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = R[a][K[b]]
---@param dst number  result register
---@param a number     table register
---@param b number     constant index for field name
function Chunk:getField(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.GETFIELD, dst = dst, a = a, b = b }
	return self
end

--- R[dst][R[a]] = R[b]
---@param dst number  table register
---@param a number     key register
---@param b number     value register
function Chunk:setTable(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.SETTABLE, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = R[a][R[b]]
---@param dst number  result register
---@param a number     table register
---@param b number     key register
function Chunk:getTable(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.GETTABLE, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = R[a] .. R[a + 1] .. ... .. R[b]
---@param dst number  result register
---@param a number     first source register
---@param b number     last source register
function Chunk:concat(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.CONCAT, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = -R[src]
---@param dst number
---@param src number
function Chunk:unm(dst, src)
	self.ops[#self.ops + 1] = { op = Op.UNM, dst = dst, src = src }
	return self
end

--- R[dst] = #R[src]
---@param dst number
---@param src number
function Chunk:length(dst, src)
	self.ops[#self.ops + 1] = { op = Op.LEN, dst = dst, src = src }
	return self
end

--- R[dst] = R[a] % R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:mod(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.MOD, dst = dst, a = a, b = b }
	return self
end

--- R[dst] = R[a] ^ R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:pow(dst, a, b)
	self.ops[#self.ops + 1] = { op = Op.POW, dst = dst, a = a, b = b }
	return self
end

return Chunk
