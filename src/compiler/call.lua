-- Calls: argument layout, method calls (SELF), the record-constructor fast
-- path, and result placement.  `compileExpr` is injected by init.lua because
-- call.lua and expr.lua would otherwise require each other.
---
---@module "lj.compiler.call"

local context = require("lj.compiler.context")
local constants = require("lj.compiler.constants")

local MULTI = context.MULTI
local allocReg = context.allocReg
local markReg = context.markReg

local constIdx = constants.constIdx
local getField = constants.getField
local isMultiValue = constants.isMultiValue

local compileExpr

--- The field names of a table constructor a call can build in place, as a run
--- of `count` consecutive string constants starting at one index, or nil when
--- the shape does not qualify.  The run is appended rather than interned
--- through constIdx because the runtime reads the names from that index up.
---@return number? firstIndex, number? count
local function recordNames(ctx, node)
	if node.type ~= "table" then return nil end
	local fields = node.fields
	local count = #fields
	if count == 0 or count > 255 then return nil end
	for i = 1, count do
		if not fields[i].name then return nil end
	end
	if #ctx.chunk.constants + count > 255 then return nil end
	local firstIndex = #ctx.chunk.constants + 1
	for i = 1, count do
		ctx.chunk.constants[firstIndex + i - 1] = fields[i].name
	end
	return firstIndex, count
end

--- Emit a value at `reg`, keeping the high-water mark in sync.
local function compileInto(ctx, node, reg, nres)
	ctx.regCount = math.max(ctx.regCount, reg + 1)
	markReg(ctx)
	compileExpr(ctx, node, reg, nres)
end

--- Emit the argument list of a call and the CALL itself.  `base` holds the
--- callee and `argBase` the first argument slot (base+1, or base+2 for a
--- method call whose receiver is already in place).
---@param nres number  wanted result count, or MULTI
local function emitCall(ctx, args, base, argBase, nres)
	local argCount = #args
	-- `X { foo = 5 }`: NEWREC hands the field values to the callee, which fills
	-- a struct in place when it is one.  A callee that is not a struct ctype
	-- gets exactly the table it would always have got.
	if argCount == 1 and argBase == base + 1 then
		local firstIndex, fieldCount = recordNames(ctx, args[1])
		if firstIndex then
			local fields = args[1].fields
			for i = 1, fieldCount do
				compileInto(ctx, fields[i].value, base + 1 + i, 1)
			end
			ctx.chunk:newRecord(base, fieldCount, firstIndex)
			ctx.regCount = math.max(ctx.regCount, base + 2)
			markReg(ctx)
			ctx.chunk:call(base, 1, nres)
			return
		end
	end
	local nargs = (argBase - base - 1) + argCount
	for i, arg in ipairs(args) do
		local reg = argBase + i - 1
		ctx.regCount = math.max(ctx.regCount, reg + 1)
		markReg(ctx)
		if i == argCount and isMultiValue(arg) then
			compileExpr(ctx, arg, reg, MULTI)
			nargs = MULTI
		else
			compileExpr(ctx, arg, reg, 1)
		end
	end
	ctx.regCount = math.max(ctx.regCount, base + 1)
	markReg(ctx)
	ctx.chunk:call(base, nargs, nres)
end

--- Emit a call whose receiver has already been evaluated into `recv`, or a
--- plain call when `recv` is nil and the callee is already in `base`.
local function emitCallOn(ctx, node, base, recv, nres)
	local argBase = base + 1
	if node.method then
		-- SELF is both halves of a method lookup: the method into the call's
		-- base register and the receiver into the argument slot after it.
		local index = constIdx(ctx, node.method)
		ctx.regCount = math.max(ctx.regCount, base + 2)
		markReg(ctx)
		if index <= 255 then
			ctx.chunk:selfGet(base, recv, index)
		else
			-- The key field is one byte; a constant past it keeps the
			-- two-instruction form.
			getField(ctx, base, recv, node.method)
			ctx.chunk:move(base + 1, recv)
		end
		argBase = base + 2
	elseif recv then
		ctx.chunk:move(base, recv)
	end
	emitCall(ctx, node.args, base, argBase, nres)
end

--- Emit a call.  Arguments are laid out at base+1..; results land at base..
local function compileCallAt(ctx, node, base, nres)
	ctx.regCount = math.max(ctx.regCount, base + 1)
	markReg(ctx)
	if node.method then
		-- t:m(...) evaluates t once.  A local stays in its own register: SELF
		-- reads it and writes base and base+1, so copying it first would add
		-- back the MOVE that SELF exists to remove.
		local recv = nil
		local prefix = node.prefix
		if prefix.type == "ident" then
			recv = context.resolveLocal(ctx, prefix.value)
			if recv and (ctx.capturedRegs and ctx.capturedRegs[recv]) then recv = nil end
		end
		if recv and recv >= base then recv = nil end
		if not recv then
			recv = allocReg(ctx)
			compileExpr(ctx, node.prefix, recv)
		end
		emitCallOn(ctx, node, base, recv, nres)
	else
		compileExpr(ctx, node.prefix, base)
		emitCallOn(ctx, node, base, nil, nres)
	end
end

local function compileCall(ctx, node, dst, nres)
	local save = ctx.regCount
	-- A call clobbers everything from its base upward, so it can only run in
	-- place when dst is the top of the register stack.
	if nres == 1 and dst < save - 1 then
		local base = allocReg(ctx)
		compileCallAt(ctx, node, base, 1)
		ctx.chunk:move(dst, base)
	else
		compileCallAt(ctx, node, dst, nres)
	end
	ctx.regCount = save
end

return {
	compileInto = compileInto,
	emitCallOn = emitCallOn,
	compileCall = compileCall,
	setup = function(deps)
		compileExpr = deps.compileExpr
	end,
}
