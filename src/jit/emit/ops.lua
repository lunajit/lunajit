-- jit.emit.ops — the per-op dispatch.  ONE dispatch loop per compile; the op
-- bodies live in ops_core/ops_control/ops_misc and their entry points are
-- bound to locals once per compile, so the hot loop never indexes a table per
-- op.  The write-span/numeric-register bookkeeping stays here because it runs
-- after every op regardless of its group (UNITS.md U18, U25).

local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local support = require("lj.jit.analysis.support")
local slot = support.slot
local asm = require("lj.asm")
local NUMERIC_RESULT, NUMERIC_RET = support.NUMERIC_RESULT, support.NUMERIC_RET
local core = require("lj.jit.emit.ops_core")
local control = require("lj.jit.emit.ops_control")
local misc = require("lj.jit.emit.ops_misc")

local M = {}

---@param e table
function M.emit(e)
	local m, plan = e.m, e.plan
	local ops = plan.ops
	local first, last, region = plan.first, plan.last, plan.region
	local targets, chainSkip = plan.targets, plan.chainSkip
	local inlineInfo = plan.inlineInfo
	local numericReg, forState, hoisted = plan.numericReg, plan.forState, plan.hoisted
	local writeBase, writeCount = plan.writeBase, plan.writeCount
	local consts = plan.consts
	local constIsNum = support.constIsNumFor(consts)

	local function targetLabel(t)
		if region and t == last + 1 then return "rexit" end
		return "pc" .. t
	end
	e.targetLabel = targetLabel

	-- One closure per op group; the loop below calls the bound local.
	core.install(e)
	control.install(e)
	misc.install(e)
	local emitCore, emitControl, emitMisc = e.emitCore, e.emitControl, e.emitMisc

	for i = first, last do
		e.curOp = i
		if targets[i] and (not region or i <= last) then
			m:label("pc" .. i)
			for k in pairs(numericReg) do numericReg[k] = nil end
			for k in pairs(forState) do numericReg[k] = true end
			for k in pairs(hoisted) do numericReg[k] = true end
		end
		if plan.luaInline and plan.luaInline.skip[i] then
			for k in pairs(numericReg) do numericReg[k] = nil end
			goto next
		end
		-- A skipped callee fetch is replaced by the baked FFun Value: the inline
		-- call already uses it, and the interpreter resumed after a bail reads
		-- this register.  See emit/init.lua's fetchValue map.
		local fetchValue = plan.fetchValue and plan.fetchValue[i]
		if fetchValue then
			m:mov(asm.r11, fetchValue)
			m:store(asm.rbp, slot(plan.fetchReg[i]), asm.r11)
		end
		if chainSkip[i] then goto next end
		local ins = ops[i]
		local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
		if op == Op.JT then
			emitControl(i, op, a, b, c)
		elseif op == Op.EQK or op == Op.LTK or op == Op.LEK then
			-- Appended after RET to keep the existing opcode numbers, so the
			-- numeric dispatch range picks them up here (ops_control owns the
			-- comparison emitters).
			emitControl(i, op, a, b, c)
		elseif op <= Op.SAR then
			emitCore(i, op, a, b, c)
		elseif op <= Op.RET then
			emitControl(i, op, a, b, c)
		else
			emitMisc(i, op, a, b, c)
		end
		do
			local wasNum = op == Op.MOVE and numericReg[b] or false
			local wb, wc = writeBase[i], writeCount[i]
			if wc < 0 then
				for r in pairs(numericReg) do numericReg[r] = nil end
			elseif wc > 0 then
				for r = wb, wb + wc - 1 do numericReg[r] = nil end
			end
			if NUMERIC_RESULT[op] or (inlineInfo[i] and NUMERIC_RET[inlineInfo[i].plan.ret]) then
				if wc > 0 and a >= wb and a <= wb + wc - 1 then numericReg[a] = true end
			elseif op == Op.MOVE and wasNum then
				numericReg[a] = true
			elseif op == Op.LOADK and constIsNum(b) then
				numericReg[a] = true
			elseif op == Op.FPREP then
				-- FPREP guards and coerces all three loop-state registers.
				-- The exact write span must still clear stale facts for
				-- analysis, but these values are numbers after the guard.
				numericReg[a], numericReg[a + 1], numericReg[a + 2] = true, true, true
			elseif op == Op.FLOOP or op == Op.FFLOOP then
				-- The counter is numeric after the step; limit and step were
				-- guarded by FPREP and are not written by the loop op.
				numericReg[a] = true
			end
		end
		::next::
	end
end

return M
