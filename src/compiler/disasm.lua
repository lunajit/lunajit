-- Human-readable listing, table-driven from src/ops.lua: operand names, widths
-- and sides come from the opcode entries, never from a second table.
---
---@module "lj.compiler.disasm"

local ops = require("lj.ops")

local specs = {}
for i, op in ipairs(ops) do specs[i - 1] = op end

local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor = rawmath.floor
local PRIM = { [0] = "nil", "false", "true" }

local function constant(proto, index)
	local tag = proto.kt[index]
	if tag == 4 then return string.format("%q", proto.k[index]) end
	if tag == 5 then return string.format("<proto %d>", index) end
	return tostring(proto.k[index])
end

--- One operand, given its mode and raw value.
local function operand(proto, pc, mode, value)
	if mode == "jmp" then return "@" .. (pc + 1 + value - 0x8000) end
	if mode == "k" or mode == "kn" or mode == "ks" or mode == "proto" then
		return constant(proto, value)
	end
	if mode == "kp" then return PRIM[value] or tostring(value) end
	if mode == "uv" then return "uv" .. value end
	if mode == "cnt" then return value == 0 and "top" or tostring(value - 1) end
	if mode == "lit" then return value >= 0x8000 and tostring(value - 0x10000) or tostring(value) end
	if mode == "dst" or mode == "reg" or mode == "base" then return "R" .. value end
	return tostring(value)
end

local function line(proto, pc)
	local word = proto.code[pc]
	local spec = specs[word % 256] or { name = "?" }
	local a = floor(word / 256) % 256
	local rest = floor(word / 65536)
	local parts = { spec.name }
	if spec.d then
		if spec.a then parts[#parts + 1] = operand(proto, pc, spec.a, a) end
		parts[#parts + 1] = operand(proto, pc, spec.d, rest)
	else
		if spec.a then parts[#parts + 1] = operand(proto, pc, spec.a, a) end
		if spec.b then parts[#parts + 1] = operand(proto, pc, spec.b, rest % 256) end
		if spec.c then parts[#parts + 1] = operand(proto, pc, spec.c, floor(rest / 256)) end
	end
	return string.format("%4d  %s", pc, table.concat(parts, " "))
end

local function listing(proto, name)
	local out = { string.format("%s: %d params, %d upvals, %d registers",
		name, proto.numparams, #proto.uvdesc, proto.framesize) }
	for pc = 1, proto.ncode do out[#out + 1] = line(proto, pc) end
	for i = 1, proto.nk do
		if proto.kt[i] == 5 then
			out[#out + 1] = listing(proto.k[i], name .. "/" .. i)
		end
	end
	return table.concat(out, "\n")
end

local function attach(ProtoClass)
	function ProtoClass:disasm(name) return listing(self, name or "main") end
end

return { attach = attach }
