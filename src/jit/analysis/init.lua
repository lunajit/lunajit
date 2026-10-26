-- jit.analysis — the compile plan for one proto (or one loop region) and
-- its pass order: calls -> facts (skips call-chain pcs) -> cmpbranch (its
-- fusion skips merge afterwards) -> frame -> region.  Pure analysis: no
-- assembler and no code emission lives here (UNITS.md U18, U23).

local calls = require("lj.jit.analysis.calls")
local facts = require("lj.jit.analysis.facts")
local cmpbranch = require("lj.jit.analysis.cmpbranch")
local frame = require("lj.jit.analysis.frame")
local sink = require("lj.jit.analysis.sink")
local regionMod = require("lj.jit.analysis.region")
local luainline = require("lj.jit.analysis.luainline")
local reflect = require("lj.jit.reflect")

local M = {}

---@param proto lj.jit.Proto
---@param region? table  { lo, hi }
---@param closure? function
---@param rt? table  runtime helper addresses
---@param live? table  { regs, nregs, args } the live frame from the hot trigger,
---   for the region compiler's read-only reflection (reflect.liveRegister)
---@return table plan
function M.analyze(proto, region, closure, rt, live)
	local nops = #proto.ops
	local first, last = 1, nops
	if region then first, last = region.lo, region.hi end
	local plan = {
		proto = proto, region = region, closure = closure, rt = rt, live = live,
		ops = proto.ops, strs = proto.strs, consts = proto.consts,
		nops = nops, first = first, last = last,
		usesRt = false,
		cacheUpvalueSlots = not os.getenv("LJ_NOUPVCACHE") and nops >= 25,
		typeEq = {}, typeInfo = {}, inlineInfo = {}, chainSkip = {},
		chainStore = {}, constNumOk = {}, numericReg = {}, forState = {},
		hoisted = {}, shape = {}, hoistedRs = {}, devirtInfo = {},
	}

	reflect.resetGlobalCache()
	calls.analyze(plan)
	calls.metafast(plan)

	local typeInfo = plan.typeInfo
	local typeStrings = calls.typeStrings
	local strs, consts = plan.strs, plan.consts
	local tyVal = next(typeInfo) and typeStrings() or nil
	local strOff = {}
	do
		local off = #consts * 8 + (tyVal and 7 * 8 or 0)
		for i = 1, #consts do
			if not consts[i] and strs[i] then
				strOff[i] = off
				off = off + #strs[i]
			end
		end
	end
	plan.tyVal, plan.strOff = tyVal, strOff

	facts.analyze(plan)

	-- Compare/branch fusion runs after the facts scan (so the fused pcs still
	-- count toward maxReg and the frame flags, exactly as when the hot
	-- triggers published proto.cmpfuse) and before the frame/region passes
	-- that consume chainSkip.  The proof counts reads/writes over the whole
	-- proto, so whole-function and region compiles share one decision.
	local fused, kept = cmpbranch.compareBranches(proto, 1, nops)
	local chainSkip, chainStore = plan.chainSkip, plan.chainStore
	if fused then
		for i = 1, #fused do chainSkip[fused[i]] = true end
	end
	if kept then
		for i = 1, #kept do
			chainSkip[kept[i]] = true
			chainStore[kept[i]] = true
		end
	end

	sink.analyze(plan)
	-- J6 method devirtualization: needs the write spans (facts) to prove the
	-- SELF wrote the callee register, and runs before frame.compute because it
	-- may widen the call-argument area it marshals into.
	calls.devirtualize(plan)
	luainline.analyze(plan)
	frame.compute(plan)
	regionMod.analyze(plan)
	return plan
end

return M
