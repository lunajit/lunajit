local Chunk = require("lj.compiler.opcode")
local Op = Chunk.Op

-- Register 0 is reserved for the environment table (globals).
local ENV_REG = 0

---@class lj.Codegen.Context
---@field chunk lj.Chunk
---@field ci table
---@field constCount number
---@field locals table<string, number>
---@field regCount number
---@field labels table<string, number>
---@field patches table<string, {pos:number, kind:string, cond:number?}[]>
---@field scopeStack {regCount:number, decls:string[][], prev:table<string,number>}[]
---@field loopStack string[]

---@param chunk lj.Chunk
---@return lj.Codegen.Context
local function makeContext(chunk)
	return {
		chunk = chunk,
		ci = {},
		constCount = 0,
		locals = {},
		regCount = ENV_REG + 1,
		labels = {},
		patches = {},
		scopeStack = {},
		loopStack = {},
	}
end

---@param ctx lj.Codegen.Context
local function enterScope(ctx)
	ctx.scopeStack[#ctx.scopeStack + 1] = { regCount = ctx.regCount, decls = {}, prev = {} }
end

---@param ctx lj.Codegen.Context
local function exitScope(ctx)
	local frame = ctx.scopeStack[#ctx.scopeStack]
	ctx.scopeStack[#ctx.scopeStack] = nil
	-- Restore shadowed outer locals before clearing this scope's declarations.
	for name, prevReg in pairs(frame.prev) do
		ctx.locals[name] = prevReg
	end
	for _, names in ipairs(frame.decls) do
		for _, name in ipairs(names) do
			if not frame.prev[name] then
				ctx.locals[name] = nil
			end
		end
	end
	ctx.regCount = frame.regCount
end

---@param ctx lj.Codegen.Context
---@return number
local function allocReg(ctx)
	local reg = ctx.regCount
	ctx.regCount = ctx.regCount + 1
	return reg
end

---Allocate registers for local declarations. Records them for scope cleanup.
---@param ctx lj.Codegen.Context
---@param names string[]
---@return number[] registers
local function allocLocals(ctx, names)
	local regs = {}
	for _, name in ipairs(names) do
		local reg = allocReg(ctx)
		if #ctx.scopeStack > 0 then
			local frame = ctx.scopeStack[#ctx.scopeStack]
			local old = ctx.locals[name]
			if old and not frame.prev[name] then
				frame.prev[name] = old
			end
		end
		ctx.locals[name] = reg
		regs[#regs + 1] = reg
	end
	if #ctx.scopeStack > 0 then
		ctx.scopeStack[#ctx.scopeStack].decls[#ctx.scopeStack[#ctx.scopeStack].decls + 1] = names
	end
	return regs
end

---@param ctx lj.Codegen.Context
---@param name string
---@return number?
local function resolveLocal(ctx, name)
	return ctx.locals[name]
end

---@param ctx lj.Codegen.Context
---@return number
local function patchPos(ctx)
	return ctx.chunk.opCount
end

---@param ctx lj.Codegen.Context
---@param name string
local function defineLabel(ctx, name)
	ctx.labels[name] = patchPos(ctx) + 1
end

---@param ctx lj.Codegen.Context
---@param name string
local function jumpTo(ctx, name)
	ctx.chunk:jmp(0)
	local pos = patchPos(ctx)
	ctx.patches[name] = ctx.patches[name] or {}
	ctx.patches[name][#ctx.patches[name] + 1] = { pos = pos, kind = "jmp" }
end

---@param ctx lj.Codegen.Context
---@param cond number
---@param name string
local function jumpIfFalseTo(ctx, cond, name)
	ctx.chunk:jmpIfFalse(cond, 0)
	local pos = patchPos(ctx)
	ctx.patches[name] = ctx.patches[name] or {}
	ctx.patches[name][#ctx.patches[name] + 1] = { pos = pos, kind = "jf", cond = cond }
end

---@param ctx lj.Codegen.Context
local function applyPatches(ctx)
	for name, patches in pairs(ctx.patches) do
		local target = ctx.labels[name]
		if target then
			for _, p in ipairs(patches) do
				local offset = target - p.pos - 1
				if p.kind == "jmp" then
					ctx.chunk.ops[p.pos].off = offset
				elseif p.kind == "jf" then
					ctx.chunk.ops[p.pos].off = offset
				end
			end
		end
	end
	ctx.patches = {}
	ctx.labels = {}
end

local compileExpr
local compileChunk

---@param ctx lj.Codegen.Context
---@param node Node
---@param dst number
local function compileIdent(ctx, node, dst)
	local name = node.value
	local reg = resolveLocal(ctx, name)
	if reg then
		if dst ~= reg then
			ctx.chunk:move(dst, reg)
		end
	else
		local idx = ctx.ci[name]
		if not idx then
			ctx.constCount = ctx.constCount + 1
			idx = ctx.constCount
			ctx.chunk.constants[idx] = name
			ctx.ci[name] = idx
		end
		ctx.chunk:getField(dst, ENV_REG, idx)
	end
end

---Flatten a concat chain into a list of segments, left to right.
---@param node Node
---@param out Node[]
local function flattenConcat(node, out)
	if node.type == ".." then
		flattenConcat(node.lhs, out)
		flattenConcat(node.rhs, out)
	else
		out[#out + 1] = node
	end
end

---@param ctx lj.Codegen.Context
---@param value any
---@return number
local function constIdx(ctx, value)
	local idx = ctx.ci[value]
	if not idx then
		ctx.constCount = ctx.constCount + 1
		idx = ctx.constCount
		ctx.chunk.constants[idx] = value
		ctx.ci[value] = idx
	end
	return idx
end

---@param ctx lj.Codegen.Context
---@param node Node
---@param dst number
compileExpr = function(ctx, node, dst)
	local t = node.type

	if t == "number" then
		ctx.chunk:loadConstant(dst, constIdx(ctx, node.value))
	elseif t == "string" then
		ctx.chunk:loadConstant(dst, constIdx(ctx, node.value))
	elseif t == "bool" then
		ctx.chunk:loadBool(dst, node.value and 1 or 0)
	elseif t == "nil" then
		ctx.chunk:loadNil(dst, 1)
	elseif t == "vararg" then
		ctx.chunk:loadNil(dst, 1)
	elseif t == "ident" then
		compileIdent(ctx, node, dst)
	elseif t == "not" then
		compileExpr(ctx, node.rhs, dst)
		ctx.chunk:logicalNot(dst, dst)
	elseif t == "unm" then
		compileExpr(ctx, node.rhs, dst)
		ctx.chunk:unm(dst, dst)
	elseif t == "len" then
		compileExpr(ctx, node.rhs, dst)
		ctx.chunk:length(dst, dst)
	elseif t == "+" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:add(dst, dst, bReg)
	elseif t == "-" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:sub(dst, dst, bReg)
	elseif t == "*" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:mul(dst, dst, bReg)
	elseif t == "/" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:div(dst, dst, bReg)
	elseif t == "%" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:mod(dst, dst, bReg)
	elseif t == "^" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:pow(dst, dst, bReg)
	elseif t == "|" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:bor(dst, dst, bReg)
	elseif t == "~" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:bxor(dst, dst, bReg)
	elseif t == "&" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:band(dst, dst, bReg)
	elseif t == "<<" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:shl(dst, dst, bReg)
	elseif t == ">>" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:shr(dst, dst, bReg)
	elseif t == ".." then
		local segments = {}
		flattenConcat(node, segments)
		local startReg = dst
		for i, seg in ipairs(segments) do
			local reg = startReg + i - 1
			compileExpr(ctx, seg, reg)
		end
		if startReg + #segments - 1 >= ctx.regCount then
			ctx.regCount = startReg + #segments
		end
		ctx.chunk:concat(dst, startReg, startReg + #segments - 1)
	elseif t == "==" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:equals(dst, dst, bReg)
	elseif t == "~=" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:equals(dst, dst, bReg)
		ctx.chunk:logicalNot(dst, dst)
	elseif t == "<" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:lessThan(dst, dst, bReg)
	elseif t == ">" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:lessThan(dst, bReg, dst)
	elseif t == "<=" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:lessThan(dst, bReg, dst)
		ctx.chunk:logicalNot(dst, dst)
	elseif t == ">=" then
		compileExpr(ctx, node.lhs, dst)
		local bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
		ctx.chunk:lessThan(dst, dst, bReg)
		ctx.chunk:logicalNot(dst, dst)
	elseif t == "and" then
		compileExpr(ctx, node.lhs, dst)
		local labelDone = "and_done_" .. tostring(dst) .. "_" .. tostring(#ctx.chunk.ops)
		jumpIfFalseTo(ctx, dst, labelDone)
		compileExpr(ctx, node.rhs, dst)
		defineLabel(ctx, labelDone)
	elseif t == "or" then
		compileExpr(ctx, node.lhs, dst)
		local labelRhs = "or_rhs_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "or_end_" .. tostring(#ctx.chunk.ops)
		jumpIfFalseTo(ctx, dst, labelRhs)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelRhs)
		compileExpr(ctx, node.rhs, dst)
		defineLabel(ctx, labelEnd)
	elseif t == "table" then
		ctx.chunk:newTable(dst)
		for _, f in ipairs(node.fields) do
			if f.name then
				local keyIdx = constIdx(ctx, f.name)
				local vReg = allocReg(ctx)
				compileExpr(ctx, f.value, vReg)
				ctx.chunk:setField(dst, keyIdx, vReg)
			elseif f.key then
				local kReg = allocReg(ctx)
				compileExpr(ctx, f.key, kReg)
				local vReg = allocReg(ctx)
				compileExpr(ctx, f.value, vReg)
				ctx.chunk:setTable(dst, kReg, vReg)
			else
				-- Array-like table fields not yet supported.
			end
		end
	elseif t == "dot" then
		local tblReg = allocReg(ctx)
		compileExpr(ctx, node.prefix, tblReg)
		local keyIdx = constIdx(ctx, node.field)
		ctx.chunk:getField(dst, tblReg, keyIdx)
	elseif t == "index" then
		local tblReg = allocReg(ctx)
		compileExpr(ctx, node.prefix, tblReg)
		local keyReg = allocReg(ctx)
		compileExpr(ctx, node.key, keyReg)
		ctx.chunk:getTable(dst, tblReg, keyReg)
	elseif t == "call" then
		local funcReg = dst
		if node.method then
			compileExpr(ctx, node.prefix, funcReg)
			local argBase = funcReg + 1
			for i, a in ipairs(node.args) do
				local aReg = argBase + i - 1
				if aReg >= ctx.regCount then ctx.regCount = aReg + 1 end
				compileExpr(ctx, a, aReg)
			end
			if argBase + #node.args >= ctx.regCount then
				ctx.regCount = argBase + #node.args
			end
			ctx.chunk:call(funcReg, #node.args, 1)
		else
			compileExpr(ctx, node.prefix, funcReg)
			local argBase = funcReg + 1
			for i, a in ipairs(node.args) do
				local aReg = argBase + i - 1
				if aReg >= ctx.regCount then ctx.regCount = aReg + 1 end
				compileExpr(ctx, a, aReg)
			end
			if argBase + #node.args >= ctx.regCount then
				ctx.regCount = argBase + #node.args
			end
			ctx.chunk:call(funcReg, #node.args, 1)
		end
	elseif t == "func" then
		local subChunk = compileChunk(node.body, node.params)
		ctx.constCount = ctx.constCount + 1
		local fidx = ctx.constCount
		ctx.chunk.constants[fidx] = subChunk
		ctx.chunk:loadConstant(dst, fidx)
	else
		error("codegen: unsupported expression type: " .. tostring(t))
	end
end

local compileStmt

---@param ctx lj.Codegen.Context
---@param block Node
local function compileBlock(ctx, block)
	enterScope(ctx)
	for _, stmt in ipairs(block.body) do
		compileStmt(ctx, stmt)
	end
	exitScope(ctx)
end

---@param ctx lj.Codegen.Context
---@param stmt Node
compileStmt = function(ctx, stmt)
	local t = stmt.type

	if t == "block" then
		compileBlock(ctx, stmt)
	elseif t == "local" then
		local names = {}
		for _, v in ipairs(stmt.vars) do
			names[#names + 1] = v.value
		end
		local regs = allocLocals(ctx, names)
		if #stmt.exprs > 0 then
			for i, e in ipairs(stmt.exprs) do
				if i <= #regs then
					compileExpr(ctx, e, regs[i])
				else
					local tmp = allocReg(ctx)
					compileExpr(ctx, e, tmp)
				end
			end
		end
		for i = #stmt.exprs + 1, #regs do
			ctx.chunk:loadNil(regs[i], 1)
		end
	elseif t == "assign" then
		local rhsRegs = {}
		for _, e in ipairs(stmt.exprs) do
			local tmp = allocReg(ctx)
			compileExpr(ctx, e, tmp)
			rhsRegs[#rhsRegs + 1] = tmp
		end
		for i, v in ipairs(stmt.vars) do
			local valReg = i <= #rhsRegs and rhsRegs[i]
			if v.type == "ident" then
				local reg = resolveLocal(ctx, v.value)
				if reg then
					if valReg then
						ctx.chunk:move(reg, valReg)
					else
						ctx.chunk:loadNil(reg, 1)
					end
				else
					local keyIdx = constIdx(ctx, v.value)
					if valReg then
						ctx.chunk:setField(ENV_REG, keyIdx, valReg)
					else
						local tmp = allocReg(ctx)
						ctx.chunk:loadNil(tmp, 1)
						ctx.chunk:setField(ENV_REG, keyIdx, tmp)
					end
				end
			elseif v.type == "dot" then
				local tblReg = allocReg(ctx)
				compileExpr(ctx, v.prefix, tblReg)
				local keyIdx = constIdx(ctx, v.field)
				if valReg then
					ctx.chunk:setField(tblReg, keyIdx, valReg)
				else
					local tmp = allocReg(ctx)
					ctx.chunk:loadNil(tmp, 1)
					ctx.chunk:setField(tblReg, keyIdx, tmp)
				end
			elseif v.type == "index" then
				local tblReg = allocReg(ctx)
				compileExpr(ctx, v.prefix, tblReg)
				local keyReg = allocReg(ctx)
				compileExpr(ctx, v.key, keyReg)
				if valReg then
					ctx.chunk:setTable(tblReg, keyReg, valReg)
				else
					local tmp = allocReg(ctx)
					ctx.chunk:loadNil(tmp, 1)
					ctx.chunk:setTable(tblReg, keyReg, tmp)
				end
			end
		end
	elseif t == "if" then
		local labelEnd = "if_end_" .. tostring(#ctx.chunk.ops)
		local labelNext = labelEnd .. "_next"

		local condReg = allocReg(ctx)
		compileExpr(ctx, stmt.cond, condReg)
		jumpIfFalseTo(ctx, condReg, labelNext)
		compileStmt(ctx, stmt.body)
		jumpTo(ctx, labelEnd)

		for _, eif in ipairs(stmt.elseifs) do
			defineLabel(ctx, labelNext)
			labelNext = labelEnd .. "_next_" .. tostring(#ctx.chunk.ops)
			if eif.cond then
				local cReg = allocReg(ctx)
				compileExpr(ctx, eif.cond, cReg)
				jumpIfFalseTo(ctx, cReg, labelNext)
			end
			compileStmt(ctx, eif.body)
			if eif.cond then
				jumpTo(ctx, labelEnd)
			end
		end
		defineLabel(ctx, labelNext)
		defineLabel(ctx, labelEnd)
	elseif t == "while" then
		local labelStart = "while_start_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "while_end_" .. tostring(#ctx.chunk.ops)

		ctx.loopStack[#ctx.loopStack + 1] = labelEnd
		defineLabel(ctx, labelStart)
		local condReg = allocReg(ctx)
		compileExpr(ctx, stmt.cond, condReg)
		jumpIfFalseTo(ctx, condReg, labelEnd)
		compileStmt(ctx, stmt.body)
		jumpTo(ctx, labelStart)
		defineLabel(ctx, labelEnd)
		ctx.loopStack[#ctx.loopStack] = nil
	elseif t == "repeat" then
		local labelStart = "repeat_start_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "repeat_end_" .. tostring(#ctx.chunk.ops)

		ctx.loopStack[#ctx.loopStack + 1] = labelEnd
		defineLabel(ctx, labelStart)
		compileStmt(ctx, stmt.body)
		local condReg = allocReg(ctx)
		compileExpr(ctx, stmt.cond, condReg)
		jumpIfFalseTo(ctx, condReg, labelStart)
		defineLabel(ctx, labelEnd)
		ctx.loopStack[#ctx.loopStack] = nil
	elseif t == "return" then
		if #stmt.exprs == 0 then
			ctx.chunk:loadNil(1, 1)
			ctx.chunk:ret(1, 1)
		elseif #stmt.exprs == 1 and stmt.exprs[1].type == "call" then
			-- return call() — propagate the call's multi-return
			local baseReg = allocReg(ctx)
			compileExpr(ctx, stmt.exprs[1], baseReg)
			ctx.chunk:ret(baseReg, -1)
		else
			local baseReg = allocReg(ctx)
			for i, e in ipairs(stmt.exprs) do
				local reg = baseReg + i - 1
				if reg >= ctx.regCount then ctx.regCount = reg + 1 end
				compileExpr(ctx, e, reg)
			end
			ctx.chunk:ret(baseReg, #stmt.exprs)
		end
	elseif t == "break" then
		local labelEnd = ctx.loopStack[#ctx.loopStack]
		jumpTo(ctx, labelEnd)
	elseif t == "goto" then
		jumpTo(ctx, stmt.label)
	elseif t == "label" then
		defineLabel(ctx, stmt.label)
	elseif t == "ifor" then
		local labelStart = "for_start_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "for_end_" .. tostring(#ctx.chunk.ops)

		ctx.loopStack[#ctx.loopStack + 1] = labelEnd

		local iterRegs = allocLocals(ctx, stmt.idents)
		local iterReg = iterRegs[1]
		local finReg = allocReg(ctx)
		local stepReg = allocReg(ctx)

		compileExpr(ctx, stmt.start, iterReg)
		compileExpr(ctx, stmt.finish, finReg)
		if stmt.step then
			compileExpr(ctx, stmt.step, stepReg)
		else
			local oneIdx = constIdx(ctx, 1)
			ctx.chunk:loadConstant(stepReg, oneIdx)
		end

		defineLabel(ctx, labelStart)
		local cmpReg = allocReg(ctx)
		-- i <= fin  is  not (fin < i); JF exits when i > fin.
		ctx.chunk:lessThan(cmpReg, finReg, iterReg)
		ctx.chunk:logicalNot(cmpReg, cmpReg)
		jumpIfFalseTo(ctx, cmpReg, labelEnd)

		compileStmt(ctx, stmt.body)

		ctx.chunk:add(iterReg, iterReg, stepReg)
		jumpTo(ctx, labelStart)
		defineLabel(ctx, labelEnd)
		ctx.loopStack[#ctx.loopStack] = nil
	elseif t == "tfor" then
		-- Generic for not yet supported.
	elseif t == "call" then
		local funcReg = allocReg(ctx)
		compileExpr(ctx, stmt, funcReg)
	end
end

---Compile a block AST node into a Chunk.
---Returns nil for empty blocks.
---@param node Node
---@param params? string[]  function parameter names (allocated to R[1], R[2], ...)
---@return lj.Chunk?
compileChunk = function(node, params)
	assert(node.type == "block", "codegen root must be a block")
	if #node.body == 0 then
		return nil
	end

	local chunk = Chunk.new()
	local ctx = makeContext(chunk)

	if params then
		for i, name in ipairs(params) do
			ctx.locals[name] = i
		end
		ctx.regCount = #params + 1
	end

	compileBlock(ctx, node)

	-- Ensure every chunk ends with a RETURN so the VM terminates.
	chunk:loadNil(1, 1)
	chunk:ret(1, 1)

	applyPatches(ctx)

	return chunk:emit()
end

return compileChunk
