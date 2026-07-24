local Proto      = require("lj.compiler.opcode")
local Op         = Proto.Op

local lex        = require("lj.compiler.lexer")
local parse      = require("lj.compiler.parser")
local compile    = require("lj.compiler.codegen")

local unpack     = unpack or table.unpack

local MULTIRET   = -1
local VARARG_ALL = 0

---@class lj.VM.Upvalue
---@field open boolean
---@field reg number
---@field R table<number,any>?
---@field value any

---@class lj.VM
---@field env table<string, any>
---@field _K any[]
---@field _R table<number, any>
---@field _ops lj.Instruction[]
---@field _pc number
---@field _len number
---@field _result any
---@field _callResultCount number
---@field _lastCallDst number
---@field _chunk lj.Proto
---@field _openUpvalues table<table<number,any>, table<number, lj.VM.Upvalue[]>>
---@field _upvalues lj.VM.Upvalue[]
---@field _varargBase number
---@field _varargCount number
local VM         = {}
VM.__index       = VM

---@param globals? table<string, any>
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

---@param name string
---@param value any
function VM:setGlobal(name, value)
	self.env[name] = value
end

---@param chunk lj.Proto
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

---@param reg number
---@return lj.VM.Upvalue
local function makeUpvalue(reg)
	return { open = true, reg = reg, R = nil, value = nil }
end

---@param R table<number, any>
---@param reg number
---@return lj.VM.Upvalue
local function captureUpvalue(self, R, reg)
	local byFrame = self._openUpvalues[R]
	if byFrame then
		local list = byFrame[reg]
		if list then
			for _, u in ipairs(list) do
				if u.open then return u end
			end
		end
	else
		byFrame = {}
		self._openUpvalues[R] = byFrame
	end
	local uv = makeUpvalue(reg)
	uv.R = R
	if not byFrame[reg] then byFrame[reg] = {} end
	byFrame[reg][#byFrame[reg] + 1] = uv
	return uv
end

---Close upvalues in `R` at or above `fromReg`. If `fromReg` is nil, close all.
---@private
function VM:_closeUpvalues(R, fromReg)
	local byFrame = self._openUpvalues[R]
	if not byFrame then return end
	for reg, list in pairs(byFrame) do
		if fromReg == nil or reg >= fromReg then
			for _, uv in ipairs(list) do
				if uv.open then
					uv.value = uv.R[uv.reg]
					uv.open = false
					uv.R = nil
				end
			end
		end
	end
	if fromReg == nil then
		self._openUpvalues[R] = nil
	end
end

---@private
function VM:_step()
	local ins = self._ops[self._pc]
	local op = ins[1]
	local dst = ins[2]
	local a = ins[3]
	local b = ins[4]
	local R = self._R
	local K = self._K

	if op == Op.MOVE then
		R[dst] = R[a]
	elseif op == Op.LOADK then
		R[dst] = K[a]
	elseif op == Op.LOADBOOL then
		R[dst] = a ~= 0
	elseif op == Op.LOADNIL then
		for i = 0, a - 1 do
			R[dst + i] = nil
		end
	elseif op == Op.ADD then
		R[dst] = R[a] + R[b]
	elseif op == Op.SUB then
		R[dst] = R[a] - R[b]
	elseif op == Op.MUL then
		R[dst] = R[a] * R[b]
	elseif op == Op.DIV then
		R[dst] = R[a] / R[b]
	elseif op == Op.EQ then
		R[dst] = R[a] == R[b]
	elseif op == Op.LT then
		R[dst] = R[a] < R[b]
	elseif op == Op.NOT then
		R[dst] = not R[a]
	elseif op == Op.JMP then
		self._pc = self._pc + a
	elseif op == Op.JF then
		if not R[dst] then
			self._pc = self._pc + a
		end
	elseif op == Op.RETURN then
		local count = a
		if count == MULTIRET and (self._lastCallDst == dst or self._callResultCount > 0) then
			count = self._callResultCount
		elseif count == MULTIRET then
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
	elseif op == Op.CALL then
		local f = R[dst]
		local nargs = a
		local nresults = b
		self._lastCallDst = dst
		if type(f) == "function" then
			local args = {}
			for i = 1, nargs do
				args[i] = R[dst + i]
			end
			local results = { f(unpack(args, 1, nargs)) }
			if nresults == MULTIRET then nresults = #results end
			nresults = math.min(nresults, #results)
			for i = 0, nresults - 1 do
				R[dst + i] = results[i + 1]
			end
			self._callResultCount = nresults
		elseif type(f) == "table" then
			if f.chunk then
				self:_callChunk(f.chunk, dst, nargs, f.upvalues)
			elseif f.ops then
				self:_callChunk(f, dst, nargs, nil)
			else
				error("attempt to call a table value")
			end
		else
			error("attempt to call a " .. type(f) .. " value")
		end
	elseif op == Op.CLOSURE then
		local subChunk = K[a]
		local upvalues = {}
		if subChunk.upvalues then
			for i, desc in ipairs(subChunk.upvalues) do
				if desc < 0 then
					upvalues[i] = self._upvalues[-desc]
				else
					upvalues[i] = captureUpvalue(self, R, desc)
				end
			end
		end
		R[dst] = { chunk = subChunk, upvalues = upvalues }
	elseif op == Op.GETUPVAL then
		local uv = self._upvalues[a]
		if uv.open then
			R[dst] = uv.R[uv.reg]
		else
			R[dst] = uv.value
		end
	elseif op == Op.SETUPVAL then
		local uv = self._upvalues[dst]
		if uv.open then
			uv.R[uv.reg] = R[a]
		else
			uv.value = R[a]
		end
	elseif op == Op.CLOSE then
		self:_closeUpvalues(R, dst)
	elseif op == Op.NEWTABLE then
		R[dst] = {}
	elseif op == Op.SETFIELD then
		R[dst][K[a]] = R[b]
	elseif op == Op.GETFIELD then
		R[dst] = R[a][K[b]]
	elseif op == Op.SETTABLE then
		R[dst][R[a]] = R[b]
	elseif op == Op.GETTABLE then
		R[dst] = R[a][R[b]]
	elseif op == Op.CONCAT then
		local parts = {}
		for i = a, b do
			local v = R[i]
			if v == nil then
				error("attempt to concatenate a nil value")
			end
			parts[#parts + 1] = tostring(v)
		end
		R[dst] = table.concat(parts)
	elseif op == Op.UNM then
		R[dst] = -R[a]
	elseif op == Op.LEN then
		R[dst] = #R[a]
	elseif op == Op.MOD then
		R[dst] = R[a] % R[b]
	elseif op == Op.POW then
		R[dst] = R[a] ^ R[b]
	elseif op == Op.BOR then
		R[dst] = bit.bor(R[a], R[b])
	elseif op == Op.BAND then
		R[dst] = bit.band(R[a], R[b])
	elseif op == Op.BXOR then
		R[dst] = bit.bxor(R[a], R[b])
	elseif op == Op.SHL then
		R[dst] = bit.lshift(R[a], R[b])
	elseif op == Op.SHR then
		R[dst] = bit.rshift(R[a], R[b])
	elseif op == Op.SAR then
		R[dst] = bit.arshift(R[a], R[b])
	elseif op == Op.IDIV then
		R[dst] = math.floor(R[a] / R[b])
	elseif op == Op.BNOT then
		R[dst] = bit.bnot(R[a])
	elseif op == Op.VARARG then
		local base = self._varargBase or 1
		local count = self._varargCount or 0
		local n = a
		if n == VARARG_ALL then n = count end
		local fixed = b or 0
		self._callResultCount = fixed + n
		for i = 0, n - 1 do
			if i < count then
				R[dst + i] = R[base + i]
			else
				R[dst + i] = nil
			end
		end
	elseif op == Op.TFORCALL then
		-- R(dst+3)..R(dst+2+a) = R(dst)(R(dst+1), R(dst+2))
		local f = R[dst]
		if type(f) ~= "function" then
			error("attempt to call a " .. type(f) .. " value")
		end
		local s = R[dst + 1]
		local var = R[dst + 2]
		local nvars = a
		local results = { f(s, var) }
		for i = 1, nvars do
			R[dst + 2 + i] = results[i]
		end
	elseif op == Op.TFORLOOP then
		-- if R(dst+3) ~= nil: R(dst+2) = R(dst+3); pc += offset
		if R[dst + 3] ~= nil then
			R[dst + 2] = R[dst + 3]
			self._pc = self._pc + a
		end
	end

	self._pc = self._pc + 1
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

	local numParams = chunk.numParams or 0
	if chunk.hasVararg then
		self._varargBase = numParams + 1
		self._varargCount = math.max(0, nargs - numParams)
	else
		self._varargBase = 1
		self._varargCount = 0
	end

	-- Named vararg: construct table { [1] = arg1, ..., n = #args }
	if chunk.varargReg then
		local t = {}
		local count = math.max(0, nargs - numParams)
		for i = 1, count do
			t[i] = savedR[base + numParams + i]
		end
		t.n = count
		R[chunk.varargReg] = t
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

	self:_closeUpvalues(R)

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

---@param src string
---@return any?
function VM:doString(src)
	local chunk = compile(parse(lex(src), src))
	return self:run(chunk)
end

---@param chunk lj.Proto
---@return ...
function VM:runUnpacked(chunk)
	local result = self:run(chunk)
	if type(result) == "table" and result.n then
		return unpack(result, 1, result.n)
	end
	return result
end

return VM
