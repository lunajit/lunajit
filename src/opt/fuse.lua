-- Instruction fusion.  Exactly three shapes are considered; each is only
-- enabled while it passes the acceptance rule (a catalog benchmark >= 5%
-- faster and no variant more than 2% slower), which is checked out of band.
---
---@module "lj.opt.fuse"

local D = require("lj.opt.decode")

local M = {}

--- Which fusions are compiled in.  `fuse.lua` is kept honest by the
--- benchmarks in the phase-5 gate report; a pattern that fails the rule is
--- removed from this table and its code path (and said so in the commit).
M.ENABLED = { GCALL = true, TGETH2 = true, MOV2 = true }

local function newIns(name, bpc)
	return { name = name, spec = D.BYNAME[name], bpc = bpc, pc = bpc, hint = 0 }
end

local function targets(d)
	local t = {}
	for _, o in ipairs(d.ins) do
		if o.target and o.target ~= d.END then t[o.target] = true end
	end
	return t
end

function M.run(d)
	local targeted = targets(d)
	local list = {}
	local i = 1
	local n = #d.ins - 1
	while i <= n do
		local o = d.ins[i]
		local nx = d.ins[i + 1]
		local fused
		if M.ENABLED.GCALL and o.name == "GGET" and nx and nx.name == "CALL"
			and nx.a == o.a and not targeted[o] and not targeted[nx] then
			fused = newIns("GCALL", o.bpc)
			fused.a, fused.b, fused.c = nx.a, nx.b, nx.c
			fused.payload = o.d
			fused.hint = nx.hint
			i = i + 1
		elseif M.ENABLED.TGETH2 and o.name == "TGETH" and nx and nx.name == "TGETH"
			and nx.b == o.a and nx.a == o.a and not targeted[o] and not targeted[nx] then
			fused = newIns("TGETH2", o.bpc)
			fused.a, fused.b, fused.c = o.a, o.b, o.c
			fused.payload = nx.c
			fused.hint = o.hint
			i = i + 1
		elseif M.ENABLED.MOV2 and o.name == "MOV" and nx and nx.name == "MOV"
			and nx.d == o.d + 1 and nx.a == o.a + 1 and not targeted[o] and not targeted[nx] then
			fused = newIns("MOV2", o.bpc)
			fused.a, fused.d = o.a, o.d
			i = i + 1
		end
		if fused then list[#list + 1] = fused else list[#list + 1] = o end
		i = i + 1
	end
	list[#list + 1] = d.END
	d.ins = list
end

return M
