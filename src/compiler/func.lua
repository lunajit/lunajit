-- Per-function compilation state: the register allocator, lexical scopes and
-- locals, upvalue resolution, jump lists, labels, and loop/branch targets.
-- The Proto itself (instructions, constants) lives in emit.lua.
--
-- Registers R[0..249] are the frame.  Named locals occupy a prefix that only
-- grows while a block is open (`liveTop` is one past the last one); temporaries
-- live above it and die at the end of the expression that allocates them.
-- Params arrive in R[0..numparams-1] and are ordinary locals.
---
---@module "lj.compiler.func"

local Proto = require("lj.compiler.emit")

--- Registers per frame.  A register operand is one byte and the loader caps
--- framesize at 250, so every allocation path goes through the checks below.
local MAX_REG = 250

local Func = {}
Func.__index = Func

---@param params? string[]
---@param isvararg? boolean
---@param varargName? string  `...xs`: a table of the varargs plus `.n`
---@param parent? lj.Func
---@param src string
function Func.new(params, isvararg, varargName, parent, src)
	local proto = Proto.new()
	proto.numparams = params and #params or 0
	proto.isvararg = isvararg and 1 or 0
	local f = setmetatable({
		p = proto,
		parent = parent,
		src = src or "",
		compileFn = parent and parent.compileFn,
		reg = 0, maxreg = 0, liveTop = 0,
		locals = {},      -- name -> { reg = r, const = bool }
		cv = {},          -- name -> folded value of a const local
		captured = {},    -- reg -> true while a closure still sees it open
		upindex = {},     -- name -> 0-based upvalue index in this function
		uvdesc = {},      -- 0-based: >= 0 captures parent R[n], < 0 shares upvalue -n-1
		scopes = {}, loops = {},
		labels = {}, patches = {}, lscopes = {}, labelSeq = 0,
	}, Func)
	if params then
		if #params > MAX_REG then error("codegen: too many registers", 0) end
		for i = 1, #params do f.locals[params[i]] = { reg = i - 1 } end
		f.reg, f.maxreg, f.liveTop = #params, #params, #params
	end
	if varargName then
		local reg = f:alloc()
		proto:emit("VARGT", reg)
		f.locals[varargName] = { reg = reg, const = true }
		f.liveTop = f.reg
	end
	return f
end

-- ============================================================================
-- Registers
-- ============================================================================

function Func:alloc()
	local reg = self.reg
	if reg >= MAX_REG then error("codegen: too many registers", 0) end
	self.reg = reg + 1
	if self.reg > self.maxreg then self.maxreg = self.reg end
	return reg
end

function Func:allocN(count)
	local base = self.reg
	for _ = 1, count do self:alloc() end
	return base
end

--- Reserves up to the exclusive bound `top`, validating limit and high-water.
function Func:reserve(top)
	if top > MAX_REG then error("codegen: too many registers", 0) end
	if top > self.reg then self.reg = top end
	if self.reg > self.maxreg then self.maxreg = self.reg end
end

-- ============================================================================
-- Scopes and locals
-- ============================================================================

function Func:enterScope()
	self.scopes[#self.scopes + 1] = {
		reg = self.reg, liveTop = self.liveTop, decls = {}, prev = {},
	}
end

--- Binds `names` to consecutive registers starting at `base`.  Binding happens
--- after the initializers are compiled, so `local x = x` reads the outer x.
function Func:bindLocals(names, base, isConst)
	local scope = self.scopes[#self.scopes]
	for i, name in ipairs(names) do
		if scope then scope.prev[name] = self.locals[name] end
		self.locals[name] = { reg = base + i - 1, const = isConst }
		self.cv[name] = nil
	end
	if scope then scope.decls[#scope.decls + 1] = names end
	local top = base + #names
	if top > self.liveTop then self.liveTop = top end
end

--- Emits UCLO when a local at or above `reg` was captured, so its upvalue
--- cells take their current values before the registers are reused.
function Func:closeFrom(reg)
	local found = false
	for capturedReg in pairs(self.captured) do
		if capturedReg >= reg then
			self.captured[capturedReg] = nil
			found = true
		end
	end
	if found then self.p:emit("UCLO", reg) end
end

--- True when a captured local lives at or above `reg`, without consuming the
--- markers: a loop latch needs the close on every iteration, long after a
--- `continue` in the body decided to branch.  Markers are only dropped by
--- closeFrom, when the register's lifetime really ends.
function Func:hasCapturedFrom(reg)
	for capturedReg in pairs(self.captured) do
		if capturedReg >= reg then return true end
	end
	return false
end

function Func:exitScope()
	local scope = self.scopes[#self.scopes]
	self.scopes[#self.scopes] = nil
	if not scope then return end
	self:closeFrom(scope.reg)
	for _, names in ipairs(scope.decls) do
		for _, name in ipairs(names) do
			self.locals[name] = scope.prev[name]
			self.cv[name] = nil
		end
	end
	self.reg, self.liveTop = scope.reg, scope.liveTop
end

--- The local record for `name`, or nil.
function Func:localOf(name)
	return self.locals[name]
end

--- Rejects a declaration that would shadow a const in scope.
function Func:checkNoConstShadow(names)
	for _, name in ipairs(names) do
		local localVar = self.locals[name]
		if localVar and localVar.const then
			error("cannot declare '" .. name .. "' - shadows a const variable", 0)
		end
	end
end

--- Resolves `name` to a local register, or to an upvalue index (0-based).
---@return integer? reg, integer? uv
function Func:resolve(name)
	local localVar = self.locals[name]
	if localVar then return localVar.reg end
	return nil, self:resolveUpvalue(name)
end

--- The index `name` has as an upvalue of this function, adding the capture to
--- the parent when needed.  Returns nil when no enclosing function has it.
function Func:resolveUpvalue(name)
	local index = self.upindex[name]
	if index then return index end
	local parent = self.parent
	if not parent then return nil end
	local desc
	local outer = parent.locals[name]
	if outer then
		desc = outer.reg
		parent.captured[outer.reg] = true
	else
		local outerIndex = parent:resolveUpvalue(name)
		if outerIndex == nil then return nil end
		desc = -(outerIndex + 1)
	end
	index = #self.uvdesc
	self.uvdesc[index + 1] = desc
	self.upindex[name] = index
	return index
end

-- ============================================================================
-- Labels and jump lists
-- ============================================================================

--- A fresh compiler label.  '@' cannot start an identifier, so generated
--- labels never collide with user goto labels.
function Func:newLabel(kind)
	self.labelSeq = self.labelSeq + 1
	return "@" .. kind .. self.labelSeq
end

local function isInternal(name)
	return string.byte(name, 1) == 64 -- '@'
end

--- Records a jump to `name` that has already been emitted at the end of the
--- code; the label definition patches it.
function Func:patchTo(name)
	local list = self.patches[name]
	if not list then list = {}; self.patches[name] = list end
	list[#list + 1] = self.p.ncode
end

--- Emits `JMP` to `name`, closing open upvalues at or above R[closeReg] when
--- `closeReg` is non-zero.
function Func:jumpTo(name, closeReg)
	self.p:emit("JMP", closeReg or 0, 0, 0)
	self:finishJump(name)
end

--- Directs an already-emitted jump at `name`.  A backward label patches now;
--- a forward one joins the label's pending list.
function Func:finishJump(name)
	if isInternal(name) then
		local target = self.labels[name]
		if target then
			self.p:patchJump(self.p.ncode, target)
		else
			self:patchTo(name)
		end
		return
	end
	local target = self:findUserLabel(name)
	if target then
		self.p:patchJump(self.p.ncode, target)
		return
	end
	local scope = self.lscopes[#self.lscopes]
	if not scope then error("codegen: goto outside of a block", 0) end
	local list = scope.patches[name]
	if not list then list = {}; scope.patches[name] = list end
	list[#list + 1] = self.p.ncode
end

--- Opens the user-label namespace of a block.
function Func:enterLabelBlock()
	self.lscopes[#self.lscopes + 1] = { labels = {}, patches = {} }
end

function Func:leaveLabelBlock()
	local scope = self.lscopes[#self.lscopes]
	self.lscopes[#self.lscopes] = nil
	local parent = self.lscopes[#self.lscopes]
	if not parent then return end
	-- A forward goto here may target a label an enclosing block declares
	-- later, so its unresolved patches move outward.
	for name, list in pairs(scope.patches) do
		local outer = parent.patches[name]
		if not outer then outer = {}; parent.patches[name] = outer end
		for i = 1, #list do outer[#outer + 1] = list[i] end
	end
end

--- The position of a user label visible from the current block.
function Func:findUserLabel(name)
	for i = #self.lscopes, 1, -1 do
		local target = self.lscopes[i].labels[name]
		if target then return target end
	end
	return nil
end

--- Defines a label at the current end of the code and patches every jump
--- waiting for it.
function Func:defineLabel(name)
	local target = self.p.ncode + 1
	if isInternal(name) then
		self.labels[name] = target
		local list = self.patches[name]
		if list then
			for i = 1, #list do self.p:patchJump(list[i], target) end
			self.patches[name] = nil
		end
		return
	end
	local scope = self.lscopes[#self.lscopes]
	if not scope then error("codegen: label outside of a block", 0) end
	scope.labels[name] = target
	local list = scope.patches[name]
	if list then
		for i = 1, #list do self.p:patchJump(list[i], target) end
		scope.patches[name] = nil
	end
end

--- Patches every jump position in `list` to `target`.
function Func:patchList(list, target)
	if not list then return end
	for i = 1, #list do self.p:patchJump(list[i], target) end
end

--- Defers a jump list until the label `name` is defined, or patches it now
--- when the label is already behind us.
function Func:jumpListTo(list, name)
	if not list or #list == 0 then return end
	local target = self.labels[name]
	if target then
		self:patchList(list, target)
		return
	end
	local pending = self.patches[name]
	if not pending then pending = {}; self.patches[name] = pending end
	for i = 1, #list do pending[#pending + 1] = list[i] end
end

-- ============================================================================
-- Loops
-- ============================================================================

---@param contName string  `continue` target
---@param endName string   `break` target
---@param base number      first register the loop owns; branches close above it
function Func:enterLoop(contName, endName, base)
	self.loops[#self.loops + 1] = { cont = contName, break_ = endName, base = base }
end

function Func:leaveLoop()
	self.loops[#self.loops] = nil
end

function Func:loop()
	return self.loops[#self.loops]
end

return Func
