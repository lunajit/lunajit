-- jit.analysis.region — the layout proofs and state needed to compile a
-- loop region: loopRegs, numeric-for state, hoistable registers, shape
-- guards, and the sealed-callee proof.  Emission for the prologue guards
-- lives in emit/init.lua; the sealed-callee latch in emit/calls.lua.
-- Extracted verbatim from codegen.lua (UNITS.md U18).

local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local support = require("lj.jit.analysis.support")
local BINARY, BITALU, BITSH = support.BINARY, support.BITALU, support.BITSH
local RT_OPS, OPAQUE = support.RT_OPS, support.OPAQUE
local NUMERIC_RESULT, NUMERIC_RET = support.NUMERIC_RESULT, support.NUMERIC_RET
local reflect = require("lj.jit.reflect")
local F_PTR, F_STR = reflect.F_PTR, reflect.F_STR
local traceCall = reflect.traceCall
local liveRegister = reflect.liveRegister

local M = {}

-- ============================================================================
-- The loop slot cache: promote the hottest numeric registers of a region into
-- XMM9-15 for the length of the region, so a loop's arithmetic no longer
-- round-trips through its frame slots (a run of load/addsd/store per op, with
-- the store-to-load forward on the loop-carried critical path).
--
-- The cache is a shadow copy, not a register allocator: each promoted slot is
-- loaded once before the region, every op computes straight into the register,
-- and the slot is stored back at each region exit, so the interpreter always
-- sees the frame it expects.  Two proofs keep that sound:
--   * whole region -- nothing may call out, because a C call is free to clobber
--     XMM9-15 (CACHEABLE_OPS below), and no write span may have dynamic width
--     (CALL/VARARG), which could not be matched against a promote list;
--   * per register -- every write span covering it must come from an op that
--     emits a double store, so the shadow copy can never drift from the slot
--     (a MOVE, a LOADK or UNM writes a boxed value and disqualifies the slot).
-- LJ_NOSLOTCACHE=1 refuses every cache, the bisection knob for the same kind of
-- A/B the other LJ_NO* switches provide.
-- ============================================================================

--- Ops that neither call a runtime helper nor hand the frame pointer to one.
--- A string LOADK is the one call hiding behind an otherwise plain op; it is
--- rejected separately.
local CACHEABLE_OPS = {
	[Op.MOVE] = true, [Op.LOADK] = true,
	[Op.ADD] = true, [Op.SUB] = true, [Op.MUL] = true, [Op.DIV] = true,
	[Op.IDIV] = true, [Op.MOD] = true,
	[Op.ADDK] = true, [Op.SUBK] = true, [Op.MULK] = true, [Op.MODK] = true,
	[Op.BAND] = true, [Op.BOR] = true, [Op.BXOR] = true, [Op.BNOT] = true,
	[Op.SHL] = true, [Op.SHR] = true, [Op.SAR] = true, [Op.UNM] = true,
	[Op.NOT] = true, [Op.EQ] = true, [Op.LT] = true, [Op.LE] = true,
	[Op.EQK] = true, [Op.LTK] = true, [Op.LEK] = true,
	[Op.JMP] = true, [Op.JF] = true,
	[Op.FPREP] = true, [Op.FLOOP] = true, [Op.FFLOOP] = true,
}

--- Ops whose write is emitted as a double store (or, for FPREP, as no store at
--- all), so the cached copy can never drift from the slot.
local STORESD_WRITER = {}
for _, t in ipairs({ BINARY, BITALU, BITSH }) do
	for op in pairs(t) do STORESD_WRITER[op] = true end
end
for _, op in ipairs({ Op.IDIV, Op.MOD, Op.ADDK, Op.SUBK, Op.MULK, Op.MODK,
                      Op.BNOT, Op.FPREP, Op.FLOOP, Op.FFLOOP }) do
	STORESD_WRITER[op] = true
end

--- XMM registers the cache may use: 0-3 are the emitters' temporaries, 4-5
--- are unused but next to them, 6-7 hold a numeric for's step and limit, and
--- 8 marshals call arguments in emit/calls.lua.
local CACHE_XMM = { 9, 10, 11, 12, 13, 14, 15 }

--- The pcs the J5 LICM chain owns: its two CALLs (emitted as a load and a
--- store) and the SELF/MOVE setup ops the prologue replays.  They call nothing,
--- so a region whose only non-cacheable ops are these can still keep its hot
--- registers in XMM.  Empty unless the chain was actually hoisted.
---@param plan table
---@return table
local function licmPcs(plan)
	local li = plan.luaInline
	local set = {}
	if not li or not li.licm then return set end
	for i in pairs(li.sites) do set[i] = true end
	for i in pairs(li.skip) do set[i] = true end
	return set
end

--- Chooses the region's promoted registers, hottest first.
---@param plan table
---@return table[]?
local function chooseSlotCache(plan)
	if os.getenv("LJ_NOSLOTCACHE") then return nil end
	local ops, consts, strs = plan.ops, plan.consts, plan.strs
	local first, last, maxReg = plan.first, plan.last, plan.maxReg
	local writeBase, writeCount = plan.writeBase, plan.writeCount
	local hoisted, forState = plan.hoisted, plan.forState
	local owned = licmPcs(plan)

	for i = first, last do
		if owned[i] then goto continue end
		local ins = ops[i]
		if not CACHEABLE_OPS[ins[1]] then return nil end
		if ins[1] == Op.LOADK then
			local k = ins[3]
			if k >= 1 and k <= #consts and not consts[k] and strs[k] then return nil end
		elseif ins[1] == Op.EQK then
			-- A string constant interns through a runtime call, which may
			-- clobber the cached XMM registers.
			local k = ins[4]
			if k >= 1 and k <= #consts and strs[k] then return nil end
		end
		::continue::
	end

	local blocked = {}
	for i = first, last do
		if owned[i] then goto continue end
		local wb, wc = writeBase[i], writeCount[i]
		if wc < 0 then return nil end
		if wc > 0 and not STORESD_WRITER[ops[i][1]] then
			for r = wb, wb + wc - 1 do blocked[r] = true end
		end
		::continue::
	end

	local reads = {}
	local function bump(r)
		if r and r >= 0 and r <= maxReg then reads[r] = (reads[r] or 0) + 1 end
	end
	for i = first, last do
		if owned[i] then goto continue end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if BINARY[op] or BITALU[op] or BITSH[op]
		   or op == Op.IDIV or op == Op.MOD or op == Op.POW
		   or op == Op.EQ or op == Op.LT or op == Op.LE then
			bump(b) bump(c)
		elseif op == Op.EQK or op == Op.LTK or op == Op.LEK then
			bump(b)                        -- the constant index is not a register
		elseif op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK
		    or op == Op.MOVE or op == Op.UNM or op == Op.NOT or op == Op.BNOT then
			bump(b)
		elseif op == Op.FPREP or op == Op.FLOOP or op == Op.FFLOOP then
			bump(a) bump(a + 1) bump(a + 2)
		end
		::continue::
	end

	local rs = {}
	for r = 1, maxReg do
		if reads[r] and not blocked[r] and (hoisted[r] or forState[r]) then
			rs[#rs + 1] = r
		end
	end
	table.sort(rs, function(x, y)
		if reads[x] ~= reads[y] then return reads[x] > reads[y] end
		return x < y
	end)

	local cache = {}
	for k = 1, #CACHE_XMM do
		local r = rs[k]
		if not r then break end
		cache[k] = { off = support.slot(r), xmm = CACHE_XMM[k] }
	end
	if #cache == 0 then return nil end
	return cache
end

---@param plan table
function M.analyze(plan)
	local ops, strs, consts = plan.ops, plan.strs, plan.consts
	local first, last, region = plan.first, plan.last, plan.region
	local maxReg = plan.maxReg
	local chainSkip, inlineInfo = plan.chainSkip, plan.inlineInfo
	local writeBase, writeCount = plan.writeBase, plan.writeCount
	local constIsNum = support.constIsNumFor(consts)
	local loopRegs = false
	if region then
		local owned = licmPcs(plan)
		loopRegs = true
		for j = first + 1, last - 1 do
			if owned[j] then goto continue end
			local o = ops[j][1]
			if o == Op.CALL or o == Op.CONCAT or o == Op.LEN or o == Op.SETLIST
			   or o == Op.SETLISTK or o == Op.CLOSURE or o == Op.VARARG
			   or o == Op.FPREP or o == Op.FLOOP or o == Op.FFLOOP
			   or RT_OPS[o] or inlineInfo[j] then
				loopRegs = false
				break
			end
			::continue::
		end
	end
	plan.loopRegs = loopRegs

	local forState = plan.forState
	if region then
		local ins0 = ops[first]
		if ins0 and ins0[1] == Op.FPREP then
			local a = ins0[2]
			forState[a], forState[a + 1], forState[a + 2] = true, true, true
			for j = first + 1, last do
				local wb, wc = writeBase[j], writeCount[j]
				if wc < 0 then
					forState = {}
					break
				end
				-- Any write (even a numeric result) invalidates the proof;
				-- before the exact spans this branch could never clear an
				-- entry, because `w[a] and nil or forState[a]` is not a
				-- ternary in Lua (see the golden note, UNITS.md U24).
				local op = ops[j][1]
				local loopOp = op == Op.FLOOP or op == Op.FFLOOP
				-- The loop op's own counter write is numeric and does not
				-- invalidate the proof.  A body write does, even when its
				-- result is numeric; the loop op guards state-unsafe loops.
				if wc > 0 and not loopOp then
					local wl = wb + wc - 1
					if a >= wb and a <= wl then forState[a] = nil end
					if a + 1 >= wb and a + 1 <= wl then forState[a + 1] = nil end
					if a + 2 >= wb and a + 2 <= wl then forState[a + 2] = nil end
				end
				if not (forState[a] or forState[a + 1] or forState[a + 2]) then break end
			end
		end
	end
	plan.forState = forState

	local hoisted = {}
	local shape = {}
	if region then
		local unsafe = {}
		for i = first, last do
			if not chainSkip[i] then
				local ins = ops[i]
				local wb, wc = writeBase[i], writeCount[i]
				if wc < 0 then
					for r = 0, maxReg do unsafe[r] = true end
				elseif wc > 0 then
					local num = NUMERIC_RESULT[ins[1]]
						or (inlineInfo[i] and NUMERIC_RET[inlineInfo[i].plan.ret])
						or (ins[1] == Op.LOADK and constIsNum(ins[3]))
					if not num then
						for r = wb, wb + wc - 1 do unsafe[r] = true end
					end
				end
			end
		end
		if not os.getenv("LJ_NOSHAPE") then
			-- `shape` is a deoptimization hint, not a proof: the prologue
			-- verifies O_TAB and bails to the interpreter otherwise, which
			-- is why the table emitters may then skip their own kind check.
			-- That would also bail on every cdata array/pointer GETTAB, so
			-- when the hot-trigger feedback shows the operand is not a
			-- table, leave it unshaped: the generic emitters then take the
			-- cdata fast path (or the helper) with their own guards.  No
			-- feedback keeps the historical table assumption.
			local regs, nregs = nil, nil
			local live = plan.live
			if live and type(live.regs) == "number" then
				regs, nregs = live.regs, live.nregs
			end
			local function maybeShape(r)
				if r < 1 or unsafe[r] then return end
				if regs then
					local d = liveRegister(regs, r, nregs)
					if d and d.kind ~= "table" then return end
				end
				shape[r] = true
			end
			for i = first, last do
				local ins = ops[i]
				local op, a, b = ins[1], ins[2], ins[3]
				if op == Op.SETTAB then
					maybeShape(a)
				elseif op == Op.GETTAB then
					maybeShape(b)
				end
			end
		end

		local function want(r)
			if r >= 1 and r <= maxReg and not unsafe[r] then hoisted[r] = true end
		end
		for i = first, last do
			if not chainSkip[i] then
				local ins = ops[i]
				local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
				if BINARY[op] or op == Op.IDIV or op == Op.MOD or op == Op.POW
				   or BITALU[op] or BITSH[op] then
					want(b) want(c)
				elseif op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK
				    or op == Op.EQK or op == Op.LTK or op == Op.LEK then
					want(b)
				elseif op == Op.CALL and inlineInfo[i] then
					for j = 1, inlineInfo[i].plan.nargs do want(a + j) end
				end
			end
		end
		local rs = {}
		for r in pairs(hoisted) do rs[#rs + 1] = r end
		for r in pairs(shape) do rs[#rs + 1] = r end
		table.sort(rs)

		local sealed = region ~= nil
		local calleeSite
		if sealed then
			for i = first, last do
				local ins = ops[i]
				local inf = inlineInfo[i]
				local exempt = inf ~= nil and ins[1] == Op.CALL
				if not chainSkip[i] and not exempt
				   and (OPAQUE[ins[1]] or ins[1] == Op.SELF
				        or (ins[1] == Op.CALL and not inf)) then
					sealed = false break
				end
				if inf then
					if not inf.guardv or calleeSite then sealed = false break end
					for _, ty in ipairs(inf.plan.args) do
						if ty == F_PTR or ty == F_STR then sealed = false break end
					end
					if not sealed then break end
					calleeSite = i
				end
			end
		end
		local calleeSkip
		if sealed and calleeSite then
			calleeSkip = traceCall(ops, strs, consts, calleeSite).skip
			local ca = ops[calleeSite][2]
			local written = {}
			for _, p in ipairs(calleeSkip) do written[p] = true end
			for i = first, last do
				if i ~= calleeSite and not written[i] then
					local wb, wc = writeBase[i], writeCount[i]
					if wc < 0 or (wc > 0 and ca >= wb and ca <= wb + wc - 1) then
						sealed = false break
					end
				end
			end
		end
		plan.hoisted, plan.shape, plan.hoistedRs = hoisted, shape, rs
		plan.sealed, plan.calleeSite, plan.calleeSkip = sealed, calleeSite, calleeSkip
		if plan.loopRegs then plan.slotCache = chooseSlotCache(plan) end
	end
end

return M
