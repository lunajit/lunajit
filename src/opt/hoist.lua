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

local GUARD = { [T_NUM] = "GNUM", [T_TAB] = "GTAB" }
local ARITH, BIT, CMP_NUM = {}, {}, {}
for _, n in ipairs({ "ADDVV","SUBVV","MULVV","DIVVV","MODVV","POWVV","IDIVVV",
	"ADDVK","SUBVK","MULVK","DIVVK","MODVK","POWVK","IDIVVK","SUBKV","DIVKV" }) do ARITH[n] = true end
for _, n in ipairs({ "BANDVV","BORVV","BXORVV","SHLVV","SHRVV","SARVV",
	"BANDVK","BORVK","BXORVK","SHLVK","SHRVK","SARVK" }) do BIT[n] = true end
for _, n in ipairs({ "ISLT","ISGE","ISLE","ISGT","ISEQV","ISNEV","ISEQK","ISNEK",
	"ISLTK","ISGEK","ISLEK","ISGTK" }) do CMP_NUM[n] = true end

local function readsReg(o, r)
	local m = o.spec
	if m.a == "reg" and o.a == r then return true end
	if m.b == "reg" and o.b == r then return true end
	if m.c == "reg" and o.c == r then return true end
	if m.d == "reg" and o.d == r then return true end
	return false
end

local function licm(d, loop, startI, endI, mapPc)
	if loop.kind == "iter" then return nil end
	local list = d.ins
	local index = {}
	for i = 1, #list do index[list[i]] = i end
	local leader = {}
	for i = startI, endI do
		local t = list[i].target
		if t and t.bpc < d.ncode and index[t] then leader[index[t]] = true end
	end
	local cand, candType = {}, {}
	local blockStart = startI
	for i = startI, endI do
		local o = list[i]
		if i > startI then
			local p = list[i - 1]
			if leader[i] or p.spec.flags.term or p.spec.flags.pairjmp
				or (p.spec.c == "jmp" and p.name ~= "LOOP") then blockStart = i end
		end
		if blockStart ~= startI then break end
		local t = D.loadType(o)
		if (o.name == "UGET" or o.name == "GGET") and t and GUARD[t] and not o.hoistLoad then
			local r = o.a
			local ok = not d.captured[r]
			for j = startI, i - 1 do
				if readsReg(list[j], r) then ok = false break end
			end
			for j = startI, endI do
				if j ~= i and wroteMask(list[j], r) then ok = false break end
			end
			if ok then cand[#cand + 1] = o candType[o] = t end
		end
	end
	if #cand == 0 then return nil end
	-- LICM is limited to a single-block body: the linear walk below is then
	-- the only path, so the optimistic trust in arithmetic results is
	-- inductive from the real first-iteration state.
	local init = {}
	local prev = list[startI - 1]
	if prev and prev.pre then
		for r = 0, d.proto.framesize - 1 do init[r] = prev.pre[r] end
	end
	if loop.kind == "for" and prev and prev.name == "FORI" then
		for r = prev.a, prev.a + 3 do init[r] = T_NUM end
	end
	for _, o in ipairs(cand) do init[o.a] = candType[o] end
	for i = startI, endI do
		local o = list[i]
		if i < endI and (o.spec.flags.term or o.spec.flags.pairjmp or o.spec.c == "jmp") then
			return nil
		end
		if o.target and o.target ~= loop.bodyStart then
			local ti = index[o.target]
			if ti and ti > startI and ti <= endI then return nil end
		end
	end
	local function check(o, mask, trust)
		local n = o.name
		if ARITH[n] or BIT[n] then
			local ok = true
			if o.spec.b == "reg" and mask[o.b] ~= T_NUM then ok = false end
			if o.spec.c == "reg" and mask[o.c] ~= T_NUM then ok = false end
			if ok then trust[o.a] = true mask[o.a] = T_NUM end
			return ok
		elseif CMP_NUM[n] then
			if mask[o.a] ~= T_NUM then return false end
			return not (o.spec.d == "reg" and mask[o.d] ~= T_NUM)
		elseif n == "UNM" or n == "BNOT" then
			if mask[o.d] ~= T_NUM then return false end
			mask[o.a] = T_NUM
			return true
		elseif n == "LEN" then
			if mask[o.d] ~= T_STR then return false end
			mask[o.a] = T_NUM
			return true
		elseif n == "CAT" then
			for r = o.b, o.c do
				if mask[r] ~= T_STR and mask[r] ~= T_NUM then return false end
			end
			mask[o.a] = T_STR
			return true
		elseif n == "MOV" then
			mask[o.a] = mask[o.d]
			return true
		elseif GUARD_MASK[n] then
			for _, r in ipairs(guardRegs(o)) do mask[r] = GUARD_MASK[n] end
			return true
		elseif n == "TGETV" or n == "TGETS" or n == "TGETI" or n == "TSETV"
			or n == "TSETS" or n == "TSETI" or n == "SELF" or n == "GGET" then
			return false
		else
			if o.writes then
				for _, w in ipairs(o.writes) do mask[w[1]] = w[2] end
			end
			return true
		end
	end
	local trusted = {}
	local safe
	for _ = 1, 4 do
		local mask = {}
		for r = 0, d.proto.framesize - 1 do mask[r] = init[r] end
		for r in pairs(trusted) do mask[r] = T_NUM end
		local newTrust, allSafe = {}, true
		for i = startI, endI do
			local o = list[i]
			if not candType[o] and not check(o, mask, newTrust) then allSafe = false end
		end
		safe = allSafe
		local changed = false
		for r in pairs(newTrust) do
			if not trusted[r] then trusted[r] = true changed = true end
		end
		if not changed then break end
	end
	if not safe then return nil end
	local extra = {}
	for _, o in ipairs(cand) do
		o.bpc, o.pc, o.hoistLoad = mapPc, mapPc, true
		extra[#extra + 1] = o
		local g = newIns(GUARD[candType[o]], mapPc)
		g.a = o.a
		g.role, g.key = "pre", mapPc
		extra[#extra + 1] = g
	end
	return extra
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

	local extra = licm(d, loop, startI, endI, mapPc) or {}

	-- Drop the in-loop copies of hoisted guards (splitting a GNUM2).
	if next(hoistReg) or #extra > 0 then
		local list = {}
		for i = 1, #d.ins do
			local o = d.ins[i]
			if o.hoistLoad then goto skipIns end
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
			::skipIns::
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
	local items = {}
	for _, o in ipairs(extra) do items[#items + 1] = o end
	for _, g in ipairs(guards) do items[#items + 1] = g end
	if loop.kind == "iter" and items[1] then
		-- ITERL is the only entry into a generic-for body, so guards placed
		-- there would run every iteration.  Make them an OSR-only island: the
		-- guards run, then jump to the real body start; ITERL keeps targeting
		-- the body and normal iterations never see the island.
		local jump = newIns("JMP", mapPc)
		jump.a, jump.target = 0, loop.bodyStart
		items[#items + 1] = jump
	end
	for j = #items, 1, -1 do
		table.insert(d.ins, at, items[j])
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
