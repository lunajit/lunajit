local Chunk = require("lj.compiler.opcode")
local Op = Chunk.Op

--- Execute a chunk and return the result of the first RETURN.
---@param chunk lj.Chunk
---@return any
local function run(chunk)
	local R = {}
	local K = chunk.constants

	local ops = chunk.ops
	local pc, len = 1, #ops

	while pc <= len do
		local ins = ops[pc]
		local dst = ins.dst
		local a = ins.a
		local b = ins.b

		if ins.op == Op.MOVE then
			R[dst] = R[ins.src]
		elseif ins.op == Op.LOADK then
			R[dst] = K[ins.idx]
		elseif ins.op == Op.LOADBOOL then
			R[dst] = ins.idx ~= 0
		elseif ins.op == Op.LOADNIL then
			for i = 0, ins.n - 1 do
				R[dst + i] = nil
			end
		elseif ins.op == Op.ADD then
			R[dst] = R[a] + R[b]
		elseif ins.op == Op.SUB then
			R[dst] = R[a] - R[b]
		elseif ins.op == Op.MUL then
			R[dst] = R[a] * R[b]
		elseif ins.op == Op.DIV then
			R[dst] = R[a] / R[b]
		elseif ins.op == Op.EQ then
			R[dst] = R[a] == R[b]
		elseif ins.op == Op.LT then
			R[dst] = R[a] < R[b]
		elseif ins.op == Op.NOT then
			R[dst] = not R[ins.src]
		elseif ins.op == Op.JMP then
			pc = pc + ins.off
		elseif ins.op == Op.JF then
			if not R[ins.cond] then
				pc = pc + ins.off
			end
		elseif ins.op == Op.RETURN then
			return R[dst]
		end

		pc = pc + 1
	end
end

return run
