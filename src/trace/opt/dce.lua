-- DCE: dead code elimination for a completed trace (PLAN.md "Optimizer"
-- step 6).  Every instruction a snapshot can exit to must survive, and so
-- must anything with an observable side effect: guards (a failing guard is a
-- trace exit), stores, LOOP/PHI (loop-carried structure), and calls that are
-- marked as having side effects.  Everything else is dead if no surviving
-- instruction uses it.
--
-- Dead instructions become NOPs; the array stays dense because refs are
-- snapshot and register-allocation indices.  Constants are never touched.

local IR = require("lj.trace.ir")

local REF_BIAS = IR.REF_BIAS
local OP, MODE = IR.OP, IR.MODE
local NOP, LOOP, PHI = OP.NOP, OP.LOOP, OP.PHI

local function root(J, ref)
	local op = J.op[ref]
	local m = MODE[op]
	if op == LOOP or op == PHI then return true end
	if m and (m.guard or m.store) then return true end
	if J.keep and J.keep[ref] then return true end
	return J.t[ref] % 0x100 >= IR.GUARD
end

--- Eliminate dead instructions in place.  `J.snaps` is the set of exit
--- states; they keep their refs (the recorder may still refer to them).
local function dce(J)
	local mark = {}
	local function need(ref)
		if type(ref) == "number" and ref >= REF_BIAS and ref < J.nins then
			mark[ref] = true
		end
	end
	for i = 1, #J.snaps do
		local snap = J.snaps[i]
		for k = 1, #snap.entries do need(snap.entries[k][2]) end
		for k = 1, #snap.frames do need(snap.frames[k][1]) end
	end
	-- A PHI's back-edge operand is defined *after* it (that is what makes it a
	-- loop), so the backwards sweep cannot discover it from the PHI itself:
	-- mark both operands up front, before anything is swept.
	for ref = REF_BIAS, J.nins - 1 do
		if J.op[ref] == PHI then
			need(J.a[ref])
			need(J.b[ref])
		end
	end
	for ref = REF_BIAS, J.nins - 1 do
		if root(J, ref) then need(ref) end
	end
	-- Backwards, so an operand is only visited after its user marked it.
	for ref = J.nins - 1, REF_BIAS, -1 do
		if mark[ref] then
			need(J.a[ref])
			need(J.b[ref])
		else
			J.op[ref] = NOP
			J.t[ref] = IR.T.NIL
			J.a[ref] = 0
			J.b[ref] = 0
		end
	end
	-- Rebuild the per-op CSE chains without the NOPs, or a later fold (side
	-- traces, loop unrolling) could common against a dead instruction.
	for id = 0, IR.OPN - 1 do J.chain[id] = 0 end
	for ref = REF_BIAS, J.nins - 1 do
		local op = J.op[ref]
		if op ~= NOP then
			J.prev[ref] = J.chain[op]
			J.chain[op] = ref
		end
	end
end

return dce
