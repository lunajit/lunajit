local Chunk = require("lj.compiler.opcode")
local Op = Chunk.Op

--- Execute a chunk and return the result of the first RETURN.
---@param chunk lj.Chunk
---@return any?
local function run(chunk)
	local R = {}
	local K = chunk.constants

	local ops = chunk.ops
	local pc, len = 1, chunk.opCount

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
		elseif ins.op == Op.CALL then
			local f = R[dst]
			local nresults = b
			local nargs = ins.n
			if type(f) == "function" then
				local args = {}
				for i = 1, nargs do
					args[i] = R[dst + i]
				end
				local results = { f(table.unpack(args, 1, nargs)) }
				nresults = math.min(nresults, #results)
				for i = 0, nresults - 1 do
					R[dst + i] = results[i + 1]
				end
			elseif type(f) == "table" and K and type(dst) == "number" then
				-- Sub-chunk call: the function is a nested chunk stored as a constant
				R[dst] = run(f)
			else
				error("attempt to call a " .. type(f) .. " value")
			end
		elseif ins.op == Op.NEWTABLE then
			R[dst] = {}
		elseif ins.op == Op.SETFIELD then
			R[dst][K[a]] = R[b]
		elseif ins.op == Op.GETFIELD then
			R[dst] = R[a][K[b]]
		elseif ins.op == Op.SETTABLE then
			R[dst][R[a]] = R[b]
		elseif ins.op == Op.GETTABLE then
			R[dst] = R[a][R[b]]
		elseif ins.op == Op.CONCAT then
			local parts = {}
			for i = a, b do
				parts[#parts + 1] = tostring(R[i])
			end
			R[dst] = table.concat(parts)
		elseif ins.op == Op.UNM then
			R[dst] = -R[ins.src]
		elseif ins.op == Op.LEN then
			R[dst] = #R[ins.src]
		elseif ins.op == Op.MOD then
			R[dst] = R[a] % R[b]
		elseif ins.op == Op.POW then
			R[dst] = R[a] ^ R[b]
		end

		pc = pc + 1
	end
end

return run
