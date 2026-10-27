-- jit.emit.ops_misc — NEWREC/SETLISTK/SELF/ADDK/FLOOP/FPREP/CLOSURE/UPV/
-- VARARG/SETLIST.  One closure per compile; the dispatch loop in ops.lua
-- calls it once per emitted op (UNITS.md U25).

local asm = require("lj.asm")
local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local support = require("lj.jit.analysis.support")
local slot = support.slot

local rax, rcx, rdx, rsi, rdi, rbp, r10, r11, r12, r13, r14 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rbp,
      asm.r10, asm.r11, asm.r12, asm.r13, asm.r14
local xmm0, xmm2 = asm.rax, asm.rdx

local M = {}

---@param e table
function M.install(e)
	local m, plan = e.m, e.plan
	local proto, rt = plan.proto, plan.rt
	local strs, topOff = plan.strs, plan.topOff
	local slot = support.slot
	local guardNum, guardConstNum = e.guardNum, e.guardConstNum
	local bailIf = e.bailIf
	local loadKeyConst, keyHash = e.loadKeyConst, e.keyHash
	local emitSelfLookup = e.emitSelfLookup
	local emitFloop, emitFprep = e.emitFloop, e.emitFprep
	local emitClosure, emitGetUpv = e.emitClosure, e.emitGetUpv
	local emitSetUpv, emitClose = e.emitSetUpv, e.emitClose
	local targetLabel = e.targetLabel
	local numDest = e.numDest

	local function emitSelfAt(i, a, b, c)
		loadKeyConst(rsi, c)
		m:load(rdi, rbp, slot(b))
		if slot(a + 1) ~= slot(b) then m:store(rbp, slot(a + 1), rdi) end
		if strs[c] then
			emitSelfLookup("sfs" .. i, "sfd" .. i, keyHash(strs[c]), i)
			m:label("sfs" .. i)
			m:load(rdi, rbp, slot(b))
		end
		m:mov(rax, rt.gettab)
		m:call(rax)
		if strs[c] then m:label("sfd" .. i) end
		m:store(rbp, slot(a), rax)
	end

	e.emitMisc = function(i, op, a, b, c)
		if op == Op.MOVE2 then
			e.emitCore(i, Op.MOVE, a, b, 0)
			e.emitCore(i, Op.MOVE, a + 1, c, 0)
		elseif op == Op.GETUPV2 then
			emitGetUpv(a, b)
			emitGetUpv(a + 1, c)
		elseif op == Op.GETUPVSELF then
			emitGetUpv(a + 1, b)
			emitSelfAt(i, a, a + 1, c)
		elseif op == Op.NEWREC then
			m:load(rdi, rbp, slot(a))
			m:mov(rsi, rbp)
			m:add(rsi, slot(a + 2))
			m:mov(rdx, b)
			m:mov(rcx, r12)
			m:add(rcx, 8 * (c - 1))
			m:mov(rax, rt.newrec)
			m:call(rax)
			m:store(rbp, slot(a + 1), rax)
		elseif op == Op.SETLISTK then
			m:load(rdi, rbp, slot(a))
			m:mov(rsi, rbp)
			m:add(rsi, slot(b))
			m:mov(rdx, c)
			m:mov(rax, rt.setlistk)
			m:call(rax)
		elseif op == Op.SELF then
			emitSelfAt(i, a, b, c)
		elseif op == Op.ADDK or op == Op.SUBK or op == Op.MULK or op == Op.MODK then
			local bin
			if op == Op.ADDK then bin = "addsd"
			elseif op == Op.SUBK then bin = "subsd"
			elseif op == Op.MULK then bin = "mulsd"
			end
			guardNum(slot(b))
			guardConstNum(c)
			local kOff = 8 * (c - 1)
			if op == Op.MODK then
				-- The modulo chain needs the value twice, so it runs in xmm0
				-- and only the result lands in the destination register.
				local d = numDest(slot(a), xmm2)
				m:loadsd(xmm0, rbp, slot(b))
				m:divsdm(xmm0, r12, kOff)
				m:roundsd(xmm0, xmm0, 1)   -- toward -inf
				m:mulsdm(xmm0, r12, kOff)
				m:loadsd(d, rbp, slot(b))
				m:subsd(d, xmm0)
				m:storesd(rbp, slot(a), d)
			else
				local d = numDest(slot(a), xmm0)
				m:loadsd(d, rbp, slot(b))
				m[bin .. "m"](m, d, r12, kOff)
				m:storesd(rbp, slot(a), d)
			end
		elseif op == Op.FLOOP or op == Op.FFLOOP then
			emitFloop(i, a, b, op, targetLabel)
		elseif op == Op.FPREP then
			emitFprep(i, a, b, targetLabel)
		elseif op == Op.CLOSURE then
			emitClosure(a, b)
		elseif op == Op.GETUPV then
			emitGetUpv(a, b)
		elseif op == Op.SETUPV then
			emitSetUpv(a, b)
		elseif op == Op.CLOSE then
			emitClose(a)
		elseif op == Op.VARARG then
			if b == 1 then
				m:mov(rdi, r13)
				if proto.numParams > 0 then m:add(rdi, 8 * proto.numParams) end
				m:mov(rsi, r14)
				if proto.numParams > 0 then m:sub(rsi, proto.numParams) end
				m:mov(rax, rt.vpack)
				m:call(rax)
				m:store(rbp, slot(a), rax)
			elseif b == 0 then
				m:mov(rdi, rbp)
				m:add(rdi, slot(a))
				m:mov(rsi, r13)
				if proto.numParams > 0 then m:add(rsi, 8 * proto.numParams) end
				m:mov(rdx, r14)
				if proto.numParams > 0 then m:sub(rdx, proto.numParams) end
				m:mov(rax, rt.vararg)
				m:call(rax)
				m:add(rax, a)
				m:store(rbp, topOff, rax)
			else
				local n = b - 1
				if proto.numParams > 0 then
					m:mov(r10, r14)
					m:sub(r10, proto.numParams)
					m:cmp(r10, n)
				else
					m:cmp(r14, n)
				end
				bailIf("jl")
				for j = 0, n - 1 do
					m:load(rax, r13, 8 * (proto.numParams + j))
					m:store(rbp, slot(a + j), rax)
				end
			end
		elseif op == Op.SETLIST then
			m:load(rdi, rbp, slot(a))
			m:load(rsi, rbp, slot(c))
			m:mov(rdx, rbp)
			m:add(rdx, slot(b))
			m:load(rcx, rbp, topOff)
			m:sub(rcx, b)
			m:mov(rax, rt.setlist)
			m:call(rax)
		end
	end
end

return M
