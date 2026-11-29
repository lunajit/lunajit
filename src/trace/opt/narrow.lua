-- Narrowing: integer specialization of the numeric FOR loop and of the
-- arithmetic feeding indices, the restricted port of lj_opt_narrow.c.
--
-- Three things are done, and nothing else:
--
--   * FOR index as INT.  If the four FOR slots hold int32-valued numbers when
--     the trace starts, the loop index, limit, step and visible slot are
--     loaded with guarded INT SLOADs (the guard both checks the number type
--     and that the double is an exact int32).  The step direction is guarded,
--     the index add is ADDOV (overflow exits back to the interpreter), and
--     the limit compare is done in INT.  A non-integral limit makes the entry
--     guard exit; the interpreter then runs the loop with doubles.
--   * Array index CONV NUM->INT elimination: when an array key is already an
--     INT ref (the FOR index), the guarded CONV is skipped.  Additionally,
--     when the key is exactly the FOR visible slot of a positive-step loop
--     whose table slot is never assigned, the per-iteration bounds check is
--     replaced by the loop-invariant range proof asize >= limit and
--     start >= 1, so the bounds guard hoists out of the loop.
--   * ADD/SUB of two INT refs (one of them an integral constant) become
--     ADDOV/SUBOV with an overflow guard: exact for the double semantics
--     (overflow exits to the interpreter), and cheap for index arithmetic.
--
-- Snapshot entries for INT refs are already restored as doubles by the
-- backend (exit-state kind GPR_INT), so no extra work is needed there.
--
-- The recorder owns emission and snapshots; it hands this module an API table
-- (s.api) with emit/guard/numSlot/sloadInt/fail.  Bit operations are not used.

local IR = require("lj.trace.ir")

local T = IR.T
local GUARD = IR.GUARD
local rawmath = package and package.loaded and package.loaded["lj.rawmath"]
	or math
local floor = rawmath.floor

local M = {}

local INT_MIN, INT_MAX = -2147483648, 2147483647

--- True for an int32-valued Lua number.
function M.isInt32(x)
	if type(x) ~= "number" or x ~= x then return false end
	if x ~= floor(x) then return false end
	return x >= INT_MIN and x <= INT_MAX
end

local function basetype(t) return t % 32 end

--- Set up FOR loop narrowing.  `a` is the FOR base register; s.api.sloadInt
--- loads a slot as integer at the entry pc.  Returns true when the loop was
--- narrowed (s.forInt, s.forIdxRef, s.forLimitRef, s.forStepRef, s.forExtRef
--- are then set).  Otherwise emits the numeric direction guard and returns
--- false.
function M.setup(s, a)
	local J, api = s.J, s.api
	local vm = s.vm

	if s.assigned[a] or s.assigned[a + 1] or s.assigned[a + 2]
		or s.assigned[a + 3] then
		-- The body writes the hidden FOR slots: not a plain numeric loop.
		return false
	end
	local idxv, limv = vm.slot(a), vm.slot(a + 1)
	local stepv, extv = vm.slot(a + 2), vm.slot(a + 3)
	if not (M.isInt32(idxv) and M.isInt32(limv) and M.isInt32(stepv)
		and M.isInt32(extv)) or stepv == 0 then
		return false
	end

	s.forInt = true
	s.forStepPos = stepv > 0
	s.forIdxRef = api.sloadInt(s, a)
	s.forLimitRef = api.sloadInt(s, a + 1)
	s.forStepRef = api.sloadInt(s, a + 2)
	local ext = api.sloadInt(s, a + 3)
	s.forExtRef = ext

	api.guard(s, s.entryPc, stepv > 0 and "GT" or "LT", T.INT + GUARD,
		s.forStepRef, J:kint(0))
	if stepv > 0 then
		-- Every visible index of this trace invocation is >= the entry index
		-- (positive step, ADDOV bounds the addition), so one entry check
		-- proves the lower bound for all iterations.  Mark it so the loop
		-- copy keeps it out of the body; it cannot fail later.
		local g = api.guard(s, s.entryPc, "GE", T.INT + GUARD,
			s.forIdxRef, J:kint(1))
		if g then s.hoist[g] = true end
	end
	return true
end

--- Emit/return the FOR values used by the loop close.  Returns idx, limit,
--- step and whether they are INT refs.
function M.forVals(s, a)
	if s.forInt then
		return s.forIdxRef, s.forLimitRef, s.forStepRef, true
	end
	local api = s.api
	return api.numSlot(s, a), api.numSlot(s, a + 1), api.numSlot(s, a + 2),
		false
end

--- An integral number constant as KINT when the other operand is INT, KINT
--- or KNUM as appropriate.  `other` may be nil when there is no other side.
function M.numConst(s, v, other)
	local J = s.J
	if M.isInt32(v) and other and basetype(J.t[other]) == T.INT then
		return J:kint(v)
	end
	return J:knum(v)
end

--- Convert an array-key ref to an INT index.  Already-INT refs skip the
--- guarded CONV entirely (the FOR index narrowing case).
function M.index(s, pc, keyRef)
	local J = s.J
	if basetype(J.t[keyRef]) == T.INT then return keyRef end
	local idx = s.api.guard(s, pc, "CONV", T.INT + GUARD, keyRef,
		IR.convmode(T.NUM, T.INT))
	if not idx then s.api.fail("conv") end
	return idx
end

--- True when `keyRef` is the narrowed FOR visible slot and the invariant
--- range checks make the per-iteration bounds check unnecessary.  Emits the
--- invariant asize >= limit guard on first use (fold CSEs it afterwards).
function M.arrayInBounds(s, pc, tabSlot, keyRef, tabRef)
	if not s.forInt or not s.forStepPos then return false end
	if keyRef ~= s.forExtRef then return false end
	if s.assigned[tabSlot] then return false end
	local J, api = s.J, s.api
	local asize = api.emit(s, "FLOAD", T.INT, tabRef, 2) -- Table.asize
	if not asize then api.fail("arith") end
	api.guard(s, pc, "UGE", T.INT + GUARD, asize, s.forLimitRef)
	return true
end

--- Compute an ADD/SUB whose operand refs may be INT.  Returns the result ref
--- when the integer path applies, or nil for the caller's NUM fallback.
function M.arith(s, pci, name, x, y)
	if name ~= "ADD" and name ~= "SUB" then return nil end
	local J = s.J
	if basetype(J.t[x]) ~= T.INT or basetype(J.t[y]) ~= T.INT then
		return nil
	end
	if J:isconst(x) and J:isconst(y) then
		local v = name == "ADD" and J.kvals[x] + J.kvals[y]
			or J.kvals[x] - J.kvals[y]
		if M.isInt32(v) then return J:kint(v) end
		return J:knum(v)
	end
	local op = name == "ADD" and "ADDOV" or "SUBOV"
	local r = s.api.guard(s, pci, op, T.INT + GUARD, x, y)
	return r
end

return M
