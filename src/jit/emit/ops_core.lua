-- jit.emit.ops_core — MOVE/LOADK, the table and length ops, arithmetic,
-- unary ops, and NOT.  One closure per compile; the dispatch loop in ops.lua
-- calls it once per emitted op (UNITS.md U25).

local asm = require("lj.asm")
local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local support = require("lj.jit.analysis.support")
local BINARY, BITALU, BITSH = support.BINARY, support.BITALU, support.BITSH
local SIGN, PAYL = support.SIGN, support.PAYL
local slot = support.slot

local rax, rcx, rdx, rsi, rdi, rbp, r10, r11, r12 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rbp, asm.r10, asm.r11, asm.r12
local xmm0, xmm1, xmm2 = asm.rax, asm.rcx, asm.rdx

local M = {}

---@param e table
function M.install(e)
	local m, plan = e.m, e.plan
	local strs, consts = plan.strs, plan.consts
	local rt, strOff, shape = plan.rt, plan.strOff, plan.shape
	local guardNum, regOf = e.guardNum, e.regOf
	local loadBoxed, objTest, falsy = e.loadBoxed, e.objTest, e.falsy
	local loadKeyConst, keyHash = e.loadKeyConst, e.keyHash
	local emitFastGetTab = e.emitFastGetTab
	local emitFastGetField, emitFastSetTab = e.emitFastGetField, e.emitFastSetTab
	local emitFastSetField = e.emitFastSetField
	local emitFastCdataGet, emitFastCdataSet = e.emitFastCdataGet, e.emitFastCdataSet
	local numDest = e.numDest
	local ops, first = plan.ops, plan.first
	local writeBase, writeCount = plan.writeBase, plan.writeCount
	local sinkNewtab, sinkField = plan.sinkNewtab, plan.sinkField
	local sinkBase = plan.sinkBase

	-- Whether register `a` at op `i` holds a table this code just built: the
	-- last write to it before `i` was a NEWTAB.  Only those sites get the
	-- inline store.  A table that arrives from elsewhere (a parameter, an
	-- upvalue, a field read) usually has a metatable or a shape the guards
	-- cannot see, so the guards are paid and the helper is called anyway --
	-- inlining every site is what makes the gmatch iterator slower.
	local function freshTable(i, a)
		for j = i - 1, first, -1 do
			local wc = writeCount[j]
			if wc < 0 then return false end
			local wb = writeBase[j]
			if wc > 0 and a >= wb and a < wb + wc then
				local ins = ops[j]
				return ins[1] == Op.NEWTAB and ins[2] == a
			end
		end
		return false
	end

	e.emitCore = function(i, op, a, b, c)
		if op == Op.MOVE then
			m:load(rax, rbp, slot(b))
			m:store(rbp, slot(a), rax)
		elseif op == Op.LOADK then
			if b >= 1 and b <= #consts and consts[b] then
				m:load(rax, r12, 8 * (b - 1))
			elseif b >= 1 and b <= #consts and strs[b] then
				m:mov(rdi, r12)
				m:add(rdi, strOff[b])
				m:mov(rsi, #strs[b])
				m:mov(rax, rt.str)
				m:call(rax)
			else
				loadBoxed(rax, 1)   -- the VM reads out-of-range constants as nil
			end
			m:store(rbp, slot(a), rax)
		elseif BINARY[op] then
			guardNum(slot(b))
			guardNum(slot(c))
			-- a == c is the one shape the load of b would clobber, so it
			-- falls back to a temporary (see numDest).
			local d = a ~= c and numDest(slot(a), xmm0) or xmm0
			m:loadsd(d, rbp, slot(b))
			m[BINARY[op] .. "m"](m, d, rbp, slot(c))
			m:storesd(rbp, slot(a), d)
		elseif op == Op.GETTAB then
			m:load(rdi, rbp, slot(b))
			m:load(rsi, rbp, slot(c))
			emitFastGetTab("gts" .. i, "gtd" .. i, slot(c),
				shape[regOf(slot(b))] == true)
			m:label("gts" .. i)
			emitFastCdataGet("gcs" .. i, "gtd" .. i, slot(c), "g" .. i)
			m:label("gcs" .. i)
			m:mov(rax, rt.gettab)
			m:call(rax)
			m:label("gtd" .. i)
			m:store(rbp, slot(a), rax)
		elseif op == Op.SETTAB then
			m:load(rdi, rbp, slot(a))
			m:load(rsi, rbp, slot(b))
			m:load(rdx, rbp, slot(c))
			emitFastSetTab("sts" .. i, "std" .. i, slot(b),
				shape[regOf(slot(a))] == true)
			m:label("sts" .. i)
			emitFastCdataSet("scs" .. i, "std" .. i, slot(b), "s" .. i)
			m:label("scs" .. i)
			m:load(rdi, rbp, slot(a))
			m:load(rsi, rbp, slot(b))
			m:load(rdx, rbp, slot(c))
			m:mov(rax, rt.settab)
			m:call(rax)
			m:label("std" .. i)
		elseif op == Op.GETFIELD then
			local sf = sinkField and sinkField[i]
			if sf then
				m:load(rax, rbp, sinkBase + 8 * sf.idx)
				m:store(rbp, slot(a), rax)
			else
				loadKeyConst(rsi, c)
				m:load(rdi, rbp, slot(b))
				if strs[c] then
					emitFastGetField("gfs" .. i, "gfd" .. i, keyHash(strs[c]), slot(a), i)
					m:label("gfs" .. i)
				end
				m:mov(rax, rt.gettab)
				m:call(rax)
				if strs[c] then m:label("gfd" .. i) end
				m:store(rbp, slot(a), rax)
			end
		elseif op == Op.SETFIELD then
			local sf = sinkField and sinkField[i]
			if sf then
				m:load(rax, rbp, slot(b))
				m:store(rbp, sinkBase + 8 * sf.idx, rax)
			else
				loadKeyConst(rsi, c)
				m:load(rdi, rbp, slot(a))
				m:load(rdx, rbp, slot(b))
				if strs[c] and freshTable(i, a) then
					emitFastSetField("sfs" .. i, "sfd" .. i, keyHash(strs[c]), i, slot(b))
					-- The fast path clobbers the argument registers, so the helper's
					-- entry re-establishes them; re-interning the key is the price
					-- of the slow path, which the fast path only skips.
					m:label("sfs" .. i)
					loadKeyConst(rsi, c)
					m:load(rdi, rbp, slot(a))
					m:load(rdx, rbp, slot(b))
				end
				m:mov(rax, rt.settab)
				m:call(rax)
				if strs[c] then m:label("sfd" .. i) end
			end
		elseif op == Op.NEWTAB then
			local s = sinkNewtab and sinkNewtab[i]
			if s then
				loadBoxed(rax, 1)         -- the boxed nil, every field starts absent
				for k = 1, #s.fields do
					m:store(rbp, sinkBase + 8 * s.fields[k].idx, rax)
				end
				m:mov(rax, 1)
				m:store(rbp, sinkBase + 8 * s.stateIdx, rax)
			else
				m:mov(rdi, b)
				m:mov(rsi, c)
				m:mov(rax, rt.newtab)
				m:call(rax)
				m:store(rbp, slot(a), rax)
			end
		elseif op == Op.LEN then
			m:load(rax, rbp, slot(b))
			objTest(rax, r11)
			m:jne("lens" .. i)     -- not an object
			m:mov(r10, PAYL)
			m:band(r10, rax)       -- the object pointer
			m:loadb(r11, r10, 0)   -- the object kind
			m:cmp(r11, 0)          -- O_STR
			m:jne("lens" .. i)
			m:loadl(rax, r10, 16)  -- Str.len, zero-extended
			m:cvtsi2sd(xmm0, rax)
			m:storesd(rbp, slot(a), xmm0)
			m:jmp("lend" .. i)
			m:label("lens" .. i)
			m:load(rdi, rbp, slot(b))
			m:mov(rax, rt.len)
			m:call(rax)
			m:store(rbp, slot(a), rax)
			m:label("lend" .. i)
		elseif op == Op.NOT then
			falsy(b)
			m:jbe("not" .. i)   -- falsy -> true
			loadBoxed(rax, 2)
			m:jmp("notd" .. i)
			m:label("not" .. i)
			loadBoxed(rax, 3)
			m:label("notd" .. i)
			m:store(rbp, slot(a), rax)
		elseif op == Op.UNM then
			guardNum(slot(b))
			m:mov(r10, SIGN)
			m:load(rax, rbp, slot(b))
			m:bxor(rax, r10)
			m:store(rbp, slot(a), rax)
		elseif op == Op.BNOT then
			guardNum(slot(b))
			m:loadsd(xmm0, rbp, slot(b))
			m:cvttsd2si(rax, xmm0)
			m:bnot(rax)
			m:cvtsi2sd(xmm0, rax)
			m:storesd(rbp, slot(a), xmm0)
		elseif op == Op.IDIV or op == Op.MOD then
			guardNum(slot(b))
			guardNum(slot(c))
			m:loadsd(xmm0, rbp, slot(b))
			m:loadsd(xmm1, rbp, slot(c))
			m:divsd(xmm0, xmm1)
			m:roundsd(xmm0, xmm0, 1)   -- toward -inf
			if op == Op.MOD then
				m:mulsd(xmm0, xmm1)
				m:loadsd(xmm2, rbp, slot(b))
				m:subsd(xmm2, xmm0)
				m:storesd(rbp, slot(a), xmm2)
			else
				m:storesd(rbp, slot(a), xmm0)
			end
		elseif op == Op.POW then
			guardNum(slot(b))
			guardNum(slot(c))
			m:loadsd(xmm0, rbp, slot(b))
			m:loadsd(xmm1, rbp, slot(c))
			m:mov(rax, rt.pow)
			m:call(rax)
			m:storesd(rbp, slot(a), xmm0)
		elseif BITALU[op] or BITSH[op] then
			guardNum(slot(b))
			guardNum(slot(c))
			m:loadsd(xmm0, rbp, slot(b))
			m:cvttsd2si(rax, xmm0)
			m:loadsd(xmm1, rbp, slot(c))
			m:cvttsd2si(r10, xmm1)
			if BITALU[op] then
				m[BITALU[op]](m, rax, r10)
			else
				m:mov(rcx, r10)
				m[BITSH[op]](m, rax, "cl")
			end
			m:cvtsi2sd(xmm0, rax)
			m:storesd(rbp, slot(a), xmm0)
		end
	end
end

return M
