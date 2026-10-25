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
