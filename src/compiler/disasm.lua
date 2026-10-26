-- Human-readable listing: Proto:disasm(name).  Reads the opcode numbering
-- from the Proto class rather than duplicating it.
---
---@module "lj.compiler.disasm"

local Op = require("lj.compiler.opcodes").Op

local OP_NAMES = {}
for name, code in pairs(Op) do OP_NAMES[code] = name end

---@param value any
---@return string
local function constantText(value)
	if type(value) == "string" then return string.format("%q", value) end
	return tostring(value)
end

--- One line of the listing, with whatever a constant operand names appended.
---@param proto lj.Proto
---@param path number
---@return string
local function disasmLine(proto, path)
	local ins = proto.ops[path]
	local op = ins[1]
	local line = string.format("  %4d  %-8s %3d %5d %3d", path, OP_NAMES[op] or "?", ins[2], ins[3], ins[4])
	if op == Op.LOADK or op == Op.CLOSURE then
		return line .. "  ; " .. constantText(proto.constants[ins[3]])
	elseif op == Op.GETUPVSELF then
		return line .. "  ; " .. constantText(proto.constants[ins[4]])
	elseif op == Op.NEWREC then
		local names = {}
		for i = 0, ins[3] - 1 do names[#names + 1] = tostring(proto.constants[ins[4] + i]) end
		return line .. "  ; " .. table.concat(names, ", ")
	elseif op == Op.GETFIELD or op == Op.SETFIELD or op == Op.SELF then
		return line .. "  ; " .. constantText(proto.constants[ins[4]])
	elseif op == Op.CALLG then
		local shape = ins[4]
		return line .. string.format("  ; %s  nargs=%d nres=%d",
			constantText(proto.constants[ins[3]]), shape % 16 - 1, (shape - shape % 16) / 16 - 1)
	elseif op == Op.GETUPVFIELD then
		return line .. "  ; " .. constantText(proto.constants[ins[4]])
	elseif op == Op.CALLG1 then
		return line .. string.format("  ; %s  arg=R%d",
			constantText(proto.constants[ins[3]]), ins[4])
	elseif op == Op.CALLU then
		local shape = ins[4]
		return line .. string.format("  ; up=%d nargs=%d nres=%d", ins[3],
			shape % 16 - 1, (shape - shape % 16) / 16 - 1)
	elseif op == Op.CALLU1SUB then
		local packed = ins[4]
		return line .. string.format("  ; up=%d  R%d - %s", ins[3],
			packed % 16, constantText(proto.constants[(packed - packed % 16) / 16]))
	elseif op == Op.CALL0 then
		return line .. string.format("  ; R%d(0 args) -> %d", ins[3], ins[4] - 1)
	elseif op == Op.SELFCALL1 then
		local packed = ins[4]
		return line .. string.format("  ; %s  arg=R%d",
			constantText(proto.constants[packed % 16]), (packed - packed % 16) / 16)
	elseif op == Op.MODKADDK or op == Op.MULKMODK then
		local packed = ins[4]
		local k1 = constantText(proto.constants[packed % 16])
		local k2 = constantText(proto.constants[(packed - packed % 16) / 16])
		return line .. "  ; " .. k1 .. " | " .. k2
	elseif op == Op.EQKJF then
		return line .. string.format("  ; %s  -> %d",
			constantText(proto.constants[ins[3]]), path + 1 + ins[4])
	elseif op == Op.UPVADD then
		return line .. string.format("  ; up[%d] + %s -> up[%d]", ins[3],
			constantText(proto.constants[ins[4]]), ins[3])
	elseif op == Op.FIELDADD or op == Op.FIELDMUL then
		local packed = ins[4]
		return line .. string.format("  ; R%d = R%d[%s] %s R%d[%s]", ins[2], ins[3],
			constantText(proto.constants[packed >> 4]),
			op == Op.FIELDADD and "+" or "*", packed % 16,
			constantText(proto.constants[packed >> 4]))
	elseif op == Op.NEWTAB2 then
		return line .. string.format("  ; { %s = R%d, %s = R%d }",
			constantText(proto.constants[ins[3] >> 4]), ins[3] % 16,
			constantText(proto.constants[ins[4] >> 4]), ins[4] % 16)
	elseif op == Op.MULSETTABLOOP then
		local packed = ins[4]
		return line .. string.format("  ; R%d[R%d] = R%d * %s  -> %d", ins[2], ins[3], ins[3],
			constantText(proto.constants[packed % 16]),
			path + 1 + (packed - packed % 16) / 16 - 8)
	elseif op == Op.TABADDLOOP then
		local packed = ins[4]
		return line .. string.format("  ; R%d += R%d[R%d]  -> %d", ins[2], ins[3],
			packed % 16, path + 1 + (packed - packed % 16) / 16 - 8)
	elseif op == Op.MULKMODADDLOOP then
		local src, k1 = ins[3] % 16, (ins[3] - ins[3] % 16) / 16
		return line .. string.format("  ; R%d += (R%d * %s) %% %s  -> %d",
			ins[2] % 16, src, constantText(proto.constants[k1]),
			constantText(proto.constants[ins[4]]),
			path + 1 + (ins[2] - ins[2] % 16) / 16 - 8)
	elseif op == Op.GETFIELD2 then
		local packed = ins[4]
		return line .. string.format("  ; R%d=R%d[%s] R%d=R%d[%s]", ins[2], ins[3],
			constantText(proto.constants[(packed - packed % 16) / 16]),
			ins[2] + 1, packed % 16,
			constantText(proto.constants[(packed - packed % 16) / 16]))
	elseif op == Op.MULSETTAB then
		return line .. string.format("  ; R%d[R%d] = R%d * %s", ins[2], ins[3], ins[3],
			constantText(proto.constants[ins[4]]))
	elseif op == Op.TABADD then
		return line .. string.format("  ; R%d += R%d[R%d]", ins[2], ins[3], ins[4])
	elseif op == Op.LTKJF or op == Op.LEKJF then
		return line .. string.format("  ; R%d %s %s  -> %d", ins[2],
			op == Op.LTKJF and "<" or "<=", constantText(proto.constants[ins[3]]),
			path + 1 + ins[4])
	elseif op == Op.TYPEEQ then
		local packed = ins[4]
		return line .. string.format("  ; type(R%d) == %s  -> %d", ins[3],
			constantText(proto.constants[packed % 16]),
			path + 1 + (packed - packed % 16) / 16)
	elseif op == Op.JMP or op == Op.JF or op == Op.JNIL or op == Op.JT then
		return line .. "  ; -> " .. (path + 1 + ins[3])
	end
	return line
end

--- Attach the listing method to the Proto class.
---@param Proto table
local function attach(Proto)
	--- Human-readable listing, for debugging the compiler.
	---@return string
	function Proto:disasm(name)
		local chunkName = name or "main"
		local out = { chunkName .. ": " .. (self.numParams or 0) .. " params, "
			.. #(self.upvalues or {}) .. " upvals" }
		for path = 1, self.opCount do
			out[#out + 1] = disasmLine(self, path)
		end
		for i, constant in ipairs(self.constants) do
			if type(constant) == "table" and constant.ops then
				out[#out + 1] = constant:disasm(chunkName .. "/" .. i)
			end
		end
		return table.concat(out, "\n")
	end
end

return { attach = attach }
