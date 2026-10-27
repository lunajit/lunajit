-- jit.analysis.frame — the stack-frame layout: register slots, the extra
-- slots for the frame top / closure / open-upvalue list / scratch, and the
-- 16-byte alignment.  Consumes facts.maxReg.  Extracted verbatim from
-- codegen.lua (UNITS.md U18).

local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local ceil = rawmath.ceil
local support = require("lj.jit.analysis.support")
local Op = require("lj.jit.opcode").Op
local SAVED = support.SAVED

local M = {}

---@param plan table
function M.compute(plan)
	local maxReg = plan.maxReg
	local proto = plan.proto
	local needsTop, needsScratch = plan.needsTop, plan.needsScratch
	local hasClosure, needsCls = plan.hasClosure, plan.needsCls
	local maxCallArgs, usesFor = plan.maxCallArgs, plan.usesFor
	local cacheUpvalueSlots = plan.cacheUpvalueSlots
	local frameReg = needsTop and 255 or maxReg
	local extra = 0
	local function extraSlot()
		extra = extra + 1
		return -(SAVED + 8 * (frameReg + 1 + extra))
	end
	local topOff = needsTop and extraSlot() or nil
	local nresOff = needsTop and extraSlot() or nil
	-- A compiled callee with a fixed RET must truncate to the caller's want,
	-- like run()'s L_RET.  needsTop already keeps nres; otherwise add a slot
	-- only for whole-function code that can return several values.
	local retNresOff = nil
	if not needsTop and plan.rt and not plan.region then
		for i = 1, #proto.ops do
			local o = proto.ops[i]
			if o[1] == Op.RET and o[3] and o[3] > 2 then
				retNresOff = extraSlot()
				break
			end
		end
	end
	local clsOff = needsCls and extraSlot() or nil
	if clsOff and cacheUpvalueSlots then extra = extra + proto.numUpvals end
	local openOff = hasClosure and extraSlot() or nil
	local scrOff = needsScratch and extraSlot() or nil
	local zeroOff = usesFor and extraSlot() or nil
	if needsScratch then extra = extra + 5 end   -- 6 u64 at scrOff - 8*j
	local callArgsBase = nil
	if maxCallArgs > 0 then
		extra = extra + maxCallArgs
		callArgsBase = -(SAVED + 8 * (frameReg + 1 + extra))
	end
	local inlineBase = nil
	local inlineSlots = plan.inlineSlotCount or 0
	if inlineSlots > 0 then
		extra = extra + inlineSlots
		inlineBase = -(SAVED + 8 * (frameReg + 1 + extra))
	end
	local sinkBase = nil
	local sinkSlots = plan.sinkSlotCount or 0
	if sinkSlots > 0 then
		extra = extra + sinkSlots
		sinkBase = -(SAVED + 8 * (frameReg + 1 + extra))
	end
	-- A whole function can bail to the interpreter after a call has already
	-- been made; the bail path then needs the closure it was called as (the
	-- machine code's r8 is only live at entry).  Regions cannot bail out of
	-- their own frame (they return a pc and the interpreter continues in the
	-- same frame), so they do not pay for the slot.
	local bailOff = nil
	if not plan.region and plan.rt then bailOff = extraSlot() end

	local raw = (frameReg + 1) * 8 + extra * 8
	local frame = ceil((SAVED + raw + 8) / 16) * 16 - 8   -- ≡ 8 (mod 16)
	plan.frameReg, plan.extra = frameReg, extra
	plan.topOff, plan.nresOff, plan.clsOff = topOff, nresOff, clsOff
	plan.retNresOff = retNresOff
	plan.openOff, plan.scrOff, plan.zeroOff = openOff, scrOff, zeroOff
	plan.callArgsBase, plan.raw, plan.frame = callArgsBase, raw, frame
	plan.sinkBase, plan.inlineBase = sinkBase, inlineBase
	plan.bailOff = bailOff
	if os.getenv("LJ_LIDBG") then io.stderr:write("frame maxReg=", maxReg, " frameReg=", frameReg, " extra=", extra, " zero=", tostring(zeroOff), " inline=", tostring(inlineBase), " slots=", tostring(plan.inlineSlotCount), " sink=", tostring(sinkBase), "\n") end
end

return M
