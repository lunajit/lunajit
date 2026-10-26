-- jit.emit — prologue/epilogue, the region prologue checks, the constant
-- blob, the region exits' slot-cache write-back, and the sequencing of the
-- emit modules.  Emission stays here or in the sibling emit modules; analysis
-- returns only proofs (UNITS.md U18).

local asm = require("lj.asm")
local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local support = require("lj.jit.analysis.support")
local QNAN = support.QNAN
local slot = support.slot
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
	if clsOff then m:store(rbp, clsOff, asm.r8) end   -- the compiled-from closure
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
	upvalues.install(e)
	tables.install(e)
	calls.install(e)
	loops.install(e)
	sinkEmit.install(e)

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
	opsEmit.emit(e)

	if region then
		m:label("rexit")
		-- The cached registers are authoritative until here, and both
		-- materializers call C helpers (newtab/settab), which are free to
		-- clobber XMM9-15: flush before them, not after.
		e.flushSlots()
		if e.emitLuaInlineMaterialize then e.emitLuaInlineMaterialize("x") end
		e.emitSinkMaterialize("x")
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
		for r = 0, maxReg do
			m:load(r10, rbp, slot(r))
			m:store(r13, 8 * r, r10)
		end
		e.epilogue()
	else
		m:label("bail")
		e.closeAll()
		m:mov(rax, -1)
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
	return m:bytes(), table.concat(blob)
end

return M
