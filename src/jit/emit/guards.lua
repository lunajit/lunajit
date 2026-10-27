-- jit.emit.guards — number/object guards, bail helpers, the pending-store
-- peephole and the epilogue.  Installed once per compile; the op loop binds
-- these functions as locals (UNITS.md U18).

local asm = require("lj.asm")
local support = require("lj.jit.analysis.support")
local SAVED = support.SAVED
local slot = support.slot

local rax, rcx, rdx, rsi, rdi, rsp, rbp, r10, r11, rbx, r12, r13, r14, r15 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rsp, asm.rbp, asm.r10, asm.r11,
      asm.rbx, asm.r12, asm.r13, asm.r14, asm.r15

local M = {}

---@param e table  the compile context (the plan, with `m` attached)
function M.install(e)
	local m, plan = e.m, e.plan
	local region, rt = plan.region, plan.rt
	local hasClosure, openOff = plan.hasClosure, plan.openOff
	local numericReg = plan.numericReg
	local constNumOk = plan.constNumOk
	local bailSeq = 0

	local function bailAt()
		-- A region's bail returns a pc to the interpreter, which runs in the
		-- original bytecode's pc space; expansion only changed the JIT's view.
		-- The reverse map resumes at the op that owns the expanded pc, so a
		-- fused prelude's halves are never re-entered separately.
		local pc = region and region.bail and region.bail[e.curOp] or e.curOp
		m:mov(rax, pc)   -- the 1-based op to resume at
		m:jmp("bail")
	end
	local function bailTo()
		if region then bailAt() else m:jmp("bail") end
	end
	local function bailIf(cc)
		if region then
			bailSeq = bailSeq + 1
			local ok = "bok" .. bailSeq
			m[cc](m, ok)
			bailAt()
			m:label(ok)
		else
			m[cc](m, "bail")
		end
	end
	local function regOf(off)
		local d = -(off + SAVED)
		if d > 0 and d % 8 == 0 then return d / 8 - 1 end
		return -1
	end
	local pendOff, pendReg, pendLen
	local pendXOff, pendXReg, pendXLen
	if not os.getenv("LJ_NOPEND") then
		local store = m.store
		m.store = function(a, base, disp, rs)
			store(a, base, disp, rs)
			if base == rbp then
				pendOff, pendReg, pendLen = disp or 0, rs, m:size()
			end
		end
		local storesd = m.storesd
		m.storesd = function(a, base, disp, src)
			storesd(a, base, disp, src)
			if base == rbp then
				pendXOff, pendXReg, pendXLen = disp or 0, src, m:size()
			end
		end
		local loadsd = m.loadsd
		m.loadsd = function(a, dst, base, disp)
			if base == rbp and pendXOff == (disp or 0) and pendXLen == m:size() then
				if pendXReg ~= dst then m:movapd(dst, pendXReg) end
				return
			end
			loadsd(a, dst, base, disp)
		end
	end
	local cacheList = plan.slotCache
	local cacheOff
	if cacheList then
		local rawLoad, rawStore = m.load, m.store
		local rawLoadsd, rawStoresd = m.loadsd, m.storesd
		cacheOff = {}
		do
			for k = 1, #cacheList do
				local sl = cacheList[k]
				cacheOff[sl.off] = sl.xmm
			end
		end
		local function loadCache()
			for k = 1, #cacheList do
				local sl = cacheList[k]
				rawLoadsd(m, sl.xmm, rbp, sl.off)   -- the one prologue copy
			end
		end
		loadCache()
		-- A C helper in the prologue (the region capture guard) may clobber
		-- XMM9-15; the region then reloads the shadow copies from the slots,
		-- which still hold the same values.
		e.reloadSlotCache = loadCache
		local function rnum(r) return type(r) == "table" and r.n or r end
		-- Every access below answers bit for bit what the slot would have
		-- held: a double read moves the double, a boxed read or write moves
		-- the raw value, and the slot itself is written back at each exit.
		m.loadsd = function(a, dst, base, disp)
			local x = base == rbp and cacheOff[disp or 0]
			if x then
				if rnum(dst) ~= x then m:movapd(dst, x) end
				return
			end
			rawLoadsd(a, dst, base, disp)
		end
		m.storesd = function(a, base, disp, src)
			local x = base == rbp and cacheOff[disp or 0]
			if x then
				if rnum(src) ~= x then m:movapd(x, src) end
				return
			end
			rawStoresd(a, base, disp, src)
		end
		m.load = function(a, rd, base, disp)
			local x = base == rbp and cacheOff[disp or 0]
			if x then m:movqXmmGpr(rd, x) return end
			rawLoad(a, rd, base, disp)
		end
		m.store = function(a, base, disp, rs)
			local x = base == rbp and cacheOff[disp or 0]
			if x then m:movqGprXmm(x, rs) return end
			rawStore(a, base, disp, rs)
		end
		-- The arithmetic emitters fold a slot into the op (mulsd xmm0, [slot]).
		-- A cached slot has to become the register form of the same op; the
		-- one memory-to-register form keeps its scalar load, which zeroes the
		-- upper half and so carries no merge dependency.
		for mem, reg in pairs({ movsdm = "movsd", addsdm = "addsd", subsdm = "subsd",
		                        mulsdm = "mulsd", divsdm = "divsd" }) do
			local rawMem = m[mem]
			m[mem] = function(a, dst, base, disp)
				local x = base == rbp and cacheOff[disp or 0]
				if x then m[reg](m, dst, x) return end
				rawMem(a, dst, base, disp)
			end
		end
		e.flushSlots = function()
			for k = 1, #cacheList do
				local sl = cacheList[k]
				rawStoresd(m, rbp, sl.off, sl.xmm)
			end
		end
		-- Where an op's result slot is cached, the emitters compute straight
		-- into that register: the surrounding load and store then disappear
		-- (the load is a self-copy, the store a self-move), which is the whole
		-- point of the cache -- a loop body of adds and multiplies becomes one
		-- instruction per op instead of load/op/store.
		e.numDest = function(off, temp) return cacheOff[off or 0] or temp end
	else
		e.flushSlots = function() end
		e.reloadSlotCache = function() end
		e.numDest = function(_, temp) return temp end
	end

	local function guardNum(off)
		local r = regOf(off)
		if r >= 0 and numericReg[r] then return end
		if pendOff ~= off or pendReg ~= rax or pendLen ~= m:size() then
			m:load(rax, rbp, off)
		end
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		if region then
			bailSeq = bailSeq + 1
			local ok = "gok" .. bailSeq
			m:jne(ok)
			bailAt()
			m:label(ok)
		else
			m:je("bail")
		end
		if r >= 0 then numericReg[r] = true end
	end
	local function loadBoxed(reg, low) m:mov(reg, r15) m:add(reg, low) end
	local function objTest(v, scratch)
		m:mov(scratch, v)
		m:sar(scratch, 48)
		m:cmp(scratch, -4)
	end
	local function guardNumTo(off, label)
		local r = regOf(off)
		if r >= 0 and numericReg[r] then return end
		m:load(rax, rbp, off)
		m:mov(r10, rax)
		m:band(r10, r15)
		m:cmp(r10, r15)
		m:je(label)
	end

	-- The add-constant guard: the constant's tag is checked once per region,
	-- or per use outside one (same label sequence as before the split).
	local function guardConstNum(c)
		if not constNumOk[c] then
			m:load(rax, r12, 8 * (c - 1))
			m:mov(r10, rax)
			m:band(r10, r15)
			m:cmp(r10, r15)
			if region then
				bailSeq = bailSeq + 1
				local ok = "gok" .. bailSeq
				m:jne(ok)
				bailAt()
				m:label(ok)
			else
				m:je("bail")
			end
		end
	end

	local function falsy(r)
		m:load(rax, rbp, slot(r))
		loadBoxed(r10, 1)
		m:sub(rax, r10)
		m:cmp(rax, 1)
	end

	local function epilogue()
		m:mov(rsp, rbp)
		m:sub(rsp, SAVED)
		m:pop(r15)
		m:pop(r14)
		m:pop(r13)
		m:pop(r12)
		m:pop(rbx)
		m:pop(rbp)
		m:ret()
	end

	e.bailAt, e.bailTo, e.bailIf = bailAt, bailTo, bailIf
	e.regOf = regOf
	e.guardNum, e.guardNumTo = guardNum, guardNumTo
	e.guardConstNum = guardConstNum
	e.loadBoxed, e.objTest = loadBoxed, objTest
	e.falsy, e.epilogue = falsy, epilogue
end

return M
