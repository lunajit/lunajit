-- Statements and control flow: blocks, locals, assignments, returns, if,
-- while, repeat, break/continue, goto/labels, numeric and generic `for`, and
-- expression statements.  Loops emit their headers with the layout the
-- interpreter's hot-count points expect: LOOP for while/repeat, FORI/FORL for
-- numeric for, and ISNEXT/ITERC/ITERL for generic for.
---
---@module "lj.compiler.stmt"

local span = require("lj.compiler.span")
local constants = require("lj.compiler.constants")
local expr = require("lj.compiler.expr")

local BINOPS = constants.BINOPS
local constOf = constants.constOf
local NO_CONST = constants.NO_CONST
local isMultiValue = constants.isMultiValue

local MULTI = expr.MULTI

-- Captured from the table the standard library stashes before user code runs:
-- user code may shadow math.floor while the compiler is compiling at run time.
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor = rawmath.floor

local function bodyReturns(block)
	local body = block.body
	return #body > 0 and body[#body].type == "return"
end

--- The value of a constant string or number key, or nil.
local function constKey(f, node)
	local value = constOf(f, node)
	if value ~= NO_CONST and (type(value) == "string" or type(value) == "number") then
		return value
	end
	return nil
end

local compileStmt, compileStmts

--- Marks every instruction emitted for `stmt` with its source position.
local function mark(f, stmt)
	if stmt.span then
		local line, col = span.lineCol(stmt.span[1], f.src)
		f.p:mark(line, col)
	end
end

compileStmts = function(f, block)
	for _, stmt in ipairs(block.body) do
		mark(f, stmt)
		compileStmt(f, stmt)
		-- Statement temporaries die here; declared locals live above them.
		f.reg = f.liveTop
	end
end

local function compileBlock(f, block)
	f:enterScope()
	f:enterLabelBlock()
	compileStmts(f, block)
	f:leaveLabelBlock()
	f:exitScope()
end

-- ============================================================================
-- Locals and assignment
-- ============================================================================

local function localNames(vars)
	local names = {}
	for i, var in ipairs(vars) do names[i] = var.value end
	return names
end

local function compileLocal(f, stmt)
	local names = localNames(stmt.vars)
	f:checkNoConstShadow(names)
	local count = #names
	local base = f:allocN(count)
	if stmt.recursive then f:bindLocals(names, base, stmt.isConst) end
	if #stmt.exprs > 0 then
		expr.compileExprList(f, stmt.exprs, base, count)
	else
		f.p:emit("KNIL", base, 0, base + count - 1)
	end
	if not stmt.recursive then f:bindLocals(names, base, stmt.isConst) end
	if stmt.isConst then
		for i, name in ipairs(names) do
			local init = stmt.exprs[i]
			if init then
				local value = constOf(f, init)
				if value ~= NO_CONST and value ~= nil then f.cv[name] = value end
			end
		end
	end
end

--- Stores R[valReg] into the assignment target `target`.
local function compileStore(f, target, valReg)
	local targetType = target.type
	if targetType == "ident" then
		local name = target.value
		local localVar = f:localOf(name)
		if localVar then
			if localVar.const or localVar.loop then
				error("cannot assign to const variable '" .. name .. "'", 0)
			end
			if localVar.reg ~= valReg then f.p:emit("MOV", localVar.reg, 0, valReg) end
			return
		end
		local upvalue = f:resolveUpvalue(name)
		if upvalue then
			f.p:emit("USET", valReg, 0, upvalue)
		else
			f.p:emit("GSET", valReg, 0, f.p:addConst(name))
		end
	elseif targetType == "dot" then
		local save = f.reg
		local treg = expr.toTemp(f, expr.compileExpr(f, target.prefix))
		local kid = f.p:addConst(target.field)
		if kid <= 255 then
			f.p:emit("TSETS", valReg, treg, kid)
		else
			local keyReg = f:alloc()
			f.p:emit("KGET", keyReg, 0, kid)
			f.p:emit("TSETV", valReg, treg, keyReg)
		end
		f.reg = save
	elseif targetType == "index" then
		local save = f.reg
		local treg = expr.toTemp(f, expr.compileExpr(f, target.prefix))
		local key = constKey(f, target.key)
		if key ~= nil then
			local kid = f.p:addConst(key)
			if type(key) == "string" then
				if kid <= 255 then
					f.p:emit("TSETS", valReg, treg, kid)
				else
					local keyReg = f:alloc()
					f.p:emit("KGET", keyReg, 0, kid)
					f.p:emit("TSETV", valReg, treg, keyReg)
				end
			elseif key == floor(key) and key >= 0 and key <= 255 and not (key == 0 and 1 / key < 0) then
				f.p:emit("TSETI", valReg, treg, key)
			else
				local keyReg = f:alloc()
				f.p:emit("KGET", keyReg, 0, kid)
				f.p:emit("TSETV", valReg, treg, keyReg)
			end
		else
			local keyReg = expr.toTemp(f, expr.compileExpr(f, target.key))
			f.p:emit("TSETV", valReg, treg, keyReg)
		end
		f.reg = save
	else
		error("codegen: cannot assign to " .. tostring(targetType), 0)
	end
end

--- Rejects a write to a const local or a loop variable.
local function checkWritable(f, target)
	if target.type ~= "ident" then return end
	local localVar = f:localOf(target.value)
	if localVar and (localVar.const or localVar.loop) then
		error("cannot assign to const variable '" .. target.value .. "'", 0)
	end
end

--- Expression types that may write an existing local's register directly: they
--- read every operand before writing the destination.  `and`/`or`/`?:`/`??`
--- and the safe-navigation forms write the destination on one path and read it
--- on another, so they need a temporary when the target is that local.
local function directTarget(node)
	local nodeType = node.type
	return nodeType ~= "and" and nodeType ~= "or" and nodeType ~= "?:"
		and nodeType ~= "??" and nodeType ~= "safedot"
		and nodeType ~= "safeindex" and nodeType ~= "safecall"
end

local function compileAssign(f, stmt)
	local save = f.reg

	if stmt.compound then
		local binop = BINOPS[stmt.compound]
		if not binop then error("codegen: unsupported compound operator " .. stmt.compound, 0) end
		for _, target in ipairs(stmt.vars) do checkWritable(f, target) end
		local rhsReg, rhsK
		local rhsValue = constOf(f, stmt.exprs[1])
		if type(rhsValue) == "number" and binop.vk then
			local kid = f.p:addConst(rhsValue)
			if kid <= 255 then rhsK = kid end
		end
		if not rhsK then
			rhsReg = f:alloc()
			expr.compileInto(f, stmt.exprs[1], rhsReg, 1)
		end
		local function combine(dst, leftReg)
			if binop.concat then
				expr.concatRegs(f, dst, leftReg, rhsReg)
			elseif rhsK then
				f.p:emit(binop.vk, dst, leftReg, rhsK)
			else
				f.p:emit(binop.vv, dst, leftReg, rhsReg)
			end
		end
		for _, target in ipairs(stmt.vars) do
			local localVar = target.type == "ident" and f:localOf(target.value)
			if localVar then
				combine(localVar.reg, localVar.reg)
			else
				local cur = f:alloc()
				expr.toReg(f, expr.compileExpr(f, target), cur)
				combine(cur, cur)
				compileStore(f, target, cur)
			end
		end
		f.reg = save
		return
	end

	local varCount = #stmt.vars
	if varCount == 1 and #stmt.exprs == 1 and stmt.vars[1].type == "ident" then
		local target = stmt.vars[1]
		checkWritable(f, target)
		local localVar = f:localOf(target.value)
		if localVar and directTarget(stmt.exprs[1]) then
			expr.compileInto(f, stmt.exprs[1], localVar.reg, 1)
			f.reg = save
			return
		end
	end

	local base = f:allocN(varCount)
	expr.compileExprList(f, stmt.exprs, base, varCount)
	for i, target in ipairs(stmt.vars) do
		checkWritable(f, target)
		compileStore(f, target, base + i - 1)
	end
	f.reg = save
end

-- ============================================================================
-- Conditionals
-- ============================================================================

local function compileIf(f, stmt)
	local endLabel = f:newLabel("if_end")
	local branches = { { cond = stmt.cond, body = stmt.body } }
	for _, branch in ipairs(stmt.elseifs) do branches[#branches + 1] = branch end
	for i, branch in ipairs(branches) do
		local last = i == #branches
		if branch.cond then
			-- A comparison branches "true" by entering its JMP and falls
			-- through on false, so false jumps go to the next branch.
			local nextLabel = last and endLabel or f:newLabel("if_next")
			local falseJumps = expr.condJumps(f, expr.compileExpr(f, branch.cond), false)
			f:jumpListTo(falseJumps, nextLabel)
			compileStmt(f, branch.body)
			if not last and not bodyReturns(branch.body) then f:jumpTo(endLabel) end
			if not last then f:defineLabel(nextLabel) end
		else
			compileStmt(f, branch.body)
		end
	end
	f:defineLabel(endLabel)
end

-- ============================================================================
-- Loops
-- ============================================================================

local function compileWhile(f, stmt)
	local startLabel = f:newLabel("while_start")
	local endLabel = f:newLabel("while_end")
	f:enterLoop(startLabel, endLabel, f.reg)
	f:defineLabel(startLabel)
	local loop = f.p:emit("LOOP", 0, 0, 0)
	local falseJumps = expr.condJumps(f, expr.compileExpr(f, stmt.cond), false)
	f:jumpListTo(falseJumps, endLabel)
	compileStmt(f, stmt.body)
	f:jumpTo(startLabel)
	f:defineLabel(endLabel)
	f.p:patchJump(loop, f.labels[endLabel])
	f.p:patchA(loop, f.maxreg > 0 and f.maxreg - 1 or 0)
	f:leaveLoop()
end

local function compileRepeat(f, stmt)
	f:enterScope()
	f:enterLabelBlock()
	local base = f.reg
	local startLabel = f:newLabel("repeat_start")
	local contLabel = f:newLabel("repeat_cont")
	local endLabel = f:newLabel("repeat_end")
	f:enterLoop(contLabel, endLabel, base)
	f:defineLabel(startLabel)
	local loop = f.p:emit("LOOP", 0, 0, 0)
	compileStmts(f, stmt.body)
	f:defineLabel(contLabel)
	local condition = expr.compileExpr(f, stmt.cond)
	local falseJumps
	if f:hasCapturedFrom(base) then
		-- The until-condition belongs to the body's scope, so it reads the
		-- locals before they are closed for the next iteration.
		local reg = f:alloc()
		expr.toReg(f, condition, reg)
		f:closeFrom(base)
		f.p:emit("ISF", 0, 0, reg)
		falseJumps = { f.p:emit("JMP", 0, 0, 0) }
	else
		falseJumps = expr.condJumps(f, condition, false)
	end
	f:jumpListTo(falseJumps, startLabel)
	f:defineLabel(endLabel)
	f.p:patchJump(loop, f.labels[endLabel])
	f.p:patchA(loop, f.maxreg > 0 and f.maxreg - 1 or 0)
	f:leaveLoop()
	f:leaveLabelBlock()
	f:exitScope()
end

local function compileNumericFor(f, stmt)
	local name = stmt.idents[1]
	f:checkNoConstShadow({ name })
	f:enterScope()
	local startReg = f:allocN(4)
	expr.compileInto(f, stmt.start, startReg, 1)
	expr.compileInto(f, stmt.finish, startReg + 1, 1)
	if stmt.step then
		expr.compileInto(f, stmt.step, startReg + 2, 1)
	else
		f.p:emit("KSHORT", startReg + 2, 0, 1)
	end
	f:bindLocals({ name }, startReg + 3, false)
	f.locals[name].loop = true
	f.liveTop = f.reg

	local bodyLabel = f:newLabel("for_body")
	local contLabel = f:newLabel("for_cont")
	local endLabel = f:newLabel("for_end")
	f:enterLoop(contLabel, endLabel, startReg + 3)
	local fori = f.p:emit("FORI", startReg, 0, 0)
	f:defineLabel(bodyLabel)
	local bodyStart = f.p.ncode + 1
	compileStmt(f, stmt.body)
	f:defineLabel(contLabel)
	f:closeFrom(startReg + 3)
	local forl = f.p:emit("FORL", startReg, 0, 0)
	f.p:patchJump(forl, bodyStart)
	f:defineLabel(endLabel)
	f.p:patchJump(fori, f.labels[endLabel])
	f:leaveLoop()
	f:exitScope()
end

local function compileGenericFor(f, stmt)
	local names = stmt.idents
	f:checkNoConstShadow(names)
	f:enterScope()
	local base = f:allocN(3)
	expr.compileExprList(f, stmt.exprs, base, 3)
	f:reserve(base + 3)
	local varBase = base + 3
	local varCount = #names
	f:reserve(varBase + math.max(varCount, 3))
	f:bindLocals(names, varBase, false)
	for _, name in ipairs(names) do f.locals[name].loop = true end
	f.liveTop = f.reg

	local contLabel = f:newLabel("tfor_cont")
	local endLabel = f:newLabel("tfor_end")
	f:enterLoop(contLabel, endLabel, varBase)
	-- ISNEXT rewrites the ITERC it targets into ITERN/ITERI.  The ITERC sits
	-- after the body, so the body runs only when the iterator returned a
	-- non-nil value; ITERL points back at the body.
	local isnext = f.p:emit("ISNEXT", varBase, 0, 0)
	local bodyStart = f.p.ncode + 1
	compileStmt(f, stmt.body)
	f:defineLabel(contLabel)
	f:closeFrom(varBase)
	local iterc = f.p:emit("ITERC", varBase, varCount + 1, 3)
	f.p:patchJump(isnext, iterc)
	local iterl = f.p:emit("ITERL", varBase, 0, 0)
	f.p:patchJump(iterl, bodyStart)
	f:defineLabel(endLabel)
	f:leaveLoop()
	f:exitScope()
end

-- ============================================================================
-- Return and statements
-- ============================================================================

local function compileReturn(f, stmt)
	local exprs = stmt.exprs
	local count = #exprs
	if count == 0 then
		f.p:emit("RET0", 0, 0, 0)
		return
	end
	if count == 1 and exprs[1].type == "call" and not exprs[1].paren then
		expr.compileTailCall(f, exprs[1])
		return
	end
	local base = f:allocN(count)
	local multi = isMultiValue(exprs[count])
	expr.compileExprList(f, exprs, base, count, true)
	if multi then
		f.p:emit("RET", base, 0, 0)
	elseif count == 1 then
		f.p:emit("RET1", base, 0, 0)
	else
		f.p:emit("RET", base, 0, count + 1)
	end
end

compileStmt = function(f, stmt)
	local stmtType = stmt.type
	if stmtType == "block" then
		compileBlock(f, stmt)
	elseif stmtType == "local" then
		compileLocal(f, stmt)
	elseif stmtType == "assign" then
		compileAssign(f, stmt)
	elseif stmtType == "if" then
		compileIf(f, stmt)
	elseif stmtType == "while" then
		compileWhile(f, stmt)
	elseif stmtType == "repeat" then
		compileRepeat(f, stmt)
	elseif stmtType == "ifor" then
		compileNumericFor(f, stmt)
	elseif stmtType == "tfor" then
		compileGenericFor(f, stmt)
	elseif stmtType == "return" then
		compileReturn(f, stmt)
	elseif stmtType == "break" or stmtType == "continue" then
		local loop = f:loop()
		if not loop then error("codegen: '" .. stmtType .. "' outside of a loop", 0) end
		-- Close the loop body's captured locals on every exit path; the
		-- interpreter treats UCLO on an empty list as a no-op.
		f.p:emit("UCLO", loop.base)
		f:jumpTo(stmtType == "break" and loop.break_ or loop.cont)
	elseif stmtType == "goto" then
		f:jumpTo(stmt.label)
	elseif stmtType == "label" then
		f:defineLabel(stmt.label)
	elseif stmtType == "call" or stmtType == "safecall" then
		local save = f.reg
		expr.compileInto(f, stmt, f:alloc(), 0)
		f.reg = save
	else
		error("codegen: unsupported statement type: " .. tostring(stmtType), 0)
	end
end

return {
	compileBlock = compileBlock,
	compileStmt = compileStmt,
	compileStmts = compileStmts,
}
