-- jit.emit — prologue/epilogue, the region prologue checks, the constant
-- blob, the region exits' slot-cache write-back, and the sequencing of the
-- emit modules.  Emission stays here or in the sibling emit modules; analysis
-- returns only proofs (UNITS.md U18).

local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local ceil = rawmath.ceil

local asm = require("lj.asm")
local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local support = require("lj.jit.analysis.support")
local QNAN = support.QNAN
local slot = support.slot
local SAVED = support.SAVED
local BINARY, BITALU, BITSH, RT_OPS = support.BINARY, support.BITALU, support.BITSH, support.RT_OPS
local guards = require("lj.jit.emit.guards")
local upvalues = require("lj.jit.emit.upvalues")
local tables = require("lj.jit.emit.tables")
local calls = require("lj.jit.emit.calls")
local loops = require("lj.jit.emit.loops")
local sinkEmit = require("lj.jit.emit.sink")
local opsEmit = require("lj.jit.emit.ops")

local rax, rcx, rdx, rsi, rdi, rsp, rbp, r10, r11, rbx, r12, r13, r14, r15 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rsp, asm.rbp, asm.r10, asm.r11,
      asm.rbx, asm.r12, asm.r13, asm.r14, asm.r15
local xmm0 = asm.rax

local M = {}

---@param plan table
---@return string code, string consts
function M.compile(plan)
	local m = asm.new()
	local e = { m = m, plan = plan }
	plan.m = m

	local proto, region, rt = plan.proto, plan.region, plan.rt
	local maxReg = plan.maxReg
	local consts, strs, ops = plan.consts, plan.strs, plan.ops
	local tyVal = plan.tyVal
	local first, last = plan.first, plan.last
	local frame = plan.frame
	local zeroOff, topOff, nresOff = plan.zeroOff, plan.topOff, plan.nresOff
	local clsOff, openOff = plan.clsOff, plan.openOff
	local cacheUpvalueSlots = plan.cacheUpvalueSlots
	local readsGlobals = plan.readsGlobals
	-- A whole-function guard bail must resume the interpreter at the op that
	-- failed, not replay the function: calls and stores it already performed
	-- are observable.  The reverse map from expand.ops names the original
	-- bytecode pc for every expanded pc; runResume (vm/interp.c) continues
	-- there with the machine register file and adopts its open upvalues.
	local bailRev = not region and proto.bailRev or nil
	local resume = (bailRev ~= nil) and rt and rt.resume ~= nil or false

	-- Compiled recursion is charged against the VM's stack budget; see
	-- jitRtEnterFrame.  The cost is in Value slots and is deliberately
	-- proportional to the machine frame's byte size, so the sum of the C stack
	-- the machine frames can consume is bounded by the same budget.
	local frameCost = nil
	if not region and rt and rt.enter and rt.leave then
		frameCost = ceil(frame / 2)
		if frameCost < 1 then frameCost = 1 end
	end
	-- Sanitizer-only explicit GC roots for this machine frame: the conservative
	-- C-stack scan can miss a Value held only in a register under a sanitizer
	-- stack layout.  Register the whole local Value area (registers and the
	-- extra Value slots); the marker ignores non-Value words.  Release builds
	-- do not get the helper addresses, so no code is emitted.
	local frameRoot = rt and rt.frameenter and rt.frameleave
	-- Release charges the budget inline (two helper calls per compiled call is
	-- measurable for tiny whole functions); sanitizer builds keep the helpers,
	-- which apply JIT_STACK_SCALE and coexist with the frame-root registry.
	-- The charge and its release stay in the VM helper on every path: an
	-- inlined copy measured no faster than the call and exposed a
	-- layout-sensitive pre-existing JIT miscompile; the helper is also what
	-- applies JIT_STACK_SCALE under ASan.
	local inlineCost = false
	local inlineCharge = false
	local inlineRelease = false
	local helperCost = frameCost
	local frameReg = plan.frameReg
	local frameDisp = slot(frameReg)          -- R[frameReg], the low address
	local frameNregs = frameReg + 1           -- R[0..frameReg], ascending

	-- A region copies every interpreter register into its machine frame and
	-- writes the copy back on exit.  Registers captured by an open upvalue are
	-- the one place a callee (or a metamethod) can write the interpreter frame
	-- behind the region's back, so:
	--   * if the region itself touches a captured register and can run user
	--     code, the private copy could be read or written out of order -- bail
	--     to the interpreter at entry;
	--   * otherwise captured registers the region does not touch are refreshed
	--     from the interpreter frame just before the write-back, so a callee's
	--     write survives instead of being overwritten by the stale copy.
	-- The touched mask (one bit per register) is built here and lives in the
	-- constant blob.  The captured set is dynamic (the same proto can be called
	-- with a closure captured on one invocation and not another), so the
	-- prologue asks the VM at every entry; a region cannot create an upvalue of
	-- its own because CLOSURE is refused inside one.
	local regionMask, maskOff, mayRunCode
	if region then
		local touched = {}
		local function mark(r)
			if type(r) == "number" and r >= 0 and r <= 255 then touched[r] = true end
		end
		local writeBase, writeCount = plan.writeBase, plan.writeCount
		local runCode = false
		for i = first, last do
			local wb, wc = writeBase[i], writeCount[i]
			if wc < 0 then
				for r = 0, 255 do mark(r) end
			elseif wc > 0 then
				for r = wb, wb + wc - 1 do mark(r) end
			end
			local ins = ops[i]
			local op, a, b, c = ins[1], ins[2], ins[3], ins[4]
			if BINARY[op] or BITALU[op] or BITSH[op]
			   or op == Op.IDIV or op == Op.MOD or op == Op.POW
			   or op == Op.EQ or op == Op.LT or op == Op.LE then
				mark(b) mark(c)
			elseif op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK
			    or op == Op.EQK or op == Op.LTK or op == Op.LEK
			    or op == Op.MOVE or op == Op.UNM or op == Op.NOT or op == Op.BNOT then
				mark(b)
			elseif op == Op.FPREP or op == Op.FLOOP or op == Op.FFLOOP then
				mark(a) mark(a + 1) mark(a + 2)
			elseif op == Op.CALL then
				mark(a)
				if b > 1 then for r = a + 1, a + b - 1 do mark(r) end end
			elseif op == Op.SELF then
				mark(b)
			elseif op == Op.GETTAB then
				mark(b) mark(c)
			elseif op == Op.SETTAB then
				mark(a) mark(b) mark(c)
			elseif op == Op.GETFIELD then
				mark(b)
			elseif op == Op.SETFIELD then
				mark(a) mark(b)
			elseif op == Op.LEN then
				mark(b)
			elseif op == Op.CONCAT then
				mark(b) mark(c)
			elseif op == Op.JF or op == Op.JT or op == Op.JNIL then
				mark(a)
			elseif op == Op.MOVE2 then
				mark(b) mark(c)
			elseif op == Op.NEWREC then
				mark(a)
				for r = a + 2, a + 1 + b do mark(r) end
			elseif op == Op.SETLISTK then
				mark(a)
				for r = b, b + c - 1 do mark(r) end
			end
			if op == Op.CALL or RT_OPS[op] or op == Op.GETUPVSELF then runCode = true end
		end
		mayRunCode = runCode
		local bytes, nstrs = {}, 0
		for i = 1, #consts do
			if not consts[i] and strs[i] then nstrs = nstrs + 1 end
		end
		for w = 0, 31 do
			local v = 0
			for bit = 0, 7 do
				if touched[w * 8 + bit] then v = v + 2 ^ bit end
			end
			bytes[w + 1] = string.char(v)
		end
		regionMask = table.concat(bytes)
		maskOff = (#consts + (tyVal and 7 or 0) + nstrs) * 8
	end
	local function emitRegionRefresh()
		if not (region and mayRunCode and rt and rt.refresh) then return end
		m:mov(rdi, r13)
		m:mov(rsi, maxReg + 1)
		m:mov(rdx, rbp)
		m:add(rdx, slot(0))
		m:mov(rcx, r12)
		m:add(rcx, maskOff)
		m:mov(r15, rax)
		m:mov(rax, rt.refresh)
		m:call(rax)
		m:mov(rax, r15)
	end

	m:label("entry")
	m:push(rbp)
	m:mov(rbp, rsp)
	m:push(rbx)
	m:push(r12)
	m:push(r13)
	m:push(r14)
	m:push(r15)
	m:sub(rsp, frame)
	m:mov(rbx, rdx)      -- result slot
	m:mov(r12, rcx)      -- constant Values
	m:mov(r13, rdi)      -- argument Values (region: the register array)
	m:mov(r14, rsi)      -- nargs
	m:mov(r15, QNAN)     -- the NaN-box tag, for every number guard
	-- Save the caller-saved ABI arguments a bail/resume can still need before
	-- the first call clobbers them.  When the VM supplies no runtime helpers
	-- (host unit tests, and the golden codegen corpus), this block keeps the
	-- historical instruction order so the emitted bytes do not change.
	if frameCost or resume then
		if clsOff then m:store(rbp, clsOff, asm.r8) end   -- the compiled-from closure
		if resume then m:store(rbp, plan.bailOff, asm.r8) end
		if topOff then
			m:bxor(rax, rax)
			m:store(rbp, topOff, rax)     -- the frame top starts at 0
			m:store(rbp, nresOff, asm.r9) -- for truncating dynamic returns
		end
		if plan.retNresOff then m:store(rbp, plan.retNresOff, asm.r9) end
		if helperCost or inlineRelease then
			m:mov(rdi, frameCost)
			m:mov(rax, rt.enter)
			m:call(rax)
		end
	if inlineCharge then
		-- stackTop += frameCost, with the cold overflow path in the VM.  Use
		-- rdi/rsi (already saved to r13/r14) rather than r10/r11 so no emitter
		-- can observe a leftover pointer in its scratch registers.
		m:mov(rdi, rt.stacktop)
		m:load(rax, rdi, 0)
		m:add(rax, frameCost)
		m:mov(rsi, rt.stacklimit)
		m:load(rsi, rsi, 0)
		m:cmp(rax, rsi)
		m:ja("stov")
		m:store(rdi, 0, rax)
		m:jmp("stok")
		m:label("stov")
		m:mov(rax, rt.overflow)
		m:call(rax)
		m:label("stok")
	end
		if zeroOff then
			m:bxor(rax, rax)
			m:cvtsi2sd(xmm0, rax)
			m:storesd(rbp, zeroOff, xmm0)
		end
	else
		if zeroOff then
			m:bxor(rax, rax)
			m:cvtsi2sd(xmm0, rax)
			m:storesd(rbp, zeroOff, xmm0)
		end
		if topOff then
			m:bxor(rax, rax)
			m:store(rbp, topOff, rax)     -- the frame top starts at 0
			m:store(rbp, nresOff, asm.r9) -- for truncating dynamic returns
		end
		if plan.retNresOff then m:store(rbp, plan.retNresOff, asm.r9) end
		if clsOff then m:store(rbp, clsOff, asm.r8) end   -- the compiled-from closure
	end
	if frameRoot then
		-- R[0..frameReg] only: saved GPRs sit above slot(0) and the extra
		-- slots below slot(frameReg); the registry contract covers the
		-- register range, which is what compiled code can hold across calls.
		m:mov(rdi, rbp)
		m:add(rdi, frameDisp)
		m:mov(rsi, frameNregs)
		m:mov(rax, rt.frameenter)
		m:call(rax)
	end
	if clsOff and cacheUpvalueSlots then
		for k = 1, proto.numUpvals do
			m:load(rax, rbp, clsOff)
			m:load(rax, rax, 24)          -- cl->upvals
			m:load(rax, rax, 8 * (k - 1)) -- the Upval
			m:load(rax, rax, 16)          -- u->slot
			m:store(rbp, clsOff - 8 * k, rax)
		end
	end
	if openOff then
		m:bxor(rax, rax)
		m:store(rbp, openOff, rax)    -- the open-upvalue list starts empty
	end
	if plan.sinkList then
		m:bxor(rax, rax)
		for _, s in ipairs(plan.sinkList) do
			m:store(rbp, plan.sinkBase + 8 * s.stateIdx, rax)
		end
	end
	if rt and not region and readsGlobals then
		m:mov(rax, rt.globals)
		m:call(rax)
		m:store(rbp, slot(0), rax)
	end
	if not region then
		for p = 1, proto.numParams do
			m:cmp(r14, p)
			m:jl("param" .. p)
			m:load(rax, r13, 8 * (p - 1))
			m:jmp("paramd" .. p)
			m:label("param" .. p)
			m:mov(rax, r15)
			m:add(rax, 1)   -- the boxed nil
			m:label("paramd" .. p)
			m:store(rbp, slot(p), rax)
		end
	end
	if region then
		for r = 0, maxReg do
			m:load(rax, r13, 8 * r)
			m:store(rbp, slot(r), rax)
		end
		local pad = tonumber(os.getenv("LJ_PAD") or "") or 0
		for _ = 1, pad do m:mov(rax, rax) end
	end

	guards.install(e)

	if inlineCharge or inlineRelease or helperCost or frameRoot then
		-- Every machine-code exit runs the epilogue: retire the explicit GC
		-- roots and release the budgeted stack slots there, preserving the
		-- result count/continuation pc returned in rax.
		local rawEpilogue = e.epilogue
		e.epilogue = function()
			if frameRoot then
				m:mov(r15, rax)
				m:mov(rdi, rbp)
				m:add(rdi, frameDisp)
				m:mov(rax, rt.frameleave)
				m:call(rax)
				m:mov(rax, r15)
			end
			if inlineRelease then
				m:mov(rdi, rt.stacktop)
				m:load(rsi, rdi, 0)
				m:sub(rsi, frameCost)
				m:store(rdi, 0, rsi)
			elseif helperCost then
				m:mov(rdi, rax)
				m:mov(rsi, frameCost)
				m:mov(rax, rt.leave)
				m:call(rax)
			end
			rawEpilogue()
		end
	end

	if resume then
		-- Guard failures after an effect cannot restart at pc 1: they hand the
		-- current register file to runResume, which continues the interpreter
		-- at the original pc that owns the failing expanded op.
		local seq = 0
		local function label(prefix)
			seq = seq + 1
			return prefix .. seq
		end
		local function bailNow()
			m:mov(rax, bailRev[e.curOp] or e.curOp)
			m:jmp("bail")
		end
		e.bailAt, e.bailTo = bailNow, bailNow
		e.bailIf = function(cc)
			-- `cc` is the bail condition (as in guards.lua's non-region form):
			-- true branches to the bail, false continues.
			local bad, ok = label("sbad"), label("sok")
			m[cc](m, bad)
			m:jmp(ok)
			m:label(bad)
			bailNow()
			m:label(ok)
		end
		e.guardNum = function(off)
			local r = e.regOf(off)
			if r >= 0 and plan.numericReg[r] then return end
			m:load(rax, rbp, off)
			m:mov(r10, rax)
			m:band(r10, r15)
			m:cmp(r10, r15)
			local ok = label("gn")
			m:jne(ok)
			bailNow()
			m:label(ok)
			if r >= 0 then plan.numericReg[r] = true end
		end
		e.guardConstNum = function(c)
			if plan.constNumOk[c] then return end
			m:load(rax, r12, 8 * (c - 1))
			m:mov(r10, rax)
			m:band(r10, r15)
			m:cmp(r10, r15)
			local ok = label("gk")
			m:jne(ok)
			bailNow()
			m:label(ok)
		end
	end

	upvalues.install(e)
	tables.install(e)
	calls.install(e)
	loops.install(e)
	sinkEmit.install(e)

	if region and mayRunCode and rt and rt.captured then
		-- A region that can run user code must not hold a private copy of a
		-- captured register it also reads or writes: a callee can change the
		-- interpreter slot between the copy-in and the copy-back.  The touched
		-- mask limits this to the registers the region actually uses, so a
		-- merely captured (loop-invariant) local does not disable the region.
		local ok = "capok"
		m:mov(rdi, r13)
		m:mov(rsi, maxReg + 1)
		m:mov(rdx, r12)
		m:add(rdx, maskOff)
		m:mov(rax, rt.captured)
		m:call(rax)
		-- Reload before branching: a taken bail flushes the cache, so the
		-- helper's XMM clobber must not reach the flush.
		e.reloadSlotCache()
		m:test(rax, rax)
		m:je(ok)
		local prevOp = e.curOp
		e.curOp = first
		e.bailAt()
		e.curOp = prevOp
		m:label(ok)
	end

	local constNumOk = plan.constNumOk
	if region then
		for j = first, last do
			local o = ops[j]
			local k = o and o[1]
			if k == Op.ADDK or k == Op.SUBK or k == Op.MULK or k == Op.MODK then
				local c = o[4]
				if c >= 1 and c <= #consts and not constNumOk[c] then
					constNumOk[c] = true
					m:load(rax, r12, 8 * (c - 1))
					m:mov(r10, rax)
					m:band(r10, r15)
					m:cmp(r10, r15)
					m:je("bail")
				end
			end
		end
	end

	local hoisted, shape = plan.hoisted, plan.shape
	local guardNum, objTest = e.guardNum, e.objTest
	local bailAt = e.bailAt
	e.curOp = first   -- a failing check resumes at the FPREP
		local guardSeq = 0
		local function prologueGuard(body)
			guardSeq = guardSeq + 1
			local ok, bad = "pgok" .. guardSeq, "pgbad" .. guardSeq
			body(bad)
			m:jmp(ok)
			m:label(bad)
			bailAt()
			m:label(ok)
		end
		for _, r in ipairs(plan.hoistedRs) do
			if hoisted[r] then guardNum(slot(r)) end
			if shape[r] then
				m:load(rax, rbp, slot(r))
				prologueGuard(function(bad)
					objTest(rax, r11)
					m:jne(bad)
					m:mov(r11, 2 ^ 48 - 1)
					m:band(rax, r11)
					m:loadb(r11, rax, 0)
					m:cmp(r11, 1)            -- O_TAB
					m:jne(bad)
				end)
			end
		end

	e.seal()
	-- An unguarded inline foreign call drops its callee fetch chain and uses a
	-- baked FFun.  A whole-function guard bail resumes the interpreter at the
	-- original pc, and the interpreter's CALL reads the callee register, so put
	-- the same baked Value there at the first skipped fetch op.  This replaces
	-- the fetch with a constant store: it must not re-read the upvalue/global,
	-- which the compiled call deliberately ignores and which may since have
	-- been rebound or cleared (tests/jit_ffun_pin.test.lua).
	if plan.inlineInfo then
		local traceCall = require("lj.jit.reflect").traceCall
		for site, info in pairs(plan.inlineInfo) do
			if not info.guardv and not info.prologue and info.callee then
				local t = traceCall(ops, strs, consts, site)
				local first = t and t.skip and t.skip[1]
				if first then
					plan.fetchValue = plan.fetchValue or {}
					plan.fetchReg = plan.fetchReg or {}
					plan.fetchSite = plan.fetchSite or {}
					plan.fetchValue[first] = info.callee
					plan.fetchReg[first] = ops[site][2]
					plan.fetchSite[first] = site
				end
			end
		end
	end
	opsEmit.emit(e)

	if region then
		m:label("rexit")
		-- The cached registers are authoritative until here, and both
		-- materializers call C helpers (newtab/settab), which are free to
		-- clobber XMM9-15: flush before them, not after.
		e.flushSlots()
		if e.emitLuaInlineMaterialize then e.emitLuaInlineMaterialize("x") end
		e.emitSinkMaterialize("x")
		emitRegionRefresh()
		for r = 0, maxReg do
			m:load(rax, rbp, slot(r))
			m:store(r13, 8 * r, rax)
		end
		m:mov(rax, region.exit or (last + 1))
		e.epilogue()
		m:label("bail")
		e.flushSlots()
		if e.emitLuaInlineMaterialize then e.emitLuaInlineMaterialize("b") end
		e.emitSinkMaterialize("b")
		emitRegionRefresh()
		for r = 0, maxReg do
			m:load(r10, rbp, slot(r))
			m:store(r13, 8 * r, r10)
		end
		e.epilogue()
	else
		m:label("bail")
		if resume then
			m:mov(r15, rax)
			-- Flush the region-style shadow state before reading the frame:
			-- the slot cache shadows numbers in XMM, and the inline/sink
			-- materializers rebuild values whose registers the machine code
			-- deliberately never wrote.  Both preserve rax (the resume pc) and
			-- r15 (its stash); regions do the same on rexit/bail.
			e.flushSlots()
			if e.emitLuaInlineMaterialize then e.emitLuaInlineMaterialize("b") end
			e.emitSinkMaterialize("b")
			if frameRoot then
				-- Ownership of the register file moves to the interpreter frame
				-- runResume allocates in stack[]; stop rooting the machine copy
				-- while it is resumed (the epilogue's leave is then a no-op).
				m:mov(rdi, rbp)
				m:add(rdi, frameDisp)
				m:mov(rax, rt.frameleave)
				m:call(rax)
			end
			-- A skipped unguarded inline-FFun fetch left R[a] stale.  The
			-- interpreter resumes at r15; when that pc is at or after the fetch
			-- and not past its CALL, the callee register is still live.  Put the
			-- baked FFun there now -- the cold bail path only -- so the normal
			-- path pays nothing and the register copy below carries it.
			if bailRev and plan.fetchValue then
				local keys = {}
				for first in pairs(plan.fetchValue) do keys[#keys + 1] = first end
				table.sort(keys)
				for _, first in ipairs(keys) do
					local site = plan.fetchSite[first]
					local lo = bailRev[first] or first
					local hi = site and (bailRev[site] or site) or lo
					local skip = "fm" .. first
					m:cmp(r15, lo)
					m:jl(skip)
					m:cmp(r15, hi)
					m:jg(skip)
					m:mov(r11, plan.fetchValue[first])
					m:store(rbp, slot(plan.fetchReg[first]), r11)
					m:label(skip)
				end
			end
			-- rax is the original bytecode pc set by bailAt/guardNum.  Copy the
			-- machine register file (cold path), save the caller-saved ABI
			-- state runResume needs, and continue the interpreter from that pc.
			-- The machine frame's open upvalues are handed over, not closed:
			-- locals the resumed code writes must stay visible to closures.
			local nregs = plan.frameReg + 1
			local bytes = nregs * 8
			if bytes % 16 ~= 0 then bytes = bytes + 8 end
			m:sub(rsp, bytes)
			for r = 0, nregs - 1 do
				m:load(r10, rbp, slot(r))
				m:store(rsp, 8 * r, r10)
			end
			m:sub(rsp, 32)                -- stack arguments 7..10
			if topOff then m:load(r10, rbp, nresOff) else m:mov(r10, -1) end
			m:store(rsp, 24, r10)         -- nres
			m:store(rsp, 16, rbx)         -- ret
			if openOff then m:load(r10, rbp, openOff) else m:bxor(r10, r10) end
			m:store(rsp, 8, r10)          -- open upvalue chain
			if topOff then m:load(r10, rbp, topOff) else m:bxor(r10, r10) end
			m:store(rsp, 0, r10)          -- top
			m:load(rdi, rbp, plan.bailOff)
			m:mov(rsi, rsp)
			m:add(rsi, 32)
			m:mov(rdx, nregs)
			m:mov(rcx, r15)
			m:mov(asm.r8, r13)
			if proto.numParams > 0 then m:add(asm.r8, 8 * proto.numParams) end
			m:mov(asm.r9, r14)
			if proto.numParams > 0 then
				m:sub(asm.r9, proto.numParams)
				m:bxor(r10, r10)
				m:cmp(asm.r9, r10)
				m:jge("brva")
				m:mov(asm.r9, r10)
				m:label("brva")
			end
			m:mov(rax, rt.resume)
			m:call(rax)
			m:add(rsp, bytes + 32)
		else
			e.closeAll()
			m:mov(rax, -1)
		end
		e.epilogue()
	end

	local blob = {}
	for i = 1, #consts do
		blob[i] = consts[i] or "\0\0\0\0\0\0\0\0"
	end
	if tyVal then
		for k = 0, 6 do blob[#blob + 1] = tyVal[k] end
	end
	for i = 1, #consts do
		if not consts[i] and strs[i] then blob[#blob + 1] = strs[i] end
	end
	if regionMask and rt and (rt.captured or rt.refresh) then
		blob[#blob + 1] = regionMask
	end
	return m:bytes(), table.concat(blob)
end

return M
