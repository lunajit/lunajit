-- Core rewrites: F-ops, typed table access, monomorphic calls and intrinsics.
-- Every rewrite is justified either by an inserted guard (which executes
-- immediately before it) or by the must-analysis in types.lua; everything
-- else is copied verbatim, and baseline ops stay legal inside RBO code.
---
---@module "lj.opt.lower"

local D = require("lj.opt.decode")
local T = require("lj.opt.types")

local M = {}

local T_NUM, T_TAB = D.T_NUM, D.T_TAB

local CMP_R = { ISLT = "FLT", ISGE = "FGE", ISLE = "FLE", ISGT = "FGT", ISEQV = "FEQ", ISNEV = "FNE" }
local CMP_K = { ISLTK = "FLTK", ISGEK = "FGEK", ISLEK = "FLEK", ISGTK = "FGTK" }

--- Intrinsic argument counts (b - 1); id 9 (select('#',…)) is handled apart.
local INTR_NARGS = { [0] = 2, [1] = 1, [2] = 1, [3] = 1, [4] = 1, [5] = 2, [6] = 2, [7] = 1, [8] = 3 }

local function newIns(name, bpc)
	return { name = name, spec = D.BYNAME[name], bpc = bpc, pc = bpc, hint = 0 }
end

local function rename(o, name)
	o.name, o.spec = name, D.BYNAME[name]
end

--- Syntactic "does this op write R[r]" for the backward constant scan.
local function writesReg(o, r)
	local a = o.spec.a
	if a == "dst" and o.a == r then return true end
	if o.name == "KNIL" and r >= o.a and r <= o.d then return true end
	if a == "base" then
		if o.name == "CALL" or o.name == "ITERC" or o.name == "ITERN" or o.name == "ITERI" then
			return r >= o.a and (o.c == 0 or r <= o.a + o.c - 2)
		elseif o.name == "VARG" then
			return r >= o.a and (o.b == 0 or r <= o.a + o.b - 2)
		elseif o.name == "SELF" then
			return r == o.a + 1
		end
	end
	return false
end

--- True when R[reg] is the string "#" by the time instruction `i` runs.
local function isSelectHash(d, i, reg)
	local incoming = d.incoming
	for j = i - 1, math.max(1, i - 32), -1 do
		local o = d.ins[j]
		if incoming[o] then break end
		if o.name == "KGET" and o.a == reg then
			local v = D.const(d, o.d)
			return v == "#"
		end
		if writesReg(o, reg) then break end
		local p = d.ins[j - 1]
		if p and (p.spec.flags.term or p.spec.c == "jmp") then break end
	end
	return false
end

--- Returns the guard to insert before `o` (or nil) and mutates `o`.
local function rewrite(d, o, pre)
	if not pre then return nil end
	local name = o.name

	local f = T.ARITH_F[name]
	if f then
		local ok = true
		if o.spec.b == "reg" and pre[o.b] ~= T_NUM then ok = false end
		if o.spec.c == "reg" and pre[o.c] ~= T_NUM then ok = false end
		if ok then rename(o, f) end
	elseif name == "UNM" then
		if pre[o.d] == T_NUM then rename(o, "FUNM") end
	elseif CMP_R[name] then
		if pre[o.a] == T_NUM and pre[o.d] == T_NUM then rename(o, CMP_R[name]) end
	elseif CMP_K[name] then
		if pre[o.a] == T_NUM then rename(o, CMP_K[name]) end
	elseif name == "ISEQK" or name == "ISNEK" then
		if pre[o.a] == T_NUM and type(D.const(d, o.d)) == "number" then
			rename(o, name == "ISEQK" and "FEQK" or "FNEK")
		end
	elseif name == "TGETS" then
		if pre[o.b] == T_TAB then rename(o, "TGETH") end
	elseif name == "TSETS" then
		if pre[o.b] == T_TAB then rename(o, "TSETH") end
	elseif name == "TGETV" then
		if pre[o.b] == T_TAB and pre[o.c] == T_NUM then rename(o, "TGETA") end
	elseif name == "TSETV" then
		if pre[o.b] == T_TAB and pre[o.c] == T_NUM then rename(o, "TSETA") end
	elseif name == "CALL" then
		local v = D.cfbOf(d, o)
		if type(v) == "function" and o.c == 2 then
			local natives = d.vm.natives
			local id = natives and natives[v]
			if type(id) == "number" then
				if INTR_NARGS[id] and o.b == INTR_NARGS[id] + 1 then
					rename(o, "INTR")
					o.c = id
				elseif id == 9 and o.b == 3 and isSelectHash(d, d.index[o] or 0, o.a + 1) then
					rename(o, "INTR")
					o.c = id
				end
			end
		end
	end
	return nil
end

function M.run(d)
	local incoming, index = {}, {}
	for i = 1, #d.ins do
		local o = d.ins[i]
		index[o] = i
		if o.target then incoming[o.target] = true end
	end
	d.incoming, d.index = incoming, index

	local list = {}
	for i = 1, #d.ins do
		local o = d.ins[i]
		if o == d.END then
			list[#list + 1] = o
		else
			local g = rewrite(d, o, o.pre)
			if g then list[#list + 1] = g end
			list[#list + 1] = o
		end
	end
	-- A GTAB guard directly in front of TGETH/TSETH is redundant: the handler
	-- re-checks the table and deopts on a miss.  Dropping it removes one
	-- dispatched guard per inner iteration.
	local clean = {}
	for i = 1, #list do
		local o = list[i]
		local nx = list[i + 1]
		if o.role == "hint" and o.name == "GTAB" and nx
			and (nx.name == "TGETH" or nx.name == "TSETH") and nx.b == o.a then
			-- drop
		else
			clean[#clean + 1] = o
		end
	end
	d.ins = clean
end

return M
