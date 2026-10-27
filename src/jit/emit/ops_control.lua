-- jit.emit.ops_control — JMP/JF, the compares and EQ, CALL/RET, and CONCAT.
-- One closure per compile; the dispatch loop in ops.lua calls it once per
-- emitted op (UNITS.md U25).

local asm = require("lj.asm")
local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local support = require("lj.jit.analysis.support")
local slot = support.slot

local rax, rcx, rdx, rsi, rdi, rbp, rbx, r10, r11, r12, r15 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rbp, asm.rbx,
      asm.r10, asm.r11, asm.r12, asm.r15
local xmm0, xmm1 = asm.rax, asm.rcx

local M = {}

---@param e table
function M.install(e)
	local m, plan = e.m, e.plan
	local ops = plan.ops
	local rt = plan.rt
	local typeEq, typeInfo, inlineInfo = plan.typeEq, plan.typeInfo, plan.inlineInfo
	local chainSkip, chainStore = plan.chainSkip, plan.chainStore
	local topOff, nresOff = plan.topOff, plan.nresOff
	local guardNum, objTest = e.guardNum, e.objTest
	local loadBoxed, falsy = e.loadBoxed, e.falsy
	local bailIf, bailTo = e.bailIf, e.bailTo
	local emitType, emitTypeEq = e.emitType, e.emitTypeEq
	local emitCall, emitInlineCall = e.emitCall, e.emitInlineCall
	local closeAll, epilogue = e.closeAll, e.epilogue
	local targetLabel = e.targetLabel
	local loadKeyConst = e.loadKeyConst
	local constIsNum = support.constIsNumFor(plan.consts)

	--- R[a] = R[b] == K[c]: the comparison body, reading the constant
	--- straight from the constant pool (or through loadKeyConst for an
	--- interned string) instead of from a register.
	local function emitEqK(i, a, b, c)
		if constIsNum(c) then
			-- Numbers compare as IEEE doubles: -0.0 == 0.0, NaN != NaN.
			m:load(rax, rbp, slot(b))
			m:mov(r11, rax)
			m:band(r11, r15)
			m:cmp(r11, r15)
			m:je("eqkr" .. i)         -- b is not a number
			m:loadsd(xmm0, rbp, slot(b))
			m:loadsd(xmm1, r12, 8 * (c - 1))
			m:ucomisd(xmm0, xmm1)
			m:jp("eqkf" .. i)         -- unordered (NaN): unequal
			m:jne("eqkf" .. i)
			m:jmp("eqk" .. i)
			m:label("eqkr" .. i)
			-- b not a number, the constant is one: only cdata can still be
			-- equal, by numeric coercion, and that is the interpreter's job.
			objTest(rax, r11)
			m:je("eqkb" .. i)
			m:jmp("eqkf" .. i)
			m:label("eqkb" .. i)
			m:mov(r11, 2 ^ 48 - 1)
			m:band(r11, rax)
			m:loadb(r11, r11, 0)
			m:cmp(r11, 7)
			bailIf("je")
		else
			-- nil, a boolean or an interned string: raw Value equality is
			-- the whole comparison, except that cdata coerces by value.
			loadKeyConst(r10, c)
			m:load(rax, rbp, slot(b))
			m:cmp(rax, r10)
			m:je("eqk" .. i)
			objTest(rax, r11)
			m:je("eqkb" .. i)
			m:jmp("eqkf" .. i)
			m:label("eqkb" .. i)
			m:mov(r11, 2 ^ 48 - 1)
			m:band(r11, rax)
			m:loadb(r11, r11, 0)
			m:cmp(r11, 7)             -- cdata: coerce semantics, so bail
			bailIf("je")
		end
		m:label("eqkf" .. i)
		loadBoxed(rax, 2)
		m:jmp("eqkd" .. i)
		m:label("eqk" .. i)
		loadBoxed(rax, 3)
		m:label("eqkd" .. i)
		m:store(rbp, slot(a), rax)
	end

	--- LT/LE with the right operand either in a register (cOff) or in the
	--- constant pool (`constIdx`, always a number here: anything else bails
	--- so the interpreter's string/metamethod path runs).  The compare-and-
	--- branch fusion (chainSkip/chainStore) is shared by both forms.
	local function emitLtLe(i, isLe, a, bOff, cOff, constIdx)
		local jf = ops[i + 1]
		local pair = chainSkip[i + 1] and jf and jf[1] == Op.JF and jf[2] == a
		local fused = pair and not chainStore[i + 1]
		local kept = pair and chainStore[i + 1]
		local toFalse = pair and targetLabel(i + 2 + jf[3]) or ("ltf" .. i)
		guardNum(bOff)
		if constIdx then
			m:loadsd(xmm0, rbp, bOff)
			m:loadsd(xmm1, r12, 8 * (constIdx - 1))
		else
			guardNum(cOff)
			m:loadsd(xmm0, rbp, bOff)
			m:loadsd(xmm1, rbp, cOff)
		end
		m:ucomisd(xmm0, xmm1)
		if fused then
			m:jp(toFalse)
			if not isLe then m:jae(toFalse) else m:ja(toFalse) end
		elseif kept then
			m:jp("ltf" .. i)                -- NaN: false
			if not isLe then m:jb("ltt" .. i) else m:jbe("ltt" .. i) end
			m:label("ltf" .. i)
			loadBoxed(rax, 2)
			m:store(rbp, slot(a), rax)
			m:jmp(toFalse)
			m:label("ltt" .. i)
			loadBoxed(rax, 3)
			m:store(rbp, slot(a), rax)
		else
			m:jp("ltf" .. i)   -- NaN: the compare is false
			if not isLe then m:jb("ltt" .. i) else m:jbe("ltt" .. i) end
			m:label("ltf" .. i)
			loadBoxed(rax, 2)
			m:jmp("ltd" .. i)
			m:label("ltt" .. i)
			loadBoxed(rax, 3)
			m:label("ltd" .. i)
			m:store(rbp, slot(a), rax)
		end
	end

	e.emitControl = function(i, op, a, b, c)
		if op == Op.JMP then
			m:jmp(targetLabel(i + 1 + b))
		elseif op == Op.JT then
			-- Preserve NOT's write, then branch on the *old* value: the
			-- interpreter's JT does R[a] = not old; if old then pc += b.
			falsy(a)
			m:jbe("jtfalse" .. i)
			loadBoxed(rax, 2)       -- old value was truthy -> not = false
			m:store(rbp, slot(a), rax)
			m:jmp(targetLabel(i + 1 + b))
			m:label("jtfalse" .. i)
			loadBoxed(rax, 3)       -- old value was falsy -> not = true
			m:store(rbp, slot(a), rax)
		elseif op == Op.JF then
			falsy(a)
			m:jbe(targetLabel(i + 1 + b))
		elseif op == Op.LT or op == Op.LE or op == Op.LTK or op == Op.LEK then
			if op == Op.LTK or op == Op.LEK then
				-- A non-numeric constant needs the string/coercion/metamethod
				-- path, which the interpreter owns.
				if not constIsNum(c) then bailTo() return end
				emitLtLe(i, op == Op.LEK, a, slot(b), nil, c)
			else
				emitLtLe(i, op == Op.LE, a, slot(b), slot(c), nil)
			end
		elseif (op == Op.EQ or op == Op.EQK) and typeEq[i] then
			emitTypeEq(i, a, typeEq[i].reg, typeEq[i].name)
		elseif op == Op.EQ or op == Op.EQK then
			if op == Op.EQK then
				emitEqK(i, a, b, c)
			else
				m:load(rax, rbp, slot(b))
				m:load(r10, rbp, slot(c))
				-- Numbers need an IEEE compare, not raw NaN-boxed equality:
				-- -0.0 == 0.0, and an equal NaN bit pattern is still unequal.
				-- Everything else keeps the raw fast path below.
				m:mov(r11, rax)
				m:band(r11, r15)
				m:cmp(r11, r15)
				m:je("eqr" .. i)          -- b is not a number: raw/object path
				m:mov(r11, r10)
				m:band(r11, r15)
				m:cmp(r11, r15)
				m:jne("eqn" .. i)         -- both are numbers
				-- b is a number and c is nil, a boolean or an object.
				objTest(r10, r11)
				m:je("eqc" .. i)          -- object: eqc bails on cdata, else false
				m:jmp("eqf" .. i)         -- nil/boolean: unequal
				m:label("eqn" .. i)
				m:loadsd(xmm0, rbp, slot(b))
				m:loadsd(xmm1, rbp, slot(c))
				m:ucomisd(xmm0, xmm1)
				m:jp("eqf" .. i)          -- unordered (NaN): unequal
				m:jne("eqf" .. i)
				m:jmp("eq" .. i)
				m:label("eqr" .. i)
				m:cmp(rax, r10)
				m:je("eq" .. i)
				objTest(rax, r11)
				m:je("eqb" .. i)          -- b is an object
				objTest(r10, r11)
				m:je("eqc" .. i)          -- c is an object
				m:jmp("eqf" .. i)         -- both non-objects: unequal
				m:label("eqb" .. i)
				m:mov(r11, 2 ^ 48 - 1)
				m:band(r11, rax)
				m:loadb(r11, r11, 0)
				m:cmp(r11, 7)
				bailIf("je")
				m:cmp(r11, 1)
				m:jne("eqf" .. i)         -- strings and closures: unequal
				objTest(r10, r11)
				m:jne("eqf" .. i)         -- c is not an object: unequal
				m:label("eqc" .. i)
				m:mov(r11, 2 ^ 48 - 1)
				m:band(r11, r10)
				m:loadb(r11, r11, 0)
				m:cmp(r11, 7)
				bailIf("je")
				m:cmp(r11, 1)
				m:jne("eqf" .. i)         -- strings and closures: unequal
				bailTo()                  -- both tables: the interpreter checks __eq
				m:label("eqf" .. i)
				loadBoxed(rax, 2)
				m:jmp("eqd" .. i)
				m:label("eq" .. i)
				loadBoxed(rax, 3)
				m:label("eqd" .. i)
				m:store(rbp, slot(a), rax)
			end
		elseif op == Op.CALL and typeInfo[i] then
			emitType(i, a, c)
		elseif op == Op.CALL and inlineInfo[i] then
			emitInlineCall(i, a, b, c)
		elseif op == Op.CALL then
			emitCall(i, a, b, c)
		elseif op == Op.CONCAT then
			m:load(rdi, rbp, slot(b))
			m:load(rsi, rbp, slot(c))
			m:mov(rax, rt.concat)
			m:call(rax)
			m:store(rbp, slot(a), rax)
		elseif op == Op.RET then
			local capOff = plan.retNresOff or (topOff and nresOff)
			if b >= 1 and capOff and plan.rt then
				-- Fixed-result return truncates to the caller's want, exactly as
				-- run()'s L_RET does.  A callee returning more values than wanted
				-- must not write past the caller's result slot.
				local cap, loop, done2 = "rfc" .. i, "rfl" .. i, "rfd" .. i
				m:mov(r10, b - 1)
				m:load(r11, rbp, capOff)
				m:test(r11, r11)
				m:js(cap)                 -- negative: every result
				m:cmp(r10, r11)
				m:jle(cap)
				m:mov(r10, r11)           -- fewer wanted than returned
				m:label(cap)
				m:bxor(r11, r11)
				m:label(loop)
				m:cmp(r11, r10)
				m:jae(done2)
				m:mov(rcx, r11)
				m:shl(rcx, 3)
				m:mov(rax, rbx)
				m:add(rax, rcx)           -- &ret[j]
				m:mov(rdx, rbp)
				m:sub(rdx, rcx)
				m:load(rdx, rdx, slot(a)) -- slot(a + j)
				m:store(rax, 0, rdx)
				m:inc(r11)
				m:jmp(loop)
				m:label(done2)
				m:mov(rbx, r10)           -- closeAll may clobber caller-saved r10
				closeAll()
				m:mov(rax, rbx)
				epilogue()
			elseif b >= 1 then
				local n = b - 1
				for j = 0, n - 1 do
					m:load(rax, rbp, slot(a + j))
					m:store(rbx, 8 * j, rax)
				end
				closeAll()
				m:mov(rax, n)
				epilogue()
			else
				m:load(r10, rbp, topOff)
				m:sub(r10, a)
				m:load(r11, rbp, nresOff)
				m:test(r11, r11)
				m:js("rtn" .. i)
				m:cmp(r10, r11)
				m:jle("rtn" .. i)
				m:mov(r10, r11)
				m:label("rtn" .. i)
				m:bxor(r11, r11)
				m:label("rtl" .. i)
				m:cmp(r11, r10)
				m:jae("rtd" .. i)
				m:mov(rcx, r11)
				m:shl(rcx, 3)
				m:mov(rax, rbx)
				m:add(rax, rcx)                -- &ret[j]
				m:mov(rdx, rbp)
				m:sub(rdx, rcx)
				m:load(rdx, rdx, slot(a))      -- slot(a + j)
				m:store(rax, 0, rdx)
				m:inc(r11)
				m:jmp("rtl" .. i)
				m:label("rtd" .. i)
				if plan.rt then m:mov(rbx, r10) end
				closeAll()
				if plan.rt then m:mov(rax, rbx) else m:mov(rax, r10) end
				epilogue()
			end
		end
	end
end

return M
