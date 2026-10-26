-- Expressions: constants, names, unary/binary operators, table constructors,
-- control-flow expressions and calls.  `compileChunk` is injected by init.lua
-- because a function literal recurses back into the chunk compiler; `call.lua`
-- injects its own `compileExpr` in the other direction.
---
---@module "lj.compiler.expr"

local context = require("lj.compiler.context")
local constants = require("lj.compiler.constants")
local call = require("lj.compiler.call")

local ENV_REG = context.ENV_REG
local MULTI = context.MULTI
local allocReg = context.allocReg
local allocRegs = context.allocRegs
local markReg = context.markReg
local scratchReg = context.scratchReg
local resolveLocal = context.resolveLocal
local resolveName = context.resolveName
local newLabel = context.newLabel
local jumpTo = context.jumpTo
local jumpIfFalseTo = context.jumpIfFalseTo
local defineLabel = context.defineLabel

local BINOPS = constants.BINOPS
local NO_CONST = constants.NO_CONST
local constOf = constants.constOf
local constIdx = constants.constIdx
local constantIndex = constants.constantIndex
local compareConstantIndex = constants.compareConstantIndex
local getField = constants.getField
local setField = constants.setField
local isConstKey = constants.isConstKey
local isMultiValue = constants.isMultiValue

local compileCall = call.compileCall
local emitCallOn = call.emitCallOn

local compileExpr
local compileChunk

--- If `node` is a name bound to an uncaptured local, return its register.
--- Uncaptured locals cannot be written through a closure or a metamethod, so
--- the register can be read in place.
---@return number?
local function plainLocalReg(ctx, node)
	if node.type ~= "ident" then return nil end
	local reg = resolveLocal(ctx, node.value)
	if reg and not (ctx.capturedRegs and ctx.capturedRegs[reg]) then return reg end
	return nil
end

--- Evaluate `node` and return the register holding it.  A plain local is
--- already in one, and the instruction that consumes it runs next with no
--- operand evaluation in between that could change it.
---@return number
local function operandValue(ctx, node)
	local reg = plainLocalReg(ctx, node)
	if reg then return reg end
	reg = allocReg(ctx)
	compileExpr(ctx, node, reg)
	return reg
end

--- Like operandValue, but safe for an operand read after another expression has
--- been evaluated: a captured local can be rewritten by a call or a metamethod
--- in the meantime, so it is copied to a scratch register.
---@return number
local function operandReg(ctx, node)
	if node.type == "ident" then
		local reg = resolveLocal(ctx, node.value)
		if reg then return reg end
	end
	local reg = allocReg(ctx)
	compileExpr(ctx, node, reg)
	return reg
end

local function compileIdent(ctx, node, dst)
	local name = node.value
	local reg, upvalueIndex = resolveName(ctx, name)
	if reg then
		if dst ~= reg then ctx.chunk:move(dst, reg) end
	elseif upvalueIndex then
		ctx.chunk:getUpval(dst, upvalueIndex)
	else
		getField(ctx, dst, ENV_REG, name)
	end
end

--- Expression types that write dst exactly once, after every operand has been
--- read.  Only these may compile straight into a live local's register:
--- control-flow expressions write dst on their short-circuit paths, a table
--- constructor reads dst while filling it, and a call may run in place at dst.
local DIRECT = {
	number = true, string = true, bool = true,
	vararg = true, ident = true, func = true,
	["not"] = true, unm = true, len = true, bnot = true,
	dot = true, index = true,
}
for opType in pairs(BINOPS) do DIRECT[opType] = true end

local function emitBinop(ctx, dst, aReg, bReg, binop)
	if binop.flip then aReg, bReg = bReg, aReg end
	ctx.chunk[binop.fn](ctx.chunk, dst, aReg, bReg)
	if binop.invert then ctx.chunk:logicalNot(dst, dst) end
end

--- Escape hatch for the compare-constant opcodes (see OPTIMIZATION_PLAN.md
--- B2): LJ_NOCMPK=1 compiles every comparison back to LOADK + EQ/LT/LE, so the
--- interpreter and JIT can be A/B measured with identical source.
local cmpK = not os.getenv("LJ_NOCMPK")

local function compileBinaryOp(ctx, node, dst, binop)
	local save = ctx.regCount

	if binop.cmp then
		-- R[a] = R[b] <cmp> K[c].  The opcodes hold the constant on the right,
		-- and a flipped comparison (`x > 3` is `3 < x`) would need it on the
		-- left, so those keep the register form.
		if cmpK and not binop.flip then
			local index = compareConstantIndex(ctx, node.rhs)
			if index then
				local leftReg = plainLocalReg(ctx, node.lhs)
				if not leftReg then
					leftReg = scratchReg(ctx, dst)
					compileExpr(ctx, node.lhs, leftReg)
				end
				ctx.chunk[binop.kfn](ctx.chunk, dst, leftReg, index)
				if binop.invert then ctx.chunk:logicalNot(dst, dst) end
				ctx.regCount = save
				return
			end
		end
	elseif binop.kfn then
		-- A constant operand goes in the instruction instead of LOADK + <op>,
		-- so a hot loop never re-loads it.  Non-commutative ops only take the
		-- constant on the right; + and * also take it on the left, which means
		-- evaluating the other operand first.
		if binop.commutative then
			local index = constantIndex(ctx, node.lhs)
			if index then
				local rightReg = operandValue(ctx, node.rhs)
				ctx.chunk[binop.kfn](ctx.chunk, dst, rightReg, index)
				ctx.regCount = save
				return
			end
		end
		local index = constantIndex(ctx, node.rhs)
		if index then
			local leftReg = plainLocalReg(ctx, node.lhs)
			if not leftReg then
				leftReg = scratchReg(ctx, dst)
				compileExpr(ctx, node.lhs, leftReg)
			end
			ctx.chunk[binop.kfn](ctx.chunk, dst, leftReg, index)
			ctx.regCount = save
			return
		end
	end

	local aReg = plainLocalReg(ctx, node.lhs)
	if not aReg then
		-- The result register may alias a live local, so operands go to a
		-- scratch register unless dst is a temporary owned by the caller.
		aReg = scratchReg(ctx, dst)
		compileExpr(ctx, node.lhs, aReg)
	end
	local bReg = plainLocalReg(ctx, node.rhs)
	if not bReg then
		bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
	end
	emitBinop(ctx, dst, aReg, bReg, binop)
	ctx.regCount = save
end

--- Single-operand expression type -> Proto method.
local UNOPS = {
	["not"] = "logicalNot", unm = "unm", len = "length", bnot = "bnot",
}

local function compileUnaryOp(ctx, node, dst, method)
	local save = ctx.regCount
	-- One instruction reads the operand and writes dst, so a local operand can
	-- stay where it is; only a computed one needs a register.
	local src = plainLocalReg(ctx, node.rhs)
	if not src then
		src = scratchReg(ctx, dst)
		compileExpr(ctx, node.rhs, src)
	end
	ctx.chunk[method](ctx.chunk, dst, src)
	ctx.regCount = save
end

--- The leading run of positional fields whose count the compiler knows, which
--- SETLISTK writes in one instruction.
---@return number count
local function positionalPrefix(fields)
	local fieldCount = #fields
	local prefix = 0
	while prefix < fieldCount do
		local field = fields[prefix + 1]
		if field.name or field.key then break end
		if prefix + 1 == fieldCount and isMultiValue(field.value) then break end
		prefix = prefix + 1
	end
	return prefix
end

local function compileTable(ctx, node, dst)
	local save = ctx.regCount
	local tReg = scratchReg(ctx, dst)
	local fields = node.fields
	local lastField = fields[#fields]

	-- Size the table for what the literal holds: positional fields in the array
	-- part, named and keyed ones in the hash.
	local arrayHint, hashHint = 0, 0
	for _, field in ipairs(fields) do
		if field.name or field.key then hashHint = hashHint + 1 else arrayHint = arrayHint + 1 end
	end
	ctx.chunk:newTableSized(tReg, arrayHint, hashHint)

	local prefix = positionalPrefix(fields)
	if prefix >= 1 then
		local valueBase = allocRegs(ctx, prefix)
		for i = 1, prefix do
			compileExpr(ctx, fields[i].value, valueBase + i - 1)
		end
		ctx.chunk:setListK(tReg, valueBase, prefix)
		ctx.regCount = valueBase
	end

	local arrayIndex = 1 + prefix
	for i, field in ipairs(fields) do
		if i > prefix then
			local mark = ctx.regCount
			if field == lastField and not field.name and not field.key and isMultiValue(field.value) then
				-- A trailing call or `...` contributes all of its values.
				local indexReg = allocReg(ctx)
				ctx.chunk:loadConstant(indexReg, constIdx(ctx, arrayIndex))
				local valueBase = allocReg(ctx)
				compileExpr(ctx, field.value, valueBase, MULTI)
				ctx.chunk:setList(tReg, valueBase, indexReg)
			elseif field.name then
				setField(ctx, tReg, field.name, operandValue(ctx, field.value))
			else
				local keyReg = allocReg(ctx)
				if field.key then
					compileExpr(ctx, field.key, keyReg)
				else
					ctx.chunk:loadConstant(keyReg, constIdx(ctx, arrayIndex))
					arrayIndex = arrayIndex + 1
				end
				local valueReg = allocReg(ctx)
				compileExpr(ctx, field.value, valueReg)
				ctx.chunk:setTable(tReg, keyReg, valueReg)
			end
			ctx.regCount = mark
		end
	end
	if tReg ~= dst then ctx.chunk:move(dst, tReg) end
	ctx.regCount = save
end

--- R[dst] = (R[src] == nil), using one scratch register.
local function emitIsNil(ctx, dst, src)
	ctx.chunk:loadNil(dst)
	ctx.chunk:equals(dst, src, dst)
end

compileExpr = function(ctx, node, dst, nresults)
	nresults = nresults or 1
	local nodeType = node.type

	-- A compile-time constant compiles straight to a LOADK or loadNil, skipping
	-- the operations that would produce it.
	if nresults == 1 then
		local value = constOf(ctx, node)
		if value ~= NO_CONST then
			if value == nil then ctx.chunk:loadNil(dst)
			else ctx.chunk:loadConstant(dst, constIdx(ctx, value)) end
			return
		end
	end

	if nodeType == "number" or nodeType == "string" or nodeType == "bool" then
		ctx.chunk:loadConstant(dst, constIdx(ctx, node.value))
	elseif nodeType == "nil" then
		ctx.chunk:loadNil(dst)
	elseif nodeType == "vararg" then
		ctx.chunk:vararg(dst, nresults)
	elseif nodeType == "ident" then
		compileIdent(ctx, node, dst)
	elseif BINOPS[nodeType] then
		compileBinaryOp(ctx, node, dst, BINOPS[nodeType])
	elseif UNOPS[nodeType] then
		compileUnaryOp(ctx, node, dst, UNOPS[nodeType])
	elseif nodeType == "?:" then
		local labelElse = newLabel(ctx, "tern_else")
		local labelEnd = newLabel(ctx, "tern_end")
		compileExpr(ctx, node.cond, dst)
		jumpIfFalseTo(ctx, dst, labelElse)
		compileExpr(ctx, node.consequent, dst)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelElse)
		compileExpr(ctx, node.alternate, dst)
		defineLabel(ctx, labelEnd)
	elseif nodeType == "??" then
		local save = ctx.regCount
		local labelEnd = newLabel(ctx, "coalesce_end")
		compileExpr(ctx, node.lhs, dst)
		local condReg = allocReg(ctx)
		emitIsNil(ctx, condReg, dst)
		jumpIfFalseTo(ctx, condReg, labelEnd)
		compileExpr(ctx, node.rhs, dst)
		defineLabel(ctx, labelEnd)
		ctx.regCount = save
	elseif nodeType == "safedot" or nodeType == "safeindex" or nodeType == "safecall" then
		local save = ctx.regCount
		local label = newLabel(ctx, "safe")
		local prefixReg = allocReg(ctx)
		compileExpr(ctx, node.prefix, prefixReg)
		local condReg = allocReg(ctx)
		emitIsNil(ctx, condReg, prefixReg)
		jumpIfFalseTo(ctx, condReg, label .. "_ok")
		ctx.regCount = condReg
		ctx.chunk:loadNil(dst)
		jumpTo(ctx, label .. "_end")
		defineLabel(ctx, label .. "_ok")
		if nodeType == "safedot" then
			getField(ctx, dst, prefixReg, node.field)
		elseif nodeType == "safeindex" then
			local keyReg = allocReg(ctx)
			compileExpr(ctx, node.key, keyReg)
			ctx.chunk:getTable(dst, prefixReg, keyReg)
			ctx.regCount = keyReg
		else
			-- The prefix is already evaluated; call it (or its method) directly.
			local base = allocReg(ctx)
			emitCallOn(ctx, node, base, prefixReg, nresults)
			if base ~= dst then ctx.chunk:move(dst, base) end
		end
		defineLabel(ctx, label .. "_end")
		ctx.regCount = save
	elseif nodeType == "and" then
		compileExpr(ctx, node.lhs, dst)
		local labelDone = newLabel(ctx, "and_done")
		jumpIfFalseTo(ctx, dst, labelDone)
		compileExpr(ctx, node.rhs, dst)
		defineLabel(ctx, labelDone)
	elseif nodeType == "or" then
		compileExpr(ctx, node.lhs, dst)
		local labelRhs = newLabel(ctx, "or_rhs")
		local labelEnd = newLabel(ctx, "or_end")
		jumpIfFalseTo(ctx, dst, labelRhs)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelRhs)
		compileExpr(ctx, node.rhs, dst)
		defineLabel(ctx, labelEnd)
	elseif nodeType == "table" then
		compileTable(ctx, node, dst)
	elseif nodeType == "dot" then
		local save = ctx.regCount
		local prefix = node.prefix
		local upvalueIndex
		if prefix.type == "ident" and not resolveLocal(ctx, prefix.value) then
			-- An upvalue prefix has no register operand, so the load can
			-- target dst itself: GETUPV dst,up; GETFIELD dst,dst,k is the
			-- same two instructions as before with one register less, and
			-- optimize.lua folds the pair into GETUPVFIELD.  dst is the
			-- expression's own destination and nothing reads it before the
			-- field load, so the intermediate table slot is unobservable.
			local _, up = resolveName(ctx, prefix.value)
			upvalueIndex = up
		end
		if upvalueIndex then
			ctx.chunk:getUpval(dst, upvalueIndex)
			getField(ctx, dst, dst, node.field)
		else
			getField(ctx, dst, operandReg(ctx, node.prefix), node.field)
		end
		ctx.regCount = save
	elseif nodeType == "index" then
		local save = ctx.regCount
		local tblReg = operandReg(ctx, node.prefix)
		if isConstKey(node.key) then
			getField(ctx, dst, tblReg, node.key.value)
		else
			ctx.chunk:getTable(dst, tblReg, operandReg(ctx, node.key))
		end
		ctx.regCount = save
	elseif nodeType == "call" then
		compileCall(ctx, node, dst, nresults)
	elseif nodeType == "func" then
		local subChunk = compileChunk(node.body, node.params, node.vararg, ctx, node.varargName)
		local index = #ctx.chunk.constants + 1
		ctx.chunk.constants[index] = subChunk
		ctx.chunk:closure(dst, index)
	else
		error("codegen: unsupported expression type: " .. tostring(nodeType))
	end
end

--- Evaluate an expression list into `want` consecutive registers at `base`.
--- A trailing call or `...` expands to fill whatever slots are left over.
local function compileExprList(ctx, exprs, base, want)
	local exprCount = #exprs
	ctx.regCount = math.max(ctx.regCount, base + want)
	markReg(ctx)
	for i, expr in ipairs(exprs) do
		if i > want then
			-- Surplus expression: evaluate for its side effects only.
			local tmp = allocReg(ctx)
			compileExpr(ctx, expr, tmp)
			ctx.regCount = tmp
		else
			local nres = 1
			if i == exprCount and want > exprCount and isMultiValue(expr) then
				nres = want - exprCount + 1
			end
			compileExpr(ctx, expr, base + i - 1, nres)
			if nres > 1 then return end
		end
	end
	for i = exprCount + 1, want do
		ctx.chunk:loadNil(base + i - 1)
	end
end

return {
	DIRECT = DIRECT,
	emitBinop = emitBinop,
	compileExpr = compileExpr,
	compileExprList = compileExprList,
	plainLocalReg = plainLocalReg,
	operandValue = operandValue,
	operandReg = operandReg,
	setup = function(deps)
		compileChunk = deps.compileChunk
	end,
}
