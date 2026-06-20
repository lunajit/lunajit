local Chunk = require("lj.compiler.opcode")
local Op = Chunk.Op

-- Register 0 is reserved for the environment table (globals).
local ENV_REG = 0

---Collect all number and string literals from the AST.
---Returns a deduplicated constants table.
---@param node Node
---@return any[]
local function collectConstants(node)
	local out = {}
	local seen = {}

	---@param n Node
	local function walk(n)
		if not n then return end
		local t = n.type

		if t == "number" or t == "string" then
			local k = t == "string" and ("\0" .. n.value) or tostring(n.value)
			if not seen[k] then
				seen[k] = #out + 1
				out[#out + 1] = n.value
			end
		elseif t == "block" then
			for _, s in ipairs(n.body) do
				walk(s)
			end
		elseif t == "local" then
			for _, e in ipairs(n.exprs) do
				walk(e)
			end
		elseif t == "assign" then
			for _, e in ipairs(n.exprs) do
				walk(e)
			end
		elseif t == "if" then
			walk(n.cond)
			walk(n.body)
			for _, eif in ipairs(n.elseifs) do
				if eif.cond then walk(eif.cond) end
				walk(eif.body)
			end
		elseif t == "while" then
			walk(n.cond)
			walk(n.body)
		elseif t == "repeat" then
			walk(n.body)
			walk(n.cond)
		elseif t == "return" then
			for _, e in ipairs(n.exprs) do
				walk(e)
			end
		elseif t == "ifor" then
			walk(n.start)
			walk(n.finish)
			if n.step then walk(n.step) end
			walk(n.body)
		elseif t == "tfor" then
			for _, e in ipairs(n.exprs) do
				walk(e)
			end
			walk(n.body)
		elseif t == "table" then
			for _, f in ipairs(n.fields) do
				if f.key then walk(f.key) end
				walk(f.value)
				if f.name then
					local k = "\0" .. f.name
					if not seen[k] then
						seen[k] = #out + 1
						out[#out + 1] = f.name
					end
				end
			end
		elseif t == "func" then
			walk(n.body)
		elseif t == "binary" or t == "+" or t == "-" or t == "*" or t == "/" or t == "%" or t == "^"
			or t == ".." or t == "==" or t == "~=" or t == "<" or t == ">" or t == "<=" or t == ">="
			or t == "and" or t == "or" or t == "<<" or t == ">>" or t == "|" or t == "~" or t == "&" then
			walk(n.lhs)
			walk(n.rhs)
		elseif t == "not" or t == "unm" or t == "len" then
			walk(n.rhs)
		elseif t == "dot" or t == "index" then
			walk(n.prefix)
			if t == "dot" then
				local k = "\0" .. n.field
				if not seen[k] then
					seen[k] = #out + 1
					out[#out + 1] = n.field
				end
			else
				walk(n.key)
			end
		elseif t == "call" then
			walk(n.prefix)
			for _, a in ipairs(n.args) do
				walk(a)
			end
		end
	end

	walk(node)
	return out
end

---Build a lookup table value → index (1-based) from the constants array.
---@param constants any[]
---@return table
local function constantIndex(constants)
	local idx = {}
	for i, v in ipairs(constants) do
		local k = type(v) == "string" and ("\0" .. v) or tostring(v)
		idx[k] = i
	end
	return idx
end

---@class lj.Codegen.Context
---@field chunk lj.Chunk
---@field ci table
---@field locals table<string, number>
---@field regCount number
---@field labels table<string, number>
---@field patches table<string, {pos:number, kind:string, cond:number?}[]>
---@field scopeStack {regCount:number, decls:string[][], prev:table<string,number>}[]

---@param chunk lj.Chunk
---@param ci table
---@return lj.Codegen.Context
local function makeContext(chunk, ci)
	return {
		chunk = chunk,
		ci = ci,
		locals = {},
		regCount = ENV_REG + 1,
		labels = {},
		patches = {},
		scopeStack = {},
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
	return #ctx.chunk.ops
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

---@param ctx lj.Codegen.Context
---@param node Node
---@param dst number
local function compileIdent(ctx, node, dst)
	local reg = resolveLocal(ctx, node.value)
	if reg then
		if dst ~= reg then
			ctx.chunk:move(dst, reg)
		end
	else
		local constKey = "\0" .. node.value
		local idx = ctx.ci[constKey]
		if not idx then
			idx = #ctx.chunk.constants + 1
			ctx.chunk.constants[#ctx.chunk.constants + 1] = node.value
			ctx.ci[constKey] = idx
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
---@param kind string
---@return number
local function constIdx(ctx, value, kind)
	local k = kind == "string" and ("\0" .. value) or tostring(value)
	local idx = ctx.ci[k]
	if not idx then
		idx = #ctx.chunk.constants + 1
		ctx.chunk.constants[#ctx.chunk.constants + 1] = value
		ctx.ci[k] = idx
	end
	return idx
end

---@param ctx lj.Codegen.Context
---@param node Node
---@param dst number
compileExpr = function(ctx, node, dst)
	local t = node.type

	if t == "number" then
		ctx.chunk:loadConstant(dst, constIdx(ctx, node.value, "number"))
	elseif t == "string" then
		ctx.chunk:loadConstant(dst, constIdx(ctx, node.value, "string"))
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
				local keyIdx = constIdx(ctx, f.name, "string")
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
		local keyIdx = constIdx(ctx, node.field, "string")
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
		local subChunk = compileChunk(node.body)
		local fidx = #ctx.chunk.constants + 1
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
					local keyIdx = constIdx(ctx, v.value, "string")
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
				local keyIdx = constIdx(ctx, v.field, "string")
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

		defineLabel(ctx, labelStart)
		local condReg = allocReg(ctx)
		compileExpr(ctx, stmt.cond, condReg)
		jumpIfFalseTo(ctx, condReg, labelEnd)
		compileStmt(ctx, stmt.body)
		jumpTo(ctx, labelStart)
		defineLabel(ctx, labelEnd)
	elseif t == "repeat" then
		local labelStart = "repeat_start_" .. tostring(#ctx.chunk.ops)

		defineLabel(ctx, labelStart)
		compileStmt(ctx, stmt.body)
		local condReg = allocReg(ctx)
		compileExpr(ctx, stmt.cond, condReg)
		jumpIfFalseTo(ctx, condReg, labelStart)
	elseif t == "return" then
		if #stmt.exprs == 0 then
			ctx.chunk:loadNil(1, 1)
			ctx.chunk:ret(1)
		else
			local reg = allocReg(ctx)
			compileExpr(ctx, stmt.exprs[1], reg)
			ctx.chunk:ret(reg)
		end
	elseif t == "break" then
		local labelEnd = "while_end_" .. tostring(#ctx.chunk.ops)
		jumpTo(ctx, labelEnd)
	elseif t == "goto" then
		jumpTo(ctx, stmt.label)
	elseif t == "label" then
		defineLabel(ctx, stmt.label)
	elseif t == "ifor" then
		local labelStart = "for_start_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "for_end_" .. tostring(#ctx.chunk.ops)

		local iterRegs = allocLocals(ctx, stmt.idents)
		local iterReg = iterRegs[1]
		local finReg = allocReg(ctx)
		local stepReg = allocReg(ctx)

		compileExpr(ctx, stmt.start, iterReg)
		compileExpr(ctx, stmt.finish, finReg)
		if stmt.step then
			compileExpr(ctx, stmt.step, stepReg)
		else
			local oneIdx = constIdx(ctx, 1, "number")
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
---@return lj.Chunk?
local function compileChunk(node)
	assert(node.type == "block", "codegen root must be a block")
	if #node.body == 0 then
		return nil
	end

	local constants = collectConstants(node)
	local chunk = Chunk.new(constants)
	local ci = constantIndex(constants)
	local ctx = makeContext(chunk, ci)

	compileBlock(ctx, node)

	-- Ensure every chunk ends with a RETURN so the VM terminates.
	chunk:ret(0)

	applyPatches(ctx)

	return chunk:emit()
end

return compileChunk
