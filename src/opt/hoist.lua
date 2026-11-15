-- Guard hoisting: innermost loop first, move a guard on a loop-invariant
-- register (or one the loop only rewrites with values of the guarded type,
-- given the entry register already has that type) into a preheader, then drop
-- the now-redundant in-loop copies.
--
-- A preheader is not an opcode: the guarded check is ordinary code placed
-- immediately before the loop body (FORL/ITERL) or before the LOOP header.
-- Back-edges keep their target, so they skip the preheader.  OSR enters the
-- preheader (emit picks the first word whose map is the loop-body-start pc),
-- which is why the preheader guards map to that pc.
--
-- Guards on registers captured by a nested closure are never hoisted: a call
-- inside the loop can rewrite the register through the upvalue.
---
---@module "lj.opt.hoist"

local D = require("lj.opt.decode")

local M = {}

local T_NUM, T_STR, T_TAB = D.T_NUM, D.T_STR, D.T_TAB
local GUARD_MASK = { GNUM = T_NUM, GNUM2 = T_NUM, GSTR = T_STR, GTAB = T_TAB }

local function newIns(name, bpc)
	return { name = name, spec = D.BYNAME[name], bpc = bpc, pc = bpc, hint = 0 }
end

local function guardRegs(g)
	if g.name == "GNUM2" then
		local regs, seen = {}, {}
		for _, r in ipairs({ g.a, g.b, g.c }) do
			if not seen[r] then seen[r] = true; regs[#regs + 1] = r end
		end
		return regs
	end
	return { g.a }
end

local function indexList(d)
	local idx, nxt = {}, {}
	for i = 1, #d.ins do
		local o = d.ins[i]
		idx[o] = i
		nxt[o] = d.ins[i + 1]
	end
	return idx, nxt
end

--- Whether `o` may write register `r`; returns found, mask (false = unknown).
local function wroteMask(o, r)
	if o.writes then
		local found, m = false, nil
		for _, w in ipairs(o.writes) do
			if w[1] == r then found, m = true, w[2] end
		end
		return found, m
	end
	-- Unreachable code: no dataflow facts.  Fall back to the operand shape.
	local a = o.spec.a
	if a == "dst" and o.a == r then return true, false end
	if o.name == "KNIL" and r >= o.a and r <= o.d then return true, false end
	if a == "base" then
		local n = o.name
		if n == "CALL" or n == "ITERC" or n == "ITERN" or n == "ITERI" then
			local last = o.c == 0 and 250 or (o.a + (o.c or 1) - 2)
			if r >= o.a and r <= last then return true, false end
		elseif n == "VARG" then
			if o.b == 0 or r <= o.a + o.b - 2 then
				if r >= o.a then return true, false end
			end
		elseif n == "SELF" and r == o.a + 1 then
			return true, false
		end
	end
	return false, nil
end

--- Whether a guard on `r` asking for `want` can move to the preheader.
local function canHoist(d, r, want, startI, endI, bodyStart)
	if d.captured[r] then return false end
	local wrote = false
	for i = startI, endI do
		local o = d.ins[i]
		if not GUARD_MASK[o.name] then
			local found, mask = wroteMask(o, r)
			if found then
				-- A hint-derived type is what its own guard proves; removing
				-- that guard would leave the speculation unchecked.
				if o.hintGuard and o.hintGuard.a == r then return false end
				if mask ~= want then return false end
				wrote = true
			end
		end
	end
	if not wrote then return true end
	local pre = bodyStart.pre
	return pre ~= nil and pre[r] == want
end

--- Splices the hoistable guards of one loop and records its OSR entry.
---
--- Besides moving in-loop guards, every loop gets a preheader guard for each
--- register whose type at the loop body start is already proven NUM or TAB:
--- baseline execution does not run the RBO guard that proved it, so an OSR
--- entry (the interpreter jumping into this code mid-loop) has to re-check the
--- registers the lowered ops rely on.
local function hoistLoop(d, loop)
	local mapPc = loop.kind == "loop" and loop.header.pc or loop.bodyStart.pc
	local idx = indexList(d)
	local startI = idx[loop.bodyStart] or idx[loop.header]
	local endI
	if loop.kind == "loop" then
		endI = (idx[loop.endIns] or #d.ins) - 1
	else
		endI = idx[loop.latch]
	end
	if not startI or not endI or endI < startI then return end

	local hoistReg, hoistMask = {}, {}
	if loop.kind ~= "iter" then
		-- A generic-for body is only entered through its ITERL back-edge, so a
		-- hoisted guard would also be checked every iteration; keep those
		-- in place and only add the OSR guards below.
		for i = startI, endI do
			local g = d.ins[i]
			local want = GUARD_MASK[g.name]
			if want and g.pre then
				for _, r in ipairs(guardRegs(g)) do
					if not hoistReg[r] and canHoist(d, r, want, startI, endI, loop.bodyStart) then
						hoistReg[r], hoistMask[r] = true, want
					end
				end
			end
		end
	end

	local pre = {}
	local function addPre(r, name)
		if pre[r] then return end
		pre[r] = { name = name, spec = D.BYNAME[name], a = r,
			bpc = mapPc, pc = mapPc, hint = 0, role = "pre", key = mapPc }
	end
	for i = startI, endI do
		local g = d.ins[i]
		local want = GUARD_MASK[g.name]
		if want then
			for _, r in ipairs(guardRegs(g)) do
				if hoistReg[r] and hoistMask[r] == want then
					addPre(r, g.name == "GNUM2" and "GNUM" or g.name)
				end
			end
		end
	end
	local entry = loop.bodyStart.pre
	if entry then
		for r = 0, d.proto.framesize - 1 do
			if entry[r] == T_NUM then addPre(r, "GNUM")
			elseif entry[r] == T_TAB then addPre(r, "GTAB") end
		end
	end

	-- Drop the in-loop copies of hoisted guards (splitting a GNUM2).
	if next(hoistReg) then
		local list = {}
		for i = 1, #d.ins do
			local o = d.ins[i]
			local want = GUARD_MASK[o.name]
			local keep = true
			if want then
				local regs = guardRegs(o)
				local kept = {}
				for _, r in ipairs(regs) do
					if not (hoistReg[r] and hoistMask[r] == want) then kept[#kept + 1] = r end
				end
				if #kept == #regs then
					keep = true
				elseif #kept == 0 then
					keep = false
				elseif o.name ~= "GNUM2" then
					keep = false
				elseif #kept == 1 then
					o.name, o.spec = "GNUM", D.BYNAME.GNUM
					o.a, o.b, o.c = kept[1], 0, 0
					keep = true
				else
					o.a, o.b, o.c = kept[1], kept[1], kept[2]
					keep = true
				end
			end
			if keep then list[#list + 1] = o end
		end
		d.ins = list
	end

	-- Insert the preheader before the body start (FOR/ITER) or before the LOOP
	-- header, so the first iteration falls through it while later entries land
	-- after it.  ITERL is the only entry into a generic-for body, so retarget
	-- it at the preheader instead.
	local idx2 = indexList(d)
	local at = idx2[loop.kind == "loop" and loop.header or loop.bodyStart]
	if not at then return end
	local guards = {}
	for _, g in pairs(pre) do guards[#guards + 1] = g end
	table.sort(guards, function(x, y) return x.a < y.a end)
	if loop.kind == "iter" and guards[1] then
		-- ITERL is the only entry into a generic-for body, so guards placed
		-- there would run every iteration.  Make them an OSR-only island: the
		-- guards run, then jump to the real body start; ITERL keeps targeting
		-- the body and normal iterations never see the island.
		local jump = newIns("JMP", mapPc)
		jump.a, jump.target = 0, loop.bodyStart
		guards[#guards + 1] = jump
	end
	for j = #guards, 1, -1 do
		table.insert(d.ins, at, guards[j])
	end
	d.osr[#d.osr + 1] = { base = loop.bodyStart.pc, key = mapPc }
end

function M.run(d)
	d.osr = {}
	local loops = d.loops
	table.sort(loops, function(x, y)
		return (x.endIns.pc - x.bodyStart.pc) < (y.endIns.pc - y.bodyStart.pc)
	end)
	for _, loop in ipairs(loops) do hoistLoop(d, loop) end
end

return M
