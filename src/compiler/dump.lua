-- Lua-source dump: Proto:dump() turns a compiled chunk back into a loadable
-- source string.  Kept apart from opcodes.lua so the Proto class only grows
-- methods from the module that owns them.
---
---@module "lj.compiler.dump"

local dumpProto

---@param value any
---@param out string[]
local function dumpValue(value, out)
	if value == nil then
		out[#out + 1] = 'nil'
	elseif type(value) == 'boolean' then
		out[#out + 1] = value and 'true' or 'false'
	elseif type(value) == 'number' then
		out[#out + 1] = tostring(value)
	elseif type(value) == 'string' then
		out[#out + 1] = string.format('%q', value)
	elseif value.ops then
		out[#out + 1] = dumpProto(value)
	else
		error('cannot serialize ' .. type(value))
	end
end

---@param proto lj.Proto
---@return string
dumpProto = function(proto)
	local out = {}
	local constants = proto.constants
	out[#out + 1] = '{constants={'
	for i = 1, #constants do
		if i > 1 then out[#out + 1] = ',' end
		dumpValue(constants[i], out)
	end
	out[#out + 1] = '},ops={'
	for i, ins in ipairs(proto.ops) do
		if i > 1 then out[#out + 1] = ',' end
		out[#out + 1] = '{' .. ins[1] .. ',' .. ins[2] .. ',' .. ins[3] .. ',' .. ins[4] .. '}'
	end
	out[#out + 1] = '},opCount=' .. proto.opCount .. ',numParams=' .. (proto.numParams or 0)
	out[#out + 1] = ',hasVararg=' .. tostring(proto.hasVararg or false)
	out[#out + 1] = ',numRegs=' .. (proto.numRegs or 0)
	if proto.lines then
		out[#out + 1] = ',lines={' .. table.concat(proto.lines, ',') .. '}'
	end
	if proto.cols then
		out[#out + 1] = ',cols={' .. table.concat(proto.cols, ',') .. '}'
	end
	if proto.upvalues and #proto.upvalues > 0 then
		out[#out + 1] = ',upvalues={' .. table.concat(proto.upvalues, ',') .. '}'
	end
	out[#out + 1] = '}'
	return table.concat(out)
end

--- Attach the dump methods to the Proto class.
---@param Proto table
local function attach(Proto)
	---@return string
	function Proto:dump()
		return 'return ' .. dumpProto(self)
	end
end

return { attach = attach }
