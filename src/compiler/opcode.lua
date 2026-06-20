---@class lj.Instruction.DstIdx
---@field dst number
---@field idx number

---@class lj.Instruction.DstSrc
---@field dst number
---@field src number

---@class lj.Instruction.DstAB
---@field dst number
---@field a number
---@field b number

---@class lj.Instruction.Move: lj.Instruction.DstSrc

---@alias lj.Instruction
--- | lj.Instruction.Move

---@class lj.Chunk
---@param ops lj.Chunk.Instruction[]
local Chunk = {}
Chunk.__index = Chunk

function Chunk.new()
	return setmetatable({}, Chunk)
end

---@private
function Chunk:emit()
	return self
end

--- R[dst] = R[src]
---@param dst number
---@param src number
function Chunk:move(dst, src)
	return self
end

--- R[dst] = CONST[idx]
---@param dst number
---@param idx number
function Chunk:loadConstant(dst, idx)
	return self
end

local x = op.code()
	:add(0, 1, 2)

return Chunk
