-- Compiler state and the primitives that manipulate it: scopes and register
-- allocation, upvalue resolution, jump patching, and user/internal labels.
-- Every codegen module works on the same plain `ctx` table; this file owns
-- its fields.
---
---@module "lj.compiler.context"

--- Register holding the environment table.
local ENV_REG = 0
--- Registers per frame.  The VM's REGS is 256 and the register operand is one
--- byte, so the compiler caps the count below both: a frame may use R[0..249]
--- (250 registers).  Every temporary must come through allocReg/reserveRegs so
--- a register index can never wrap or alias R[0] (globals).
local MAX_REGISTERS = 250
--- A wanted value count of "as many as there are".
local MULTI = -1
--- A wanted vararg count of "pack them into a table".
local PACK = 0

---@class lj.Codegen.Context
---@field chunk lj.Proto
---@field constantIndexes table<any, number>
---@field locals table<string, number>
---@field constLocals table<string, true>
---@field regCount number  first free register
---@field liveTop number   first register above every named local currently in scope
---@field labels table<string, number>  internal '@' labels, function-scoped
---@field patches table<string, number[]>  internal forward jumps, as op positions
---@field labelScopes {labels:table<string, number>, patches:table<string, number[]>}[]  user labels, one scope per block
---@field scopeStack {regCount:number, liveTop:number, decls:string[][], prev:table<string,number>, prevConst:table<string,true>}[]
---@field loopStack {cont:string, end_:string, base:number}[]
---@field outerCtx? lj.Codegen.Context
---@field capturedRegs? table<number, boolean>
---@field uvMap? table<string, number>
local function makeContext(chunk)
	return {
		chunk = chunk,
		constantIndexes = {},
		locals = {},
		constLocals = {},
		constVals = {},
		loopConsts = {},   -- for-loop variables: read-only, but shadowable
		regCount = ENV_REG + 1,
		maxReg = ENV_REG + 1,
		liveTop = ENV_REG + 1,
		labels = {},
		labelSeq = 0,
		patches = {},
		labelScopes = {},
		scopeStack = {},
		loopStack = {},
	}
end

local function enterScope(ctx)
	ctx.scopeStack[#ctx.scopeStack + 1] =
		{ regCount = ctx.regCount, liveTop = ctx.liveTop, decls = {}, prev = {}, prevConst = {} }
end

--- Emit a CLOSE if any local at or above `reg` was captured by a closure.
--- CLOSE takes the lowest register to close; everything above it goes too.
local function closeFrom(ctx, reg)
	if not ctx.capturedRegs then return end
	local found = false
	for capturedReg in pairs(ctx.capturedRegs) do
		if capturedReg >= reg then
			found = true
			ctx.capturedRegs[capturedReg] = nil
		end
	end
	if found then ctx.chunk:closeUpval(reg) end
end

local function exitScope(ctx)
	local frame = ctx.scopeStack[#ctx.scopeStack]
	ctx.scopeStack[#ctx.scopeStack] = nil

	closeFrom(ctx, frame.regCount)

	for name, outerReg in pairs(frame.prev) do
		ctx.locals[name] = outerReg
	end
	-- Unconditional: for-loop variables are marked const, so a shadowing scope
	-- can leave a stale entry behind.
	for _, names in ipairs(frame.decls) do
		for _, name in ipairs(names) do
			if not frame.prev[name] then
				ctx.locals[name] = nil
			end
			ctx.constLocals[name] = nil
			ctx.constVals[name] = nil
			ctx.loopConsts[name] = nil
		end
	end
	-- Re-mark shadowed outer consts.
	for name in pairs(frame.prevConst) do
		ctx.constLocals[name] = true
	end
	ctx.regCount = frame.regCount
	ctx.liveTop = frame.liveTop
end

local function allocReg(ctx)
	local reg = ctx.regCount
	if reg >= MAX_REGISTERS then error("codegen: too many registers") end
	ctx.regCount = reg + 1
	if ctx.regCount > ctx.maxReg then ctx.maxReg = ctx.regCount end
	return reg
end

local function allocRegs(ctx, count)
	local base = ctx.regCount
	for _ = 1, count do allocReg(ctx) end
	return base
end

--- Reserve registers up to the exclusive bound `top` (the first free register
--- after the reservation).  Code paths that lay out a call window or a record
--- directly used to bump regCount with math.max, which let R[>=250] reach the
--- serializer and wrap.  This is the single checked form for those paths.
---@param top number
local function reserveRegs(ctx, top)
	if top > MAX_REGISTERS then error("codegen: too many registers") end
	if top > ctx.regCount then ctx.regCount = top end
	if ctx.regCount > ctx.maxReg then ctx.maxReg = ctx.regCount end
end

--- After a direct regCount assignment: keep the high-water mark in sync and
--- reject any path that bypassed the allocator.
local function markReg(ctx)
	if ctx.regCount > MAX_REGISTERS then error("codegen: too many registers") end
	if ctx.regCount > ctx.maxReg then ctx.maxReg = ctx.regCount end
end

--- A register to compile an expression's operands into, writing through `dst`
--- afterwards.  Everything below `ctx.liveTop` is a named local (or loop
--- state) that must survive the operand evaluation, so a destination there
--- gets a fresh register: writing the operands to `dst` would clobber a live
--- value before the caller reads it.  At or above `liveTop` the destination is
--- a temporary the caller owns, dead until the expression writes it, so it is
--- reused.
---@return number
local function scratchReg(ctx, dst)
	if dst < ctx.liveTop then return allocReg(ctx) end
	return dst
end

--- Bind names to already-reserved consecutive registers starting at `base`.
--- Binding happens after the initializers are compiled, so `local x = x` sees
--- the outer x.
local function bindLocals(ctx, names, base)
	local frame = ctx.scopeStack[#ctx.scopeStack]
	for i, name in ipairs(names) do
		if frame then
			local outerReg = ctx.locals[name]
			if outerReg and not frame.prev[name] then
				frame.prev[name] = outerReg
			end
			if ctx.constLocals[name] and not frame.prevConst[name] then
				frame.prevConst[name] = true
				ctx.constLocals[name] = nil
			end
		end
		ctx.locals[name] = base + i - 1
	end
	if frame then
		frame.decls[#frame.decls + 1] = names
	end
	ctx.liveTop = math.max(ctx.liveTop, base + #names)
end

local function resolveLocal(ctx, name)
	return ctx.locals[name]
end

local function markCaptured(ctx, reg)
	if ctx then
		ctx.capturedRegs = ctx.capturedRegs or {}
		ctx.capturedRegs[reg] = true
	end
end

--- The upvalue index `name` has in `ctx`, adding the entry to ctx.chunk.upvalues.
---@return number? upvalueIndex
local function resolveUpvalue(ctx, name)
	if not ctx.outerCtx then return nil end
	if ctx.uvMap[name] then return ctx.uvMap[name] end

	local outerReg = ctx.outerCtx.locals[name]
	if outerReg then
		for i, upvalueReg in ipairs(ctx.chunk.upvalues) do
			if upvalueReg == outerReg then
				ctx.uvMap[name] = i
				return i
			end
		end
		local upvalueIndex = #ctx.chunk.upvalues + 1
		ctx.chunk.upvalues[upvalueIndex] = outerReg
		ctx.uvMap[name] = upvalueIndex
		markCaptured(ctx.outerCtx, outerReg)
		return upvalueIndex
	end

	local outerUpvalueIndex = ctx.outerCtx.uvMap[name]
	if not outerUpvalueIndex then
		outerUpvalueIndex = resolveUpvalue(ctx.outerCtx, name)
		if not outerUpvalueIndex then return nil end
	end
	local upvalueIndex = #ctx.chunk.upvalues + 1
	ctx.chunk.upvalues[upvalueIndex] = -outerUpvalueIndex
	ctx.uvMap[name] = upvalueIndex
	return upvalueIndex
end

---@return number? reg, number? upvalueIndex
local function resolveName(ctx, name)
	local reg = resolveLocal(ctx, name)
	if reg then return reg end
	return nil, resolveUpvalue(ctx, name)
end

--- A fresh internal label.  The '@' prefix keeps these out of the namespace of
--- user-written goto labels: '@' cannot start an identifier.
local function newLabel(ctx, kind)
	ctx.labelSeq = ctx.labelSeq + 1
	return "@" .. kind .. ctx.labelSeq
end

--- True for a compiler-generated label.  Generated labels are function-scoped;
--- user labels are scoped to the block that declares them.
local function isInternalLabel(name)
	return string.byte(name, 1) == 64 -- '@'
end

--- Point a jump already emitted at `pos` towards `target`.
local function patchAt(ctx, pos, target)
	local offset = target - pos - 1
	if offset < -32768 or offset > 32767 then error("codegen: jump out of range") end
	ctx.chunk.ops[pos][3] = offset
end

--- Queue a forward patch for an internal label at the current end of the code.
local function patchTo(ctx, name)
	local patches = ctx.patches[name]
	if not patches then
		patches = {}
		ctx.patches[name] = patches
	end
	patches[#patches + 1] = ctx.chunk.opCount
end

--- Open a block's user-label namespace.
local function enterLabelBlock(ctx)
	ctx.labelScopes[#ctx.labelScopes + 1] = { labels = {}, patches = {} }
end

local function leaveLabelBlock(ctx)
	local scope = ctx.labelScopes[#ctx.labelScopes]
	ctx.labelScopes[#ctx.labelScopes] = nil
	local parent = ctx.labelScopes[#ctx.labelScopes]
	if not parent then return end
	-- A forward goto here may target a label that an enclosing block defines
	-- after this one closes, so its unresolved patches move outward.
	for name, patches in pairs(scope.patches) do
		local outer = parent.patches[name]
		if not outer then
			outer = {}
			parent.patches[name] = outer
		end
		for i = 1, #patches do outer[#outer + 1] = patches[i] end
	end
end

--- The position of a user label visible from the current block.
---@return number?
local function findUserLabel(ctx, name)
	for i = #ctx.labelScopes, 1, -1 do
		local target = ctx.labelScopes[i].labels[name]
		if target then return target end
	end
	return nil
end

--- A backward jump resolves now; a forward one waits in this block's scope.
local function finishJump(ctx, name, pos)
	if isInternalLabel(name) then
		patchTo(ctx, name)
		return
	end
	local target = findUserLabel(ctx, name)
	if target then
		patchAt(ctx, pos, target)
		return
	end
	local scope = ctx.labelScopes[#ctx.labelScopes]
	if not scope then error("codegen: goto outside of a block") end
	local patches = scope.patches[name]
	if not patches then
		patches = {}
		scope.patches[name] = patches
	end
	patches[#patches + 1] = pos
end

local function defineLabel(ctx, name)
	if isInternalLabel(name) then
		ctx.labels[name] = ctx.chunk.opCount + 1
		return
	end
	local scope = ctx.labelScopes[#ctx.labelScopes]
	if not scope then error("codegen: label outside of a block") end
	local target = ctx.chunk.opCount + 1
	scope.labels[name] = target
	local patches = scope.patches[name]
	if patches then
		for i = 1, #patches do patchAt(ctx, patches[i], target) end
		scope.patches[name] = nil
	end
end

local function jumpTo(ctx, name)
	ctx.chunk:jmp(0)
	finishJump(ctx, name, ctx.chunk.opCount)
end

local function jumpIfFalseTo(ctx, cond, name)
	ctx.chunk:jmpIfFalse(cond, 0)
	finishJump(ctx, name, ctx.chunk.opCount)
end

--- Internal labels are always defined by the time the chunk ends; user labels
--- were checked by the parser's validator.
local function applyPatches(ctx)
	for name, patches in pairs(ctx.patches) do
		local target = ctx.labels[name]
		if target then
			for _, pos in ipairs(patches) do patchAt(ctx, pos, target) end
		end
	end
	ctx.patches = {}
	ctx.labels = {}
end

--- Reject a declaration that would shadow a const in scope.
local function checkNoConstShadow(ctx, names)
	for _, name in ipairs(names) do
		if ctx.constLocals[name] then
			error("cannot declare '" .. name .. "' - shadows a const variable")
		end
	end
end

local function enterLoop(ctx, labelCont, labelEnd)
	ctx.loopStack[#ctx.loopStack + 1] = { cont = labelCont, end_ = labelEnd, base = ctx.regCount }
end

local function leaveLoop(ctx)
	ctx.loopStack[#ctx.loopStack] = nil
end

return {
	ENV_REG = ENV_REG,
	MAX_REGISTERS = MAX_REGISTERS,
	MULTI = MULTI,
	PACK = PACK,
	makeContext = makeContext,
	enterScope = enterScope,
	closeFrom = closeFrom,
	exitScope = exitScope,
	allocReg = allocReg,
	allocRegs = allocRegs,
	reserveRegs = reserveRegs,
	markReg = markReg,
	scratchReg = scratchReg,
	bindLocals = bindLocals,
	resolveLocal = resolveLocal,
	resolveName = resolveName,
	newLabel = newLabel,
	patchTo = patchTo,
	enterLabelBlock = enterLabelBlock,
	leaveLabelBlock = leaveLabelBlock,
	defineLabel = defineLabel,
	jumpTo = jumpTo,
	jumpIfFalseTo = jumpIfFalseTo,
	applyPatches = applyPatches,
	checkNoConstShadow = checkNoConstShadow,
	enterLoop = enterLoop,
	leaveLoop = leaveLoop,
}
