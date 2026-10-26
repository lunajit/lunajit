-- jit.emit.sink — materialization of the scalar-replaced fresh tables.
--
-- The normal path never allocates: NEWTAB clears the field slots and latches
-- the sink's state slot, GETFIELD/SETFIELD become slot moves.  The two cold
-- exits (`rexit` and `bail`) call the code below, which rebuilds the table
-- the register must hold when the interpreter resumes: one NEWTAB, then one
-- SETTAB per field whose value comes straight from the field slot.  The
-- state slot gates the whole block, so a region that bailed before its
-- NEWTAB (or never entered the loop body) leaves the register untouched.

local asm = require("lj.asm")
local support = require("lj.jit.analysis.support")
local slot = support.slot

local rax, rdx, rsi, rdi, rbp = asm.rax, asm.rdx, asm.rsi, asm.rdi, asm.rbp

local M = {}

---@param e table
function M.install(e)
	local m, plan, rt = e.m, e.plan, e.plan.rt
	local base = plan.sinkBase
	local loadKeyConst = e.loadKeyConst
	local seq = 0

	--- Emit the guarded materialization of every sink.  `tag` only keeps the
	--- labels unique between the rexit and bail copies.
	e.emitSinkMaterialize = function(tag)
		if not plan.sinkList or not plan.region then return end
		local pcOff = base + 8 * plan.sinkPcIdx
		m:store(rbp, pcOff, rax)   -- the region bail resume pc
		for _, s in ipairs(plan.sinkList) do
			seq = seq + 1
			local done = "sk" .. tag .. seq
			m:load(rax, rbp, base + 8 * s.stateIdx)
			m:test(rax, rax)
			m:je(done)
			-- Replay the constructor's size hints so the rebuilt table is
			-- exactly what an unsunk NEWTAB would have preallocated.
			m:mov(rdi, s.asize or 0)
			m:mov(rsi, s.hsize or 0)
			m:mov(rax, rt.newtab)
			m:call(rax)
			m:store(rbp, slot(s.reg), rax)
			for _, f in ipairs(s.fields) do
				m:load(rdi, rbp, slot(s.reg))
				loadKeyConst(rsi, f.key)
				m:load(rdx, rbp, base + 8 * f.idx)
				m:mov(rax, rt.settab)
				m:call(rax)
			end
			m:label(done)
		end
		m:load(rax, rbp, pcOff)
	end
end

return M
