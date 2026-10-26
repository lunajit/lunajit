-- jit.emit.loops — FPREP/FLOOP/FFLOOP.  The loop bodies are kept as three
-- helper calls rather than per-opcode functions so the main dispatch stays
-- one function (UNITS.md U18).

local asm = require("lj.asm")
local opcode = require("lj.jit.opcode")
local Op = opcode.Op
local support = require("lj.jit.analysis.support")
local slot = support.slot

local rbp = asm.rbp
local xmm0, xmm1, xmm2, xmm3 = asm.rax, asm.rcx, asm.rdx, asm.rbx
local XMM = { [0] = asm.rax, asm.rcx, asm.rdx, asm.rbx, asm.rsp, asm.rbp, asm.rsi, asm.rdi }

local M = {}

---@param e table
function M.install(e)
	local m, plan = e.m, e.plan
	local region, first, last = plan.region, plan.first, plan.last
	local loopRegs = plan.loopRegs
	local writeBase, writeCount = plan.writeBase, plan.writeCount
	local guardNum = e.guardNum
	local numDest = e.numDest
	local zeroOff = plan.zeroOff

	local function zero3()
		m:loadsd(xmm3, rbp, zeroOff)
	end

	local function emitFloop(i, a, b, op, targetLabel)
				local stateSafe = op == Op.FFLOOP
				if region and not stateSafe then
					stateSafe = true
					for j = first + 1, i - 1 do
						local wb, wc = writeBase[j], writeCount[j]
						if wc < 0 or (wc > 0 and wb <= a + 2 and wb + wc - 1 >= a) then
							stateSafe = false
							break
						end
					end
				end
				if not stateSafe then
					guardNum(slot(a))
					guardNum(slot(a + 1))
					guardNum(slot(a + 2))
				end
				local stepReg, limitReg = xmm1, xmm2
				if loopRegs and region and stateSafe then
					stepReg, limitReg = XMM[6], XMM[7]
				else
					m:loadsd(xmm2, rbp, slot(a + 1))
					m:loadsd(xmm1, rbp, slot(a + 2))
				end
				-- The counter keeps its cached register when there is one, so
				-- the increment is a single add and the comparison reads the
				-- sum instead of a reloaded slot.
				local ctr = numDest(slot(a), xmm0)
				m:loadsd(ctr, rbp, slot(a))
				m:addsd(ctr, stepReg)
				m:storesd(rbp, slot(a), ctr)
				if not (loopRegs and region and stateSafe) then zero3() end
				local noNaN = stateSafe and not os.getenv("LJ_NONAAN")
				m:ucomisd(stepReg, xmm3)
				if not noNaN then m:jp("flp" .. i) end
				m:jb("fln" .. i)
				m:label("flp" .. i)
				m:ucomisd(ctr, limitReg)
				if not noNaN then m:jp("fld" .. i) end   -- NaN: stop looping
				m:jbe(targetLabel(i + 1 + b))  -- it <= fin: loop
				m:jmp("fld" .. i)
				m:label("fln" .. i)
				m:ucomisd(ctr, limitReg)
				m:jae(targetLabel(i + 1 + b))  -- it >= fin: loop
				m:label("fld" .. i)
				if region and i == last then m:jmp("rexit") end
	end

	local function emitFprep(i, a, b, targetLabel)
				guardNum(slot(a))      -- it
				guardNum(slot(a + 1))  -- fin
				guardNum(slot(a + 2))  -- step
				m:loadsd(xmm0, rbp, slot(a))
				m:loadsd(xmm2, rbp, slot(a + 1))
				m:loadsd(xmm1, rbp, slot(a + 2))
				zero3()
				m:ucomisd(xmm1, xmm3)
				m:jp("fpp" .. i)
				m:jb("fpn" .. i)
				m:label("fpp" .. i)
				m:ucomisd(xmm0, xmm2)
				m:ja(targetLabel(i + 1 + b))   -- it > fin: empty range
				m:jmp("fpd" .. i)
				m:label("fpn" .. i)
				m:ucomisd(xmm0, xmm2)
				m:jp("fpd" .. i)            -- NaN: the compare is false, run the body
				m:jb(targetLabel(i + 1 + b))   -- it < fin: empty range
				m:label("fpd" .. i)
				if loopRegs and region then
					m:loadsd(XMM[7], rbp, slot(a + 1))   -- limit (alias rdi)
					m:loadsd(XMM[6], rbp, slot(a + 2))   -- step (alias rsi)
					zero3()                            -- 0.0, for the sign test
				end
	end

	e.emitFloop, e.emitFprep = emitFloop, emitFprep
end

return M
