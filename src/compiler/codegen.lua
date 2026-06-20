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

---Resolve a name in enclosing scopes (for upvalue capture).
---@param ctx lj.Codegen.Context
---@param name string
---@return number?
local function resolveOuter(ctx, name)
	local reg = ctx.locals[name]
	if reg then return reg end
	if ctx.outerCtx then return resolveOuter(ctx.outerCtx, name) end
	return nil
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
	elseif ctx.outerCtx then
		-- Look up in enclosing scope
		local outerReg = resolveOuter(ctx.outerCtx, name)
		if outerReg then
			-- Find or create upvalue index for this outer register
			local uvIdx = nil
			for k, v in pairs(ctx.chunk.upvalues) do
				if v == outerReg then
					uvIdx = k; break
				end
			end
			if not uvIdx then
				ctx.constCount = ctx.constCount + 1
				uvIdx = ctx.constCount
				ctx.chunk.constants[uvIdx] = outerReg
				ctx.chunk.upvalues[uvIdx] = outerReg
			end
			ctx.chunk:getUpval(dst, uvIdx)
			return
		end
		-- Fall through to global lookup
	end
	if not reg and not (ctx.outerCtx and resolveOuter(ctx.outerCtx, name)) then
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
compileExpr = function(ctx, node, dst, nresults)
	nresults = nresults or 1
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
		ctx.chunk:vararg(dst, 1)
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
				ctx.regCount = math.max(ctx.regCount, aReg + 1)
				compileExpr(ctx, a, aReg)
			end
			ctx.regCount = math.max(ctx.regCount, argBase + #node.args)
			ctx.chunk:call(funcReg, #node.args, nresults)
		else
			compileExpr(ctx, node.prefix, funcReg)
			local argBase = funcReg + 1
			for i, a in ipairs(node.args) do
				local aReg = argBase + i - 1
				ctx.regCount = math.max(ctx.regCount, aReg + 1)
				compileExpr(ctx, a, aReg)
			end
			ctx.regCount = math.max(ctx.regCount, argBase + #node.args)
			ctx.chunk:call(funcReg, #node.args, nresults)
		end
	elseif t == "func" then
		local subChunk = compileChunk(node.body, node.params, node.vararg, ctx)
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
			local remaining = #regs - #stmt.exprs + 1
			local lastWasMulti = false
			for i, e in ipairs(stmt.exprs) do
				if i <= #regs then
					local nresults = 1
					if i == #stmt.exprs and remaining > 1 and e.type == "call" then
						nresults = remaining
						lastWasMulti = true
					end
					compileExpr(ctx, e, regs[i], nresults)
				else
					local tmp = allocReg(ctx)
					compileExpr(ctx, e, tmp)
				end
			end
			if not lastWasMulti then
				for i = #stmt.exprs + 1, #regs do
					ctx.chunk:loadNil(regs[i], 1)
				end
			end
		end
	elseif t == "assign" then
		local remaining = #stmt.vars - #stmt.exprs + 1
		local rhsRegs = {}
		for i, e in ipairs(stmt.exprs) do
			local tmp = allocReg(ctx)
			local nresults = 1
			if i == #stmt.exprs and remaining > 1 and e.type == "call" then
				nresults = remaining
			end
			compileExpr(ctx, e, tmp, nresults)
			if i == #stmt.exprs and remaining > 1 and e.type == "call" then
				-- Push extra result slots for multi-return call
				for j = 1, nresults do
					rhsRegs[#rhsRegs + 1] = tmp + j - 1
				end
			else
				rhsRegs[#rhsRegs + 1] = tmp
			end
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
				elseif ctx.outerCtx then
					local outerReg = resolveOuter(ctx.outerCtx, v.value)
					if outerReg then
						-- Upvalue write
						local uvIdx = nil
						for k, v2 in pairs(ctx.chunk.upvalues) do
							if v2 == outerReg then
								uvIdx = k; break
							end
						end
						if not uvIdx then
							ctx.constCount = ctx.constCount + 1
							uvIdx = ctx.constCount
							ctx.chunk.constants[uvIdx] = outerReg
							ctx.chunk.upvalues[uvIdx] = outerReg
						end
						if valReg then
							ctx.chunk:setUpval(uvIdx, valReg)
						else
							local tmp = allocReg(ctx)
							ctx.chunk:loadNil(tmp, 1)
							ctx.chunk:setUpval(uvIdx, tmp)
						end
					else
						-- Fall through to global
						local keyIdx = constIdx(ctx, v.value)
						if valReg then
							ctx.chunk:setField(ENV_REG, keyIdx, valReg)
						else
							local tmp = allocReg(ctx)
							ctx.chunk:loadNil(tmp, 1)
							ctx.chunk:setField(ENV_REG, keyIdx, tmp)
						end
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
		elseif #stmt.exprs == 1 and stmt.exprs[1].type == "vararg" then
			-- return ... — copy all varargs and multi-return
			local baseReg = allocReg(ctx)
			ctx.chunk:vararg(baseReg, 0) -- 0 means copy all
			ctx.chunk:ret(baseReg, -1)
		elseif #stmt.exprs > 0 and stmt.exprs[#stmt.exprs].type == "vararg" then
			-- return a, b, ... — fixed exprs + trailing vararg expansion
			local baseReg = allocReg(ctx)
			local fixedCount = #stmt.exprs - 1
			for i = 1, fixedCount do
				local reg = baseReg + i - 1
				ctx.regCount = math.max(ctx.regCount, reg + 1)
				compileExpr(ctx, stmt.exprs[i], reg)
			end
			ctx.chunk:vararg(baseReg + fixedCount, 0, fixedCount) -- copy all varargs after fixed exprs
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

		-- Handle both positive and negative step at runtime.
		-- For positive step: continue while i <= fin, exit when i > fin (fin < i).
		-- For negative step: continue while i >= fin, exit when i < fin.
		local zeroIdx = constIdx(ctx, 0)
		local zeroReg = allocReg(ctx)
		ctx.chunk:loadConstant(zeroReg, zeroIdx)
		local stepNegReg = allocReg(ctx)
		ctx.chunk:lessThan(stepNegReg, stepReg, zeroReg) -- step < 0 ?

		local labelPosCheck = "for_pos_" .. tostring(#ctx.chunk.ops)
		local labelBody = "for_body_" .. tostring(#ctx.chunk.ops + 1)
		jumpIfFalseTo(ctx, stepNegReg, labelPosCheck)

		-- Negative step branch: exit when i < fin
		ctx.chunk:lessThan(cmpReg, iterReg, finReg) -- i < fin
		ctx.chunk:logicalNot(cmpReg, cmpReg)  -- not (i < fin) = i >= fin
		jumpIfFalseTo(ctx, cmpReg, labelEnd)
		jumpTo(ctx, labelBody)

		-- Positive step branch: exit when i > fin
		defineLabel(ctx, labelPosCheck)
		ctx.chunk:lessThan(cmpReg, finReg, iterReg) -- fin < i = i > fin
		ctx.chunk:logicalNot(cmpReg, cmpReg)  -- not (fin < i) = i <= fin
		jumpIfFalseTo(ctx, cmpReg, labelEnd)

		defineLabel(ctx, labelBody)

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
---@param vararg? boolean    whether the function accepts varargs
---@param outerCtx? lj.Codegen.Context  enclosing scope for upvalue resolution
---@return lj.Chunk?
compileChunk = function(node, params, vararg, outerCtx)
	assert(node.type == "block", "codegen root must be a block")
	-- Empty top-level programs return nil, but functions always produce a chunk.
	if #node.body == 0 and params == nil then
		return nil
	end

	local chunk = Chunk.new()
	chunk.numParams = params and #params or 0
	chunk.hasVararg = vararg or false
	chunk.upvalues = {}
	local ctx = makeContext(chunk)
	ctx.outerCtx = outerCtx

	if params then
		for i, name in ipairs(params) do
			ctx.locals[name] = i
		end
		ctx.regCount = #params + 1
		if vararg then
			-- Reserve register space so temps don't clobber the vararg area.
			-- Varargs sit at R[#params+1..] in _callChunk.
			ctx.regCount = math.max(ctx.regCount, 256)
		end
	end

	compileBlock(ctx, node)

	-- Ensure every chunk ends with a RETURN so the VM terminates.
	chunk:loadNil(1, 1)
	chunk:ret(1, 1)

	applyPatches(ctx)

	return chunk:emit()
end

return compileChunk
