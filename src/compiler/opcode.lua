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

--- R[dst] = R[src]
---@param dst number
---@param src number
function Chunk:move(dst, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.MOVE, dst, src, 0 }
	return self
end

--- R[dst] = CONST[idx]
---@param dst number
---@param idx number
function Chunk:loadConstant(dst, idx)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LOADK, dst, idx, 0 }
	return self
end

--- R[dst] = val ~= 0
---@param dst number  register
---@param val number  0 for false, 1 for true
function Chunk:loadBool(dst, val)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LOADBOOL, dst, val, 0 }
	return self
end

--- R[dst] through R[dst + n - 1] = nil
---@param dst number  first register
---@param n number  count
function Chunk:loadNil(dst, n)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LOADNIL, dst, n, 0 }
	return self
end

--- R[dst] = R[a] + R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:add(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.ADD, dst, a, b }
	return self
end

--- R[dst] = R[a] - R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:sub(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SUB, dst, a, b }
	return self
end

--- R[dst] = R[a] * R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:mul(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.MUL, dst, a, b }
	return self
end

--- R[dst] = R[a] / R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:div(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.DIV, dst, a, b }
	return self
end

--- R[dst] = R[a] == R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:equals(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.EQ, dst, a, b }
	return self
end

--- R[dst] = R[a] < R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:lessThan(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LT, dst, a, b }
	return self
end

--- R[dst] = not R[src]
---@param dst number
---@param src number
function Chunk:logicalNot(dst, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.NOT, dst, src, 0 }
	return self
end

--- pc += off
---@param offset number
function Chunk:jmp(offset)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.JMP, 0, offset, 0 }
	return self
end

--- if falsy R[cond] then pc += off
---@param cond number
---@param offset number
function Chunk:jmpIfFalse(cond, offset)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.JF, cond, offset, 0 }
	return self
end

--- return R[val], ..., R[val+count-1]
---@param val number  first return register
---@param count number  number of values
function Chunk:ret(val, count)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.RETURN, val, count or 1, 0 }
	return self
end

--- R[dst], ..., R[dst + b - 1] = R[dst](R[dst + 1], ..., R[dst + n - 1])
---@param dst number  function register (also first result)
---@param n number    number of arguments
---@param b number    number of results
function Chunk:call(dst, n, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.CALL, dst, n, b }
	return self
end

--- R[dst] = {}
---@param dst number
function Chunk:newTable(dst)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.NEWTABLE, dst, 0, 0 }
	return self
end

--- R[dst][K[a]] = R[b]
---@param dst number  table register
---@param a number     constant index for field name
---@param b number     value register
function Chunk:setField(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SETFIELD, dst, a, b }
	return self
end

--- R[dst] = R[a][K[b]]
---@param dst number  result register
---@param a number     table register
---@param b number     constant index for field name
function Chunk:getField(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.GETFIELD, dst, a, b }
	return self
end

--- R[dst][R[a]] = R[b]
---@param dst number  table register
---@param a number     key register
---@param b number     value register
function Chunk:setTable(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SETTABLE, dst, a, b }
	return self
end

--- R[dst] = R[a][R[b]]
---@param dst number  result register
---@param a number     table register
---@param b number     key register
function Chunk:getTable(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.GETTABLE, dst, a, b }
	return self
end

--- R[dst] = R[a] .. R[a + 1] .. ... .. R[b]
---@param dst number  result register
---@param a number     first source register
---@param b number     last source register
function Chunk:concat(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.CONCAT, dst, a, b }
	return self
end

--- R[dst] = -R[src]
---@param dst number
---@param src number
function Chunk:unm(dst, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.UNM, dst, src, 0 }
	return self
end

--- R[dst] = #R[src]
---@param dst number
---@param src number
function Chunk:length(dst, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.LEN, dst, src, 0 }
	return self
end

--- R[dst] = R[a] % R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:mod(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.MOD, dst, a, b }
	return self
end

--- R[dst] = R[a] ^ R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:pow(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.POW, dst, a, b }
	return self
end

--- R[dst] = R[a] | R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:bor(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.BOR, dst, a, b }
	return self
end

--- R[dst] = R[a] & R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:band(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.BAND, dst, a, b }
	return self
end

--- R[dst] = R[a] ~ R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:bxor(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.BXOR, dst, a, b }
	return self
end

--- R[dst] = R[a] << R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:shl(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SHL, dst, a, b }
	return self
end

--- R[dst] = R[a] >> R[b]
---@param dst number
---@param a number
---@param b number
function Chunk:shr(dst, a, b)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SHR, dst, a, b }
	return self
end

--- Copy varargs to R[dst] through R[dst + count - 1]
---@param dst number  first destination register
---@param count number  number of varargs to copy (0 = all)
---@param fixed number  number of fixed expressions before varargs
function Chunk:vararg(dst, count, fixed)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.VARARG, dst, count, fixed or 0 }
	return self
end

--- R[dst] = upvalues[idx].value (or outerR[reg] if open)
---@param dst number
---@param idx number  upvalue index into closure's upvalues list
function Chunk:getUpval(dst, idx)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.GETUPVAL, dst, idx, 0 }
	return self
end

--- upvalues[idx].value = R[src] (or outerR[reg] = R[src] if open)
---@param idx number  upvalue index into closure's upvalues list
---@param src number
function Chunk:setUpval(idx, src)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.SETUPVAL, idx, src, 0 }
	return self
end

--- Create a closure from chunk constant[idx], capturing upvalues
---@param dst number  destination register
---@param idx number   constant index of the sub-chunk
function Chunk:closure(dst, idx)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.CLOSURE, dst, idx, 0 }
	return self
end

--- Close the upvalue at upvalues[idx] (copy value from register, mark closed)
---@param idx number  upvalue index into closure's upvalues list
function Chunk:closeUpval(idx)
	local i = self.opCount + 1
	self.opCount = i
	self.ops[i] = { Op.CLOSE, idx, 0, 0 }
	return self
end

return Chunk
