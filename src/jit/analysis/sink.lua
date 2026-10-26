-- jit.analysis.sink — the fresh-table scalar-replacement proof.
--
-- A `NEWTAB` at the top of a loop body, whose table is only written and read
-- by constant-string GETFIELD/SETFIELD in straight-line code and never
-- escapes (no register move, no call argument, no SETTAB/GETTAB/SELF/LEN,
-- no second write of the register), can keep its fields in frame slots.  The
-- allocation is elided and every field access becomes a slot move.
--
-- Several virtual tables may live in one compiled range, each in its own
-- straight-line live range: a loop body that builds two records per
-- iteration (`local a = {x = i}; local b = {}; b.y = i`) sinks both, and the
-- tables never alias because any read of one register rejects that sink.
-- Every table owns its state slot and its own field slots (the key `x` of
-- two tables is two slots), so their materializations are independent.
--
-- The constructors may carry the compiler's size hints (`NEWTAB a, asize,
-- hsize` is what a table literal `{x = i, y = j}` compiles to); the hints are
-- replayed verbatim at materialization, so the interpreter sees the same
-- preallocated table an unsunk NEWTAB would have built.
--
-- The table object is materialized (one NEWTAB plus a SETTAB per field) in
-- the region's two cold exits -- `rexit` and `bail` -- guarded by a per-sink
-- state slot, so the interpreter always sees a real table in the register
-- and exactly the fields written so far this iteration.  `LJ_NOSINK=1`
-- refuses every sink (the bisection knob) and `LJ_NOSINKMULTI=1` refuses a
-- range holding more than one, restoring the one-table-per-region rule.
--
-- The proof only accepts a live range that is straight-line: no jump target
-- and no branch between the NEWTAB and its last field op, so every iteration
-- that creates the table also executes every field op before the back edge.
-- The register may not be written or read again after the last field op, so
-- at either exit the state slot alone decides whether the table exists.

local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local support = require("lj.jit.analysis.support")
local BINARY, BITALU, BITSH = support.BINARY, support.BITALU, support.BITSH

local M = {}

--- Whether the op reads register `r` (conservatively true for unknown ops).
local function readsReg(ins, r)
	local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
	if op == Op.MOVE or op == Op.UNM or op == Op.NOT or op == Op.BNOT then
		return b == r
	elseif BINARY[op] or BITALU[op] or BITSH[op]
	    or op == Op.IDIV or op == Op.MOD or op == Op.POW
	    or op == Op.EQ or op == Op.LT or op == Op.LE then
		return b == r or c == r
	elseif op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK then
		return b == r
	elseif op == Op.EQK or op == Op.LTK or op == Op.LEK then
		return b == r                 -- the constant index is not a register
	elseif op == Op.JF then
		return a == r
	elseif op == Op.FPREP or op == Op.FLOOP or op == Op.FFLOOP then
		return a == r or a + 1 == r or a + 2 == r
	elseif op == Op.GETFIELD then
		return a == r or b == r
	elseif op == Op.SETFIELD then
		return a == r or b == r
	elseif op == Op.RET then
		if b == 0 then return true end
		return r >= a and r <= a + b - 2
	elseif op == Op.LOADK or op == Op.NEWTAB or op == Op.JMP
	    or op == Op.GETUPV then
		return false
	end
	return true   -- opaque: assume the worst
end

--- Ops that cannot observe the allocation or escape the table.  Anything
--- else in the region rejects the sink (a call, say, would also make the
--- elided allocation visible to `collectgarbage("count")`).
local function harmless(op)
	return op == Op.MOVE or op == Op.LOADK or op == Op.JMP or op == Op.JF
	    or BINARY[op] or BITALU[op] or BITSH[op]
	    or op == Op.IDIV or op == Op.MOD or op == Op.POW
	    or op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK
	    or op == Op.UNM or op == Op.NOT or op == Op.BNOT
	    or op == Op.EQ or op == Op.LT or op == Op.LE
	    or op == Op.EQK or op == Op.LTK or op == Op.LEK
	    or op == Op.FPREP or op == Op.FLOOP or op == Op.FFLOOP
end

--- Table and call ops that are only acceptable in a region that sinks (they
--- either belong to an accepted sink or they make the elision observable).
local TABLE_OPS = {
	[Op.NEWTAB] = true, [Op.GETFIELD] = true, [Op.SETFIELD] = true,
	[Op.GETTAB] = true, [Op.SETTAB] = true, [Op.SELF] = true,
	[Op.LEN] = true, [Op.CONCAT] = true, [Op.SETLIST] = true,
	[Op.SETLISTK] = true, [Op.NEWREC] = true, [Op.CALL] = true,
	[Op.VARARG] = true, [Op.CLOSURE] = true, [Op.SETUPV] = true,
	[Op.GETUPV] = true, [Op.CLOSE] = true,
}

--- The straight-line live range of the table a NEWTAB at `i` builds, or nil
--- when it is observed or escapes.  `fe` maps the op pc to its field access
--- with a table-local slot index; `order` is that index order.
local function proveRange(ops, writeBase, writeCount, strs, targets, chainSkip,
                          first, last, i)
	local a = ops[i][2]
	local fields, order, fe = {}, {}, {}
	local lastUse = i
	local minTarget, minBranch
	-- Field slots are keyed by the key string, not by the constant index:
	-- one key spelled twice must share one slot.
	local function field(k)
		if type(k) ~= "number" or strs[k] == nil then return nil end
		local key = strs[k]
		local idx = fields[key]
		if not idx then
			idx = #order + 1
			fields[key] = idx
			order[idx] = { k = k, key = key }
		end
		return idx
	end
	for j = i + 1, last do
		local jins = ops[j]
		if not jins then return nil end
		-- Compare/branch fusion skips the JF of an LT/LE...JF pair: the
		-- comparison emitter performs the branch.  The JF itself is a pure
		-- branch and the pair's only write is the comparison's, which the
		-- write-span check below still sees.  Every other skipped op (an
		-- inlined call chain) stays opaque to the proof.
		if chainSkip[j] and jins[1] ~= Op.JF then return nil end
		if targets[j] and not minTarget then minTarget = j end
		local op, a2, b2, c2 = jins[1], jins[2], jins[3], jins[4]
		local wb, wc = writeBase[j], writeCount[j]
		if wc < 0 then return nil end
		if wc > 0 and a >= wb and a <= wb + wc - 1 then
			return nil      -- the register is reused: not a live range
		end
		if op == Op.SETFIELD and a2 == a then
			if b2 == a then return nil end
			local idx = field(c2)
			if not idx then return nil end
			fe[j] = { set = true, idx = idx, key = c2 }
			lastUse = j
		elseif op == Op.GETFIELD and b2 == a then
			if a2 == a then return nil end
			local idx = field(c2)
			if not idx then return nil end
			fe[j] = { get = true, idx = idx, key = c2 }
			lastUse = j
		elseif readsReg(jins, a) then
			return nil          -- escapes or is observed
		end
		if (op == Op.JMP or op == Op.JF
		   or op == Op.FPREP or op == Op.FLOOP or op == Op.FFLOOP)
		   and (not minBranch or j < minBranch) then
			minBranch = j
		end
	end
	-- Straight-line live range: no jump may enter it after its first op and
	-- no branch may leave it before its last use.  Both are judged once the
	-- last use is known, so a branch seen early does not slip through when a
	-- later field op extends the range.
	if minTarget and minTarget <= lastUse then return nil end
	if minBranch and minBranch < lastUse then return nil end
	if lastUse == i or #order == 0 then return nil end
	local ins = ops[i]
	return {
		reg = a, newtab = i, lastUse = lastUse,
		order = order, fe = fe,
		asize = ins[3], hsize = ins[4],
	}
end

---@param plan table
function M.analyze(plan)
	if os.getenv("LJ_NOSINK") then return end
	if plan.setupvUnsafe or plan.hasClosure then return end
	local ops, writeBase, writeCount = plan.ops, plan.writeBase, plan.writeCount
	local strs, targets, chainSkip = plan.strs, plan.targets, plan.chainSkip
	local first, last = plan.first, plan.last
	local list, newtabAt, fieldAt = {}, {}, {}
	local slotCount = 0

	local cands = {}
	for i = first, last do
		local ins = ops[i]
		if ins and ins[1] == Op.NEWTAB and not chainSkip[i] then
			local c = proveRange(ops, writeBase, writeCount, strs, targets,
				chainSkip, first, last, i)
			if c then cands[#cands + 1] = c end
		end
	end
	if #cands == 0 then return end
	if os.getenv("LJ_NOSINKMULTI") and #cands > 1 then return end

	-- The rest of the region must not hide a call or a table op outside the
	-- accepted sinks: it would make an elided allocation observable.  The
	-- union test is global because one stray call disqualifies every sink.
	local newtabOwn, fieldOwn = {}, {}
	for _, c in ipairs(cands) do
		newtabOwn[c.newtab] = true
		for j in pairs(c.fe) do fieldOwn[j] = true end
	end
	for j = first, last do
		local o = ops[j] and ops[j][1]
		if not o then return end
		if TABLE_OPS[o] then
			if not (newtabOwn[j] or fieldOwn[j]) then return end
		elseif not harmless(o) and o ~= Op.RET then
			return
		end
	end

	-- Only now allocate frame slots: a rejected range costs nothing.
	for _, c in ipairs(cands) do
		c.stateIdx = slotCount
		slotCount = slotCount + 1
		for idx = 1, #c.order do
			c.order[idx].gidx = slotCount
			slotCount = slotCount + 1
		end
		local fl = {}
		for idx = 1, #c.order do
			local e = c.order[idx]
			fl[idx] = { key = e.k, idx = e.gidx }
		end
		local sink = {
			reg = c.reg, newtab = c.newtab, lastUse = c.lastUse,
			fields = fl, stateIdx = c.stateIdx,
			asize = c.asize, hsize = c.hsize,
		}
		list[#list + 1] = sink
		newtabAt[c.newtab] = sink
		for j, e in pairs(c.fe) do
			fieldAt[j] = {
				set = e.set, get = e.get, key = e.key,
				idx = c.order[e.idx].gidx,
			}
		end
	end

	if #list > 0 and os.getenv("LJ_SINKDEBUG") then
		io.stderr:write("sink: ", #list, " table(s), ",
			plan.region and "region" or "function", "\n")
	end
	-- One extra slot holds the resume pc across the materialization's
	-- runtime calls (the region bail protocol returns it in rax).
	plan.sinkPcIdx = slotCount
	slotCount = slotCount + 1
	plan.sinkList = list
	plan.sinkNewtab = newtabAt
	plan.sinkField = fieldAt
	plan.sinkSlotCount = slotCount
end

return M
