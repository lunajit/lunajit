local Chunk = require("lj.compiler.opcode")
local Op = Chunk.Op
local bit = require("bit")

---@class lj.VM
---@field env table
---@field _K any[]
---@field _R table
---@field _ops lj.Instruction[]
---@field _pc number
---@field _len number
---@field _result any
local VM = {}
VM.__index = VM

---@param globals? table
---@return lj.VM
function VM.new(globals)
	local self = setmetatable({
		env = globals or {},
		_callResultCount = 0,
		_lastCallDst = 0,
		_openUpvalues = {}, -- reg -> list of upvalue objects
	}, VM)
	return self
end

---Register a value into the global table.
---@param name string
---@param value any
function VM:setGlobal(name, value)
	self.env[name] = value
end

---Run a compiled chunk. Returns the value passed to the first RETURN.
---@param chunk lj.Chunk
---@return any?
function VM:run(chunk)
	self._K = chunk.constants
	self._ops = chunk.ops
	self._pc = 1
	self._len = chunk.opCount
	self._result = nil
	self._chunk = chunk

	-- R[0] is the environment table.
	self._R = { [0] = self.env }

	while self._pc <= self._len do
		self:_step()
	end

	return self._result
end

---Create an upvalue object pointing to a register in the current frame.
---@param reg number
---@return table
local function makeUpvalue(reg)
	return { open = true, reg = reg, R = nil, value = nil }
end

---@private
function VM:_step()
	local ins = self._ops[self._pc]
	local dst = ins.dst
	local a = ins.a
	local b = ins.b
	local R = self._R
	local K = self._K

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
		self._pc = self._pc + ins.off
	elseif ins.op == Op.JF then
		if not R[ins.cond] then
			self._pc = self._pc + ins.off
		end
	elseif ins.op == Op.RETURN then
		local count = ins.src
		if count == -1 and (self._lastCallDst == dst or self._callResultCount > 0) then
			count = self._callResultCount
		elseif count == -1 then
			count = 1
		end
		if count <= 1 then
			self._result = R[dst]
		else
			local results = {}
			for i = 0, count - 1 do
				results[i + 1] = R[dst + i]
			end
			results.n = count
			self._result = results
		end
		self._pc = self._len + 1
	elseif ins.op == Op.CALL then
		local f = R[dst]
		local nargs = ins.n
		local nresults = b
		self._lastCallDst = dst
		if type(f) == "function" then
			local args = {}
			for i = 1, nargs do
				args[i] = R[dst + i]
			end
			local results = { f(table.unpack(args, 1, nargs)) }
			if nresults < 0 then nresults = #results end
			nresults = math.min(nresults, #results)
			for i = 0, nresults - 1 do
				R[dst + i] = results[i + 1]
			end
			self._callResultCount = nresults
		elseif type(f) == "table" and f.chunk then
			-- Closure call
			self:_callClosure(f, dst, nargs)
		elseif type(f) == "table" and f.ops then
			-- Raw chunk call (top-level)
			self:_callChunk(f, dst, nargs, nil)
		else
			error("attempt to call a " .. type(f) .. " value")
		end
	elseif ins.op == Op.CLOSURE then
		-- Create a closure from chunk constant and capture upvalues
		local subChunk = K[ins.idx]
		local upvalues = {}
		if subChunk.upvalues then
			for i, desc in ipairs(subChunk.upvalues) do
				if desc < 0 then
					-- Negative: reference outer closure's upvalue by index
					local outerUvIdx = -desc
					upvalues[i] = self._upvalues[outerUvIdx]
				else
					-- Positive: capture register from current frame
					local outerReg = desc
					-- Find existing open upvalue for this (frame, register) pair,
					-- or create a new one.
					local uv = nil
					local byFrame = self._openUpvalues[R]
					if byFrame then
						local list = byFrame[outerReg]
						if list then
							for _, u in ipairs(list) do
								if u.open then
									uv = u; break
								end
							end
						end
					end
					if not uv then
						uv = makeUpvalue(outerReg)
						uv.R = R
						if not self._openUpvalues[R] then
							self._openUpvalues[R] = {}
						end
						if not self._openUpvalues[R][outerReg] then
							self._openUpvalues[R][outerReg] = {}
						end
						self._openUpvalues[R][outerReg][#self._openUpvalues[R][outerReg] + 1] = uv
					end
					upvalues[i] = uv
				end
			end
		end
		R[dst] = { chunk = subChunk, upvalues = upvalues }
	elseif ins.op == Op.GETUPVAL then
		local uv = self._upvalues[ins.src]
		if uv.open then
			R[dst] = uv.R[uv.reg]
		else
			R[dst] = uv.value
		end
	elseif ins.op == Op.SETUPVAL then
		local uv = self._upvalues[ins.dst]
		if uv.open then
			uv.R[uv.reg] = R[ins.src]
		else
			uv.value = R[ins.src]
		end
	elseif ins.op == Op.CLOSE then
		-- Close all open upvalues at or above the given register in the current frame
		local reg = ins.dst
		local byFrame = self._openUpvalues[R]
		if byFrame then
			for r, list in pairs(byFrame) do
				if r >= reg then
					for _, uv in ipairs(list) do
						if uv.open then
							uv.value = uv.R[uv.reg]
							uv.open = false
							uv.R = nil
						end
					end
				end
			end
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
	elseif ins.op == Op.BOR then
		R[dst] = bit.bor(R[a], R[b])
	elseif ins.op == Op.BAND then
		R[dst] = bit.band(R[a], R[b])
	elseif ins.op == Op.BXOR then
		R[dst] = bit.bxor(R[a], R[b])
	elseif ins.op == Op.SHL then
		R[dst] = bit.lshift(R[a], R[b])
	elseif ins.op == Op.SHR then
		R[dst] = bit.rshift(R[a], R[b])
	elseif ins.op == Op.VARARG then
		local base = self._varargBase or 1
		local count = self._varargCount or 0
		local n = ins.a
		if n == 0 then n = count end
		local fixed = ins.b or 0
		self._callResultCount = fixed + n
		for i = 0, n - 1 do
			if i < count then
				R[dst + i] = R[base + i]
			else
				R[dst + i] = nil
			end
		end
	end

	self._pc = self._pc + 1
end

---Call a closure (table with .chunk and .upvalues).
---@private
function VM:_callClosure(closure, base, nargs)
	local chunk = closure.chunk
	self:_callChunk(chunk, base, nargs, closure.upvalues)
end

---@private
function VM:_callChunk(chunk, base, nargs, upvalues)
	local savedOps = self._ops
	local savedLen = self._len
	local savedPc = self._pc
	local savedR = self._R
	local savedResult = self._result
	local savedK = self._K
	local savedVarargBase = self._varargBase
	local savedVarargCount = self._varargCount
	local savedUpvalues = self._upvalues

	local R = { [0] = self.env }
	for i = 1, nargs do
		R[i] = savedR[base + i]
	end

	-- Compute vararg info
	local numParams = chunk.numParams or 0
	if chunk.hasVararg then
		self._varargBase = numParams + 1
		self._varargCount = math.max(0, nargs - numParams)
	else
		self._varargBase = 1
		self._varargCount = 0
	end

	self._ops = chunk.ops
	self._len = chunk.opCount
	self._pc = 1
	self._R = R
	self._K = chunk.constants
	self._upvalues = upvalues or {}

	while self._pc <= self._len do
		self:_step()
	end

	-- Close any still-open upvalues that reference this frame before it's destroyed.
	self:_closeFrameUpvalues(R)

	-- Write return values
	local result = self._result
	if type(result) == "table" and result.n then
		self._callResultCount = result.n
		for i = 1, result.n do
			savedR[base + i - 1] = result[i]
		end
	else
		self._callResultCount = 1
		savedR[base] = result
	end

	self._ops = savedOps
	self._len = savedLen
	self._pc = savedPc
	self._R = savedR
	self._result = savedResult
	self._K = savedK
	self._varargBase = savedVarargBase
	self._varargCount = savedVarargCount
	self._upvalues = savedUpvalues
end

---Close all open upvalues that reference the given register frame.
---@private
function VM:_closeFrameUpvalues(R)
	local byFrame = self._openUpvalues[R]
	if byFrame then
		for reg, list in pairs(byFrame) do
			for _, uv in ipairs(list) do
				if uv.open then
					uv.value = uv.R[uv.reg]
					uv.open = false
					uv.R = nil
				end
			end
		end
		self._openUpvalues[R] = nil
	end
end

---Compile and run source code in one call.
---@param src string
---@return any?
function VM:doString(src)
	local lex = require("lj.compiler.lexer")
	local parse = require("lj.compiler.parser")
	local compile = require("lj.compiler.codegen")
	local chunk = compile(parse(lex(src), src))
	return self:run(chunk)
end

---Run a chunk and return all results unpacked (for multi-return).
---@param chunk lj.Chunk
---@return ...
function VM:runUnpacked(chunk)
	local result = self:run(chunk)
	if type(result) == "table" and result.n then
		return table.unpack(result, 1, result.n)
	end
	return result
end

return VM
