-- Statements: blocks, locals, assignments, returns, conditionals, and the
-- dispatch over every statement node type.  Loop bodies live in loop.lua and
-- are reached through it; loop.lua calls compileStmt back, so that direction is
-- injected by init.lua.
---
---@module "lj.compiler.stmt"

local span = require("lj.compiler.span")
local context = require("lj.compiler.context")
local constants = require("lj.compiler.constants")
local expr = require("lj.compiler.expr")
local call = require("lj.compiler.call")
local loop = require("lj.compiler.loop")

local ENV_REG = context.ENV_REG
local MULTI = context.MULTI
local allocReg = context.allocReg
local allocRegs = context.allocRegs
local resolveLocal = context.resolveLocal
local resolveName = context.resolveName
local enterScope = context.enterScope
local exitScope = context.exitScope
local enterLabelBlock = context.enterLabelBlock
local leaveLabelBlock = context.leaveLabelBlock
local closeFrom = context.closeFrom
local bindLocals = context.bindLocals
local enterLoop = context.enterLoop
local leaveLoop = context.leaveLoop
local checkNoConstShadow = context.checkNoConstShadow
local newLabel = context.newLabel
local jumpTo = context.jumpTo
local jumpIfFalseTo = context.jumpIfFalseTo
local defineLabel = context.defineLabel

local BINOPS = constants.BINOPS
local NO_CONST = constants.NO_CONST
local constOf = constants.constOf
local isMultiValue = constants.isMultiValue
local setField = constants.setField
local isConstKey = constants.isConstKey

local DIRECT = expr.DIRECT
local emitBinop = expr.emitBinop
local compileExpr = expr.compileExpr
local compileExprList = expr.compileExprList
local plainLocalReg = expr.plainLocalReg
local operandValue = expr.operandValue
local operandReg = expr.operandReg

local compileInto = call.compileInto

local compileStmt

local function compileStmts(ctx, block)
	for _, stmt in ipairs(block.body) do
		local save = math.max(ctx.regCount, ctx.liveTop)
		if stmt.span then
			-- Shared with span.resolve: one cached table per source string.
			ctx.chunk:mark(span.lineCol(stmt.span[1], ctx.src))
		end
		compileStmt(ctx, stmt)
		-- Statement temporaries die with the statement; declared locals do not.
		ctx.regCount = math.max(ctx.liveTop, math.min(save, ctx.regCount))
	end
end

local function compileBlock(ctx, block)
	enterScope(ctx)
	enterLabelBlock(ctx)
	compileStmts(ctx, block)
	leaveLabelBlock(ctx)
	exitScope(ctx)
end

---@return string[] names
local function localNames(vars)
	local names = {}
	for i, var in ipairs(vars) do
		names[i] = var.value
	end
	return names
end

local function compileLocal(ctx, stmt)
	local names = localNames(stmt.vars)
	checkNoConstShadow(ctx, names)

	local nameCount = #names
	local base = allocRegs(ctx, nameCount)
	-- `local function f` binds the name first so the body can recurse.
	if stmt.recursive then bindLocals(ctx, names, base) end

	if #stmt.exprs > 0 then
		compileExprList(ctx, stmt.exprs, base, nameCount)
	else
		for i = 1, nameCount do ctx.chunk:loadNil(base + i - 1) end
	end

	if not stmt.recursive then bindLocals(ctx, names, base) end
	if stmt.isConst then
		for i, name in ipairs(names) do
			ctx.constLocals[name] = true
			-- A const with a constant initializer folds to the value on every
			-- read (see constOf), needing no register load.
			if stmt.exprs and stmt.exprs[i] then
				local value = constOf(ctx, stmt.exprs[i])
				if value ~= NO_CONST and value ~= nil then ctx.constVals[name] = value end
			end
		end
	end
end

--- Store R[valReg] into the assignment target `target`.
local function compileStore(ctx, target, valReg)
	local targetType = target.type
	if targetType == "ident" then
		if ctx.constLocals[target.value] or ctx.loopConsts[target.value] then
			error("cannot assign to const variable '" .. target.value .. "'")
		end
		local reg, upvalueIndex = resolveName(ctx, target.value)
		if reg then
			ctx.chunk:move(reg, valReg)
		elseif upvalueIndex then
			ctx.chunk:setUpval(upvalueIndex, valReg)
		else
			setField(ctx, ENV_REG, target.value, valReg)
		end
	elseif targetType == "dot" then
		local save = ctx.regCount
		setField(ctx, operandReg(ctx, target.prefix), target.field, valReg)
		ctx.regCount = save
	elseif targetType == "index" then
		local save = ctx.regCount
		local tblReg = operandReg(ctx, target.prefix)
		if isConstKey(target.key) then
			setField(ctx, tblReg, target.key.value, valReg)
		else
			ctx.chunk:setTable(tblReg, operandReg(ctx, target.key), valReg)
		end
		ctx.regCount = save
	else
		error("codegen: cannot assign to " .. tostring(targetType))
	end
end

local function compileAssign(ctx, stmt)
	local save = ctx.regCount

	if stmt.compound then
		local binop = BINOPS[stmt.compound]
		if not binop then error("codegen: unsupported compound operator " .. stmt.compound) end
		local rhsReg = allocReg(ctx)
		compileExpr(ctx, stmt.exprs[1], rhsReg)
		for _, target in ipairs(stmt.vars) do
			if target.type == "ident"
			   and (ctx.constLocals[target.value] or ctx.loopConsts[target.value]) then
				error("cannot assign to const variable '" .. target.value .. "'")
			end
			local reg = target.type == "ident" and resolveLocal(ctx, target.value)
			if reg then
				emitBinop(ctx, reg, reg, rhsReg, binop)
			else
				-- Upvalues, globals and fields have to be read, combined and
				-- written back; the target expression is evaluated twice.
				local currentReg = allocReg(ctx)
				compileExpr(ctx, target, currentReg)
				emitBinop(ctx, currentReg, currentReg, rhsReg, binop)
				compileStore(ctx, target, currentReg)
				ctx.regCount = currentReg
			end
		end
		ctx.regCount = save
		return
	end

	local varCount = #stmt.vars
	if varCount == 1 and #stmt.exprs == 1 and DIRECT[stmt.exprs[1].type] then
		local target = stmt.vars[1]
		if target.type == "ident" and ctx.constLocals[target.value] then
			error("cannot assign to const variable '" .. target.value .. "'")
		end
		-- A single store into an uncaptured local compiles straight into the
		-- local's register: nothing else can observe the intermediate states.
		local reg = target.type == "ident" and plainLocalReg(ctx, target)
		if reg then
			compileExpr(ctx, stmt.exprs[1], reg, 1)
			ctx.regCount = save
			return
		end
	end
	-- Evaluate the whole RHS before storing, so `a, b = b, a` swaps.
	local base = allocRegs(ctx, varCount)
	compileExprList(ctx, stmt.exprs, base, varCount)
	for i, target in ipairs(stmt.vars) do
		compileStore(ctx, target, base + i - 1)
	end
	ctx.regCount = save
end

--- True when the block's last statement is a return, so control never falls out
--- of the bottom of the block.
local function bodyReturns(block)
	local body = block.body
	return #body > 0 and body[#body].type == "return"
end

--- Compile a condition into a register, releasing the scratch it used.
---@return number
local function compileCondition(ctx, cond)
	local save = ctx.regCount
	local condReg = operandValue(ctx, cond)
	ctx.regCount = save
	return condReg
end

local function compileReturn(ctx, stmt)
	local exprCount = #stmt.exprs
	if exprCount == 0 then
		ctx.chunk:ret(0, 0)
		return
	end
	local save = ctx.regCount
	local base = allocRegs(ctx, exprCount)
	local count = exprCount
	for i, exprNode in ipairs(stmt.exprs) do
		local reg = base + i - 1
		if i == exprCount and isMultiValue(exprNode) then
			compileInto(ctx, exprNode, reg, MULTI)
			count = MULTI
		else
			compileInto(ctx, exprNode, reg, 1)
		end
	end
	ctx.chunk:ret(base, count)
	ctx.regCount = save
end

compileStmt = function(ctx, stmt)
	local stmtType = stmt.type

	if stmtType == "block" then
		compileBlock(ctx, stmt)
	elseif stmtType == "local" then
		compileLocal(ctx, stmt)
	elseif stmtType == "assign" then
		compileAssign(ctx, stmt)
	elseif stmtType == "if" then
		local labelEnd = newLabel(ctx, "if_end")
		local labelNext = newLabel(ctx, "if_next")

		jumpIfFalseTo(ctx, compileCondition(ctx, stmt.cond), labelNext)
		compileStmt(ctx, stmt.body)
		-- A branch whose last statement is a return never falls through, so the
		-- jump over the remaining branches is dead.
		if not bodyReturns(stmt.body) then jumpTo(ctx, labelEnd) end

		for _, branch in ipairs(stmt.elseifs) do
			defineLabel(ctx, labelNext)
			labelNext = newLabel(ctx, "if_next")
			if branch.cond then
				jumpIfFalseTo(ctx, compileCondition(ctx, branch.cond), labelNext)
			end
			compileStmt(ctx, branch.body)
			if branch.cond and not bodyReturns(branch.body) then
				jumpTo(ctx, labelEnd)
			end
		end
		defineLabel(ctx, labelNext)
		defineLabel(ctx, labelEnd)
	elseif stmtType == "while" then
		local labelStart = newLabel(ctx, "while_start")
		local labelEnd = newLabel(ctx, "while_end")

		enterLoop(ctx, labelStart, labelEnd)
		defineLabel(ctx, labelStart)
		jumpIfFalseTo(ctx, compileCondition(ctx, stmt.cond), labelEnd)
		compileStmt(ctx, stmt.body)
		jumpTo(ctx, labelStart)
		defineLabel(ctx, labelEnd)
		leaveLoop(ctx)
	elseif stmtType == "repeat" then
		local labelStart = newLabel(ctx, "repeat_start")
		local labelCont = newLabel(ctx, "repeat_cont")
		local labelEnd = newLabel(ctx, "repeat_end")

		-- The until-condition is part of the body's scope, so the block stays
		-- open until the condition has been emitted.
		enterScope(ctx)
		enterLabelBlock(ctx)
		local base = ctx.regCount
		enterLoop(ctx, labelCont, labelEnd)
		defineLabel(ctx, labelStart)
		compileStmts(ctx, stmt.body)
		defineLabel(ctx, labelCont)
		local condReg = compileCondition(ctx, stmt.cond)
		closeFrom(ctx, base)
		jumpIfFalseTo(ctx, condReg, labelStart)
		defineLabel(ctx, labelEnd)
		leaveLoop(ctx)
		leaveLabelBlock(ctx)
		exitScope(ctx)
	elseif stmtType == "return" then
		compileReturn(ctx, stmt)
	elseif stmtType == "break" or stmtType == "continue" then
		local current = ctx.loopStack[#ctx.loopStack]
		if not current then error("codegen: '" .. stmtType .. "' outside of a loop") end
		closeFrom(ctx, current.base)
		jumpTo(ctx, stmtType == "break" and current.end_ or current.cont)
	elseif stmtType == "goto" then
		jumpTo(ctx, stmt.label)
	elseif stmtType == "label" then
		defineLabel(ctx, stmt.label)
	elseif stmtType == "ifor" then
		loop.compileNumericFor(ctx, stmt)
	elseif stmtType == "tfor" then
		loop.compileGenericFor(ctx, stmt)
	elseif stmtType == "call" or stmtType == "safecall" then
		local save = ctx.regCount
		compileExpr(ctx, stmt, allocReg(ctx), 0)
		ctx.regCount = save
	end
end

return {
	compileBlock = compileBlock,
	compileStmt = compileStmt,
}
