-- jit.emit.upvalues — CLOSURE/GETUPV/SETUPV/CLOSE and the close-all helper
-- used by returns and bail paths.  Extracted verbatim from codegen.lua
-- (UNITS.md U18).

local asm = require("lj.asm")
local support = require("lj.jit.analysis.support")
local slot = support.slot

local rax, rcx, rdx, rsi, rdi, rbp, r10, r12 =
      asm.rax, asm.rcx, asm.rdx, asm.rsi, asm.rdi, asm.rbp, asm.r10, asm.r12

local M = {}

---@param e table
function M.install(e)
	local m, plan = e.m, e.plan
	local rt, hasClosure, openOff = plan.rt, plan.hasClosure, plan.openOff
	local clsOff, cacheUpvalueSlots = plan.clsOff, plan.cacheUpvalueSlots

	local function closeAll()
		if not hasClosure then return end
		m:mov(rdi, rbp)
		m:add(rdi, openOff)
		m:bxor(rsi, rsi)
		m:mov(rax, rt.close)
		m:call(rax)
	end

	local function emitClosure(a, b)
				m:load(rdi, r12, 8 * (b - 1))
				m:load(rsi, rbp, clsOff)
				m:mov(rdx, rbp)
				m:add(rdx, slot(0))
				m:mov(rcx, rbp)
				m:add(rcx, openOff)
				m:mov(rax, rt.closure)
				m:call(rax)
				m:store(rbp, slot(a), rax)
	end

	local function emitGetUpv(a, b)
				if clsOff and cacheUpvalueSlots then
					m:load(rax, rbp, clsOff - 8 * b)
					m:load(rax, rax, 0)
				else
					m:load(rax, rbp, clsOff)
					m:load(rax, rax, 24)            -- cl->upvals
					m:load(rax, rax, 8 * (b - 1))   -- the Upval
					m:load(rax, rax, 16)            -- u->slot
					m:load(rax, rax, 0)
				end
				m:store(rbp, slot(a), rax)
	end

	local function emitSetUpv(a, b)
				m:load(r10, rbp, clsOff)
				m:load(r10, r10, 24)
				m:load(r10, r10, 8 * (a - 1))
				m:load(r10, r10, 16)
				m:load(rax, rbp, slot(b))
				m:store(r10, 0, rax)
	end

	local function emitClose(a)
				if hasClosure then
					m:mov(rdi, rbp)
					m:add(rdi, openOff)
					m:mov(rsi, rbp)
					m:add(rsi, slot(a))
					m:mov(rax, rt.close)
					m:call(rax)
				end
	end

	e.closeAll = closeAll
	e.emitClosure, e.emitGetUpv = emitClosure, emitGetUpv
	e.emitSetUpv, e.emitClose = emitSetUpv, emitClose
end

return M
