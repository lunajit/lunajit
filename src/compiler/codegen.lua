local Proto       = require("lj.compiler.opcode")
local Op          = Proto.Op

local ENV_REG     = 0
local MULTIRET    = -1
local VARARG_ALL  = 0
local VARARG_RESA = 256

---@param i number  1-based expression index
---@param n number   number of expressions
---@param remaining number  number of unfilled target slots
---@param e Node
local function isMultiCall(i, n, remaining, e)
	return i == n and remaining > 1 and e.type == "call"
end

---@class lj.Codegen.Context
---@field chunk lj.Proto
---@field ci table<any, number>
---@field constCount number
---@field locals table<string, number>
---@field constLocals table<string, true>
---@field regCount number
---@field labels table<string, number>
---@field patches table<string, {pos:number}[]>
---@field scopeStack {regCount:number, decls:string[][], prev:table<string,number>, prevConst:table<string,true>}[]
---@field loopStack string[]
---@field outerCtx? lj.Codegen.Context
---@field capturedRegs? table<number, boolean>
---@field uvMap? table<string, number>

---@param chunk lj.Proto
---@return lj.Codegen.Context
local function makeContext(chunk)
	return {
		chunk = chunk,
		ci = {},
		constCount = 0,
		locals = {},
		constLocals = {},
		regCount = ENV_REG + 1,
		labels = {},
		patches = {},
		scopeStack = {},
		loopStack = {},
	}
end

---@param ctx lj.Codegen.Context
local function enterScope(ctx)
	ctx.scopeStack[#ctx.scopeStack + 1] = { regCount = ctx.regCount, decls = {}, prev = {}, prevConst = {} }
end

---@param ctx lj.Codegen.Context
local function exitScope(ctx)
	local frame = ctx.scopeStack[#ctx.scopeStack]
	ctx.scopeStack[#ctx.scopeStack] = nil
	-- Close any upvalues that reference locals in this scope.
	-- The scope's regCount marks the first register of this scope.
	-- Any captured registers >= frame.regCount are in this scope.
	if ctx.capturedRegs then
		for reg, _ in pairs(ctx.capturedRegs) do
			if reg >= frame.regCount then
				ctx.chunk:closeUpval(reg)
				ctx.capturedRegs[reg] = nil
			end
		end
	end
	-- Restore shadowed outer locals before clearing this scope's declarations.
	for name, prevReg in pairs(frame.prev) do
		ctx.locals[name] = prevReg
	end
	for name, _ in pairs(frame.prevConst) do
		ctx.constLocals[name] = true
	end
	for _, names in ipairs(frame.decls) do
		for _, name in ipairs(names) do
			if not frame.prev[name] then
				ctx.locals[name] = nil
				ctx.constLocals[name] = nil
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
			-- Save const status of shadowed outer variable, clear for current scope.
			if ctx.constLocals[name] and not frame.prevConst[name] then
				frame.prevConst[name] = true
				ctx.constLocals[name] = nil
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
---@param reg number
local function markCaptured(ctx, reg)
	if ctx then
		ctx.capturedRegs = ctx.capturedRegs or {}
		ctx.capturedRegs[reg] = true
	end
end

---@param ctx lj.Codegen.Context
---@param name string
---@return number? uvIdx
local function resolveOuter(ctx, name)
	if not ctx.outerCtx then return nil end
	if ctx.uvMap[name] then return ctx.uvMap[name] end

	-- Direct local in the immediately enclosing context?
	local outerReg = ctx.outerCtx.locals[name]
	if outerReg then
		-- Reuse existing upvalue slot for this register if one exists
		for i, r in ipairs(ctx.chunk.upvalues) do
			if r == outerReg then
				ctx.uvMap[name] = i
				return i
			end
		end
		local uvIdx = #ctx.chunk.upvalues + 1
		ctx.chunk.upvalues[uvIdx] = outerReg
		ctx.uvMap[name] = uvIdx
		markCaptured(ctx.outerCtx, outerReg)
		return uvIdx
	end

	-- The outer context has already resolved this as an upvalue?
	local outerUvIdx = ctx.outerCtx.uvMap[name]
	if outerUvIdx then
		local uvIdx = #ctx.chunk.upvalues + 1
		ctx.chunk.upvalues[uvIdx] = -outerUvIdx
		ctx.uvMap[name] = uvIdx
		return uvIdx
	end

	-- Not in immediate outer — recursively resolve through intermediate contexts.
	local innerUvIdx = resolveOuter(ctx.outerCtx, name)
	if innerUvIdx then
		local uvIdx = #ctx.chunk.upvalues + 1
		ctx.chunk.upvalues[uvIdx] = -innerUvIdx
		ctx.uvMap[name] = uvIdx
		return uvIdx
	end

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
	ctx.patches[name][#ctx.patches[name] + 1] = { pos = pos }
end

---@param ctx lj.Codegen.Context
---@param cond number
---@param name string
local function jumpIfFalseTo(ctx, cond, name)
	ctx.chunk:jmpIfFalse(cond, 0)
	local pos = patchPos(ctx)
	ctx.patches[name] = ctx.patches[name] or {}
	ctx.patches[name][#ctx.patches[name] + 1] = { pos = pos }
end

---@param ctx lj.Codegen.Context
local function applyPatches(ctx)
	for name, patches in pairs(ctx.patches) do
		local target = ctx.labels[name]
		if target then
			for _, p in ipairs(patches) do
				ctx.chunk.ops[p.pos][3] = target - p.pos - 1
			end
		end
	end
	ctx.patches = {}
	ctx.labels = {}
end

local compileExpr
local compileChunk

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
local function compileIdent(ctx, node, dst)
	local name = node.value
	local reg = resolveLocal(ctx, name)
	if reg then
		if dst ~= reg then ctx.chunk:move(dst, reg) end
		return
	end
	local uvIdx = resolveOuter(ctx, name)
	if uvIdx then
		ctx.chunk:getUpval(dst, uvIdx)
		return
	end
	ctx.chunk:getField(dst, ENV_REG, constIdx(ctx, name))
end

---@param ctx lj.Codegen.Context
---@param node Node
---@param dst number
---Map of binary-op AST types to { fn = Proto method, flip = swap a/b, invert = add NOT }.
local BINOPS = {
	["+"]  = { fn = "add" },
	["-"]  = { fn = "sub" },
	["*"]  = { fn = "mul" },
	["/"]  = { fn = "div" },
	["//"]  = { fn = "idiv" },
	["%"]  = { fn = "mod" },
	["^"]  = { fn = "pow" },
	["|"]  = { fn = "bor" },
	["~"]  = { fn = "bxor" },
	["&"]  = { fn = "band" },
	["<<"] = { fn = "shl" },
	[">>"] = { fn = "shr" },
	["~>>"] = { fn = "sar" },
	["=="] = { fn = "equals" },
	["~="] = { fn = "equals", invert = true },
	["!="] = { fn = "equals", invert = true },
	["<"]  = { fn = "lessThan" },
	[">"]  = { fn = "lessThan", flip = true },
	["<="] = { fn = "lessThan", flip = true, invert = true },
	[">="] = { fn = "lessThan", invert = true },
}

---@param ctx lj.Codegen.Context
---@param node Node
---@param dst number
---@param bo { fn: string, flip?: boolean, invert?: boolean }
local function compileBinaryOp(ctx, node, dst, bo)
	compileExpr(ctx, node.lhs, dst)
	local bReg = allocReg(ctx)
	compileExpr(ctx, node.rhs, bReg)
	local a, b = dst, bReg
	if bo.flip then a, b = b, dst end
	ctx.chunk[bo.fn](ctx.chunk, dst, a, b)
	if bo.invert then ctx.chunk:logicalNot(dst, dst) end
end

compileExpr = function(ctx, node, dst, nresults)
	nresults = nresults or 1
	local t = node.type

	if t == "number" or t == "string" then
		ctx.chunk:loadConstant(dst, constIdx(ctx, node.value))
	elseif t == "bool" then
		ctx.chunk:loadBool(dst, node.value and 1 or 0)
	elseif t == "nil" then
		ctx.chunk:loadNil(dst, 1)
	elseif t == "vararg" then
		ctx.chunk:vararg(dst, 1)
	elseif t == "ident" then
		compileIdent(ctx, node, dst)
	elseif t == "bnot" then
		compileExpr(ctx, node.rhs, dst)
		ctx.chunk:bnot(dst, dst)
	elseif BINOPS[t] then
		compileBinaryOp(ctx, node, dst, BINOPS[t])
	elseif t == "not" then
		compileExpr(ctx, node.rhs, dst)
		ctx.chunk:logicalNot(dst, dst)
	elseif t == "unm" then
		compileExpr(ctx, node.rhs, dst)
		ctx.chunk:unm(dst, dst)
	elseif t == "len" then
		compileExpr(ctx, node.rhs, dst)
		ctx.chunk:length(dst, dst)
	elseif t == "?:" then
		compileExpr(ctx, node.cond, dst)
		local labelElse = "tern_else_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "tern_end_" .. tostring(#ctx.chunk.ops)
		jumpIfFalseTo(ctx, dst, labelElse)
		compileExpr(ctx, node.consequent, dst)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelElse)
		compileExpr(ctx, node.alternate, dst)
		defineLabel(ctx, labelEnd)
	elseif t == "??" then
		compileExpr(ctx, node.lhs, dst)
		local labelRhs = "coalesce_rhs_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "coalesce_end_" .. tostring(#ctx.chunk.ops)
		local nilReg = allocReg(ctx)
		ctx.chunk:loadNil(nilReg, 1)
		ctx.chunk:equals(dst, dst, nilReg)
		ctx.chunk:logicalNot(dst, dst)
		jumpIfFalseTo(ctx, dst, labelRhs)
		compileExpr(ctx, node.lhs, dst)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelRhs)
		compileExpr(ctx, node.rhs, dst)
		defineLabel(ctx, labelEnd)
	elseif t == "safedot" then
		local tblReg = allocReg(ctx)
		compileExpr(ctx, node.prefix, tblReg)
		local labelEnd = "safedot_end_" .. tostring(#ctx.chunk.ops)
		local labelDot = "safedot_dot_" .. tostring(#ctx.chunk.ops)
		local nilReg = allocReg(ctx)
		ctx.chunk:loadNil(nilReg, 1)
		ctx.chunk:equals(dst, tblReg, nilReg)
		jumpIfFalseTo(ctx, dst, labelDot)
		ctx.chunk:loadNil(dst, 1)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelDot)
		ctx.chunk:getField(dst, tblReg, constIdx(ctx, node.field))
		defineLabel(ctx, labelEnd)
	elseif t == "safeindex" then
		local tblReg = allocReg(ctx)
		compileExpr(ctx, node.prefix, tblReg)
		local labelEnd = "safeidx_end_" .. tostring(#ctx.chunk.ops)
		local labelIdx = "safeidx_idx_" .. tostring(#ctx.chunk.ops)
		local nilReg = allocReg(ctx)
		ctx.chunk:loadNil(nilReg, 1)
		ctx.chunk:equals(dst, tblReg, nilReg)
		jumpIfFalseTo(ctx, dst, labelIdx)
		ctx.chunk:loadNil(dst, 1)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelIdx)
		local keyReg = allocReg(ctx)
		compileExpr(ctx, node.key, keyReg)
		ctx.chunk:getTable(dst, tblReg, keyReg)
		defineLabel(ctx, labelEnd)
	elseif t == "safecall" then
		local prefixReg = allocReg(ctx)
		compileExpr(ctx, node.prefix, prefixReg)
		local labelEnd = "safecall_end_" .. tostring(#ctx.chunk.ops)
		local labelCall = "safecall_do_" .. tostring(#ctx.chunk.ops)
		local nilReg = allocReg(ctx)
		ctx.chunk:loadNil(nilReg, 1)
		ctx.chunk:equals(dst, prefixReg, nilReg)
		jumpIfFalseTo(ctx, dst, labelCall)
		ctx.chunk:loadNil(dst, 1)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelCall)
		if node.method then
			local keyIdx = constIdx(ctx, node.method)
			ctx.chunk:getField(dst, prefixReg, keyIdx)
			local argBase = dst + 1
			ctx.regCount = math.max(ctx.regCount, argBase + 1)
			ctx.chunk:move(argBase, prefixReg)
			for i, a in ipairs(node.args) do
				local aReg = argBase + i
				ctx.regCount = math.max(ctx.regCount, aReg + 1)
				compileExpr(ctx, a, aReg)
			end
			ctx.regCount = math.max(ctx.regCount, argBase + #node.args + 1)
			ctx.chunk:call(dst, #node.args + 1, nresults)
		else
			ctx.chunk:move(dst, prefixReg)
			local argBase = dst + 1
			for i, a in ipairs(node.args) do
				local aReg = argBase + i - 1
				ctx.regCount = math.max(ctx.regCount, aReg + 1)
				compileExpr(ctx, a, aReg)
			end
			ctx.regCount = math.max(ctx.regCount, argBase + #node.args)
			ctx.chunk:call(dst, #node.args, nresults)
		end
		defineLabel(ctx, labelEnd)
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
		local arrIdx = 1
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
				-- Array-like: assign to next integer key
				local kReg = allocReg(ctx)
				ctx.chunk:loadConstant(kReg, constIdx(ctx, arrIdx))
				local vReg = allocReg(ctx)
				compileExpr(ctx, f.value, vReg)
				ctx.chunk:setTable(dst, kReg, vReg)
				arrIdx = arrIdx + 1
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
		if node.method then
			-- Method call t:f(args): compile t, get t.f, pass t as first arg
			local recvReg = allocReg(ctx)
			compileExpr(ctx, node.prefix, recvReg)
			local keyIdx = constIdx(ctx, node.method)
			ctx.chunk:getField(dst, recvReg, keyIdx)
			local argBase = dst + 1
			ctx.regCount = math.max(ctx.regCount, argBase + 1)
			ctx.chunk:move(argBase, recvReg)
			for i, a in ipairs(node.args) do
				local aReg = argBase + i
				ctx.regCount = math.max(ctx.regCount, aReg + 1)
				compileExpr(ctx, a, aReg)
			end
			ctx.regCount = math.max(ctx.regCount, argBase + #node.args + 1)
			ctx.chunk:call(dst, #node.args + 1, nresults)
		else
			compileExpr(ctx, node.prefix, dst)
			local argBase = dst + 1
			for i, a in ipairs(node.args) do
				local aReg = argBase + i - 1
				ctx.regCount = math.max(ctx.regCount, aReg + 1)
				compileExpr(ctx, a, aReg)
			end
			ctx.regCount = math.max(ctx.regCount, argBase + #node.args)
			ctx.chunk:call(dst, #node.args, nresults)
		end
	elseif t == "func" then
		local subChunk = compileChunk(node.body, node.params, node.vararg, ctx, node.varargName)
		ctx.constCount = ctx.constCount + 1
		local fidx = ctx.constCount
		ctx.chunk.constants[fidx] = subChunk
		ctx.chunk:closure(dst, fidx)
		-- If inside a loop, close captured upvalues immediately so each
		-- iteration's closure snapshots the current value, not a shared ref.
		if #ctx.loopStack > 0 then
			for _, desc in ipairs(subChunk.upvalues) do
				if desc > 0 then
					ctx.chunk:closeUpval(desc)
				end
			end
		end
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
		-- Prevent shadowing of const variables from outer scopes.
		for _, name in ipairs(names) do
			if ctx.constLocals[name] then
				error("cannot declare '" .. name .. "' - shadows a const variable")
			end
		end
		local regs = allocLocals(ctx, names)
		if stmt.isConst then
			for _, name in ipairs(names) do
				ctx.constLocals[name] = true
			end
		end
		if #stmt.exprs > 0 then
			local remaining = #regs - #stmt.exprs + 1
			local n = #stmt.exprs
			local lastWasMulti = false
			for i, e in ipairs(stmt.exprs) do
				if i <= #regs then
					local nresults = isMultiCall(i, n, remaining, e) and remaining or 1
					if nresults > 1 then lastWasMulti = true end
					compileExpr(ctx, e, regs[i], nresults)
				else
					compileExpr(ctx, e, allocReg(ctx))
				end
			end
			if not lastWasMulti then
				for i = #stmt.exprs + 1, #regs do
					ctx.chunk:loadNil(regs[i], 1)
				end
			end
		end
	elseif t == "assign" then
		if stmt.compound then
			local op = stmt.compound
			local rhsReg = allocReg(ctx)
			compileExpr(ctx, stmt.exprs[1], rhsReg)
			for _, v in ipairs(stmt.vars) do
				if v.type ~= "ident" then
					error("compound assign to complex LHS not yet supported")
				end
				if ctx.constLocals[v.value] then
					error("cannot assign to const variable '" .. v.value .. "'")
				end
				local reg = resolveLocal(ctx, v.value)
				if not reg then
					error("compound assign to non-local not yet supported")
				end
				if op == ".." then
					ctx.chunk:concat(reg, reg, rhsReg)
				else
					local bo = BINOPS[op]
					local a, b = reg, rhsReg
					if bo.flip then a, b = b, reg end
					ctx.chunk[bo.fn](ctx.chunk, reg, a, b)
					if bo.invert then ctx.chunk:logicalNot(reg, reg) end
				end
			end
			return
		end
		local remaining = #stmt.vars - #stmt.exprs + 1
		local n = #stmt.exprs
		local rhsRegs = {}
		for i, e in ipairs(stmt.exprs) do
			local tmp = allocReg(ctx)
			local nresults = isMultiCall(i, n, remaining, e) and remaining or 1
			compileExpr(ctx, e, tmp, nresults)
			if nresults > 1 then
				for j = 1, nresults do rhsRegs[#rhsRegs + 1] = tmp + j - 1 end
			else
				rhsRegs[#rhsRegs + 1] = tmp
			end
		end
		for i, v in ipairs(stmt.vars) do
			local valReg = i <= #rhsRegs and rhsRegs[i]
			if v.type == "ident" then
				if ctx.constLocals[v.value] then
					error("cannot assign to const variable '" .. v.value .. "'")
				end
				local reg = resolveLocal(ctx, v.value)
				if reg then
					if valReg then ctx.chunk:move(reg, valReg) else ctx.chunk:loadNil(reg, 1) end
				else
					local uvIdx = resolveOuter(ctx, v.value)
					if uvIdx then
						if valReg then
							ctx.chunk:setUpval(uvIdx, valReg)
						else
							local tmp = allocReg(ctx)
							ctx.chunk:loadNil(tmp, 1)
							ctx.chunk:setUpval(uvIdx, tmp)
						end
					else
						-- Global
						local keyIdx = constIdx(ctx, v.value)
						if valReg then
							ctx.chunk:setField(ENV_REG, keyIdx, valReg)
						else
							local tmp = allocReg(ctx)
							ctx.chunk:loadNil(tmp, 1)
							ctx.chunk:setField(ENV_REG, keyIdx, tmp)
						end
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

		ctx.loopStack[#ctx.loopStack + 1] = { cont = labelStart, end_ = labelEnd }
		defineLabel(ctx, labelStart)
		local condReg = allocReg(ctx)
		compileExpr(ctx, stmt.cond, condReg)
		jumpIfFalseTo(ctx, condReg, labelEnd)
		ctx.chunk:closeUpval(1)
		compileStmt(ctx, stmt.body)
		jumpTo(ctx, labelStart)
		defineLabel(ctx, labelEnd)
		ctx.loopStack[#ctx.loopStack] = nil
	elseif t == "repeat" then
		local labelStart = "repeat_start_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "repeat_end_" .. tostring(#ctx.chunk.ops)

		ctx.loopStack[#ctx.loopStack + 1] = { cont = labelStart, end_ = labelEnd }
		defineLabel(ctx, labelStart)
		ctx.chunk:closeUpval(1)
		compileStmt(ctx, stmt.body)
		local condReg = allocReg(ctx)
		compileExpr(ctx, stmt.cond, condReg)
		jumpIfFalseTo(ctx, condReg, labelStart)
		defineLabel(ctx, labelEnd)
		ctx.loopStack[#ctx.loopStack] = nil
	elseif t == "return" then
		local n = #stmt.exprs
		if n == 0 then
			ctx.chunk:loadNil(1, 1)
			ctx.chunk:ret(1, 1)
		elseif n == 1 and stmt.exprs[1].type == "call" then
			local base = allocReg(ctx)
			compileExpr(ctx, stmt.exprs[1], base)
			ctx.chunk:ret(base, MULTIRET)
		elseif n == 1 and stmt.exprs[1].type == "vararg" then
			local base = allocReg(ctx)
			ctx.chunk:vararg(base, VARARG_ALL)
			ctx.chunk:ret(base, MULTIRET)
		elseif n > 0 and stmt.exprs[n].type == "vararg" then
			local base = allocReg(ctx)
			local fixed = n - 1
			for i = 1, fixed do
				local reg = base + i - 1
				ctx.regCount = math.max(ctx.regCount, reg + 1)
				compileExpr(ctx, stmt.exprs[i], reg)
			end
			ctx.chunk:vararg(base + fixed, VARARG_ALL, fixed)
			ctx.chunk:ret(base, MULTIRET)
		else
			local base = allocReg(ctx)
			for i, e in ipairs(stmt.exprs) do
				local reg = base + i - 1
				if reg >= ctx.regCount then ctx.regCount = reg + 1 end
				compileExpr(ctx, e, reg)
			end
			ctx.chunk:ret(base, n)
		end
	elseif t == "break" then
		ctx.chunk:closeUpval(1)
		jumpTo(ctx, ctx.loopStack[#ctx.loopStack].end_)
	elseif t == "continue" then
		ctx.chunk:closeUpval(1)
		jumpTo(ctx, ctx.loopStack[#ctx.loopStack].cont)
	elseif t == "goto" then
		jumpTo(ctx, stmt.label)
	elseif t == "label" then
		defineLabel(ctx, stmt.label)
	elseif t == "ifor" then
		local labelStart = "for_start_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "for_end_" .. tostring(#ctx.chunk.ops)

		ctx.loopStack[#ctx.loopStack + 1] = { cont = labelStart, end_ = labelEnd }

		-- Prevent shadowing of const variables.
		for _, name in ipairs(stmt.idents) do
			if ctx.constLocals[name] then
				error("cannot declare '" .. name .. "' - shadows a const variable")
			end
		end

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
		ctx.chunk:lessThan(stepNegReg, stepReg, zeroReg)

		local labelPosCheck = "for_pos_" .. tostring(#ctx.chunk.ops)
		local labelBody = "for_body_" .. tostring(#ctx.chunk.ops + 1)
		jumpIfFalseTo(ctx, stepNegReg, labelPosCheck)

		-- Negative step: exit when i < fin
		ctx.chunk:lessThan(cmpReg, iterReg, finReg)
		ctx.chunk:logicalNot(cmpReg, cmpReg)
		jumpIfFalseTo(ctx, cmpReg, labelEnd)
		jumpTo(ctx, labelBody)

		-- Positive step: exit when i > fin
		defineLabel(ctx, labelPosCheck)
		ctx.chunk:lessThan(cmpReg, finReg, iterReg)
		ctx.chunk:logicalNot(cmpReg, cmpReg)
		jumpIfFalseTo(ctx, cmpReg, labelEnd)

		defineLabel(ctx, labelBody)

		compileStmt(ctx, stmt.body)

		-- Close the loop variable upval so each iteration creates a fresh capture.
		ctx.chunk:closeUpval(iterReg)

		ctx.chunk:add(iterReg, iterReg, stepReg)
		jumpTo(ctx, labelStart)
		defineLabel(ctx, labelEnd)
		ctx.loopStack[#ctx.loopStack] = nil
	elseif t == "tfor" then
		local labelStart = "tfor_start_" .. tostring(#ctx.chunk.ops)
		local labelBody = "tfor_body_" .. tostring(#ctx.chunk.ops)
		local labelEnd = "tfor_end_" .. tostring(#ctx.chunk.ops)

		ctx.loopStack[#ctx.loopStack + 1] = { cont = labelStart, end_ = labelEnd }

			-- Evaluate expression list: for vars in f, s, var do ...
		-- f=iterator, s=state, var=initial control variable
		local nExprs = #stmt.exprs
		local base = allocReg(ctx)
		ctx.regCount = math.max(ctx.regCount, base + 3)

		-- Pre-initialize the three iterator slots to nil so missing
		-- expression-list values are nil.
		ctx.chunk:loadNil(base, 3)

		local remaining = 3 - nExprs + 1
		for i, e in ipairs(stmt.exprs) do
			local reg = base + i - 1
			local nresults = isMultiCall(i, nExprs, remaining, e) and remaining or 1
			ctx.regCount = math.max(ctx.regCount, reg + nresults)
			compileExpr(ctx, e, reg, nresults)
			if nresults > 1 then
				remaining = remaining - (nresults - 1)
			end
		end

		-- Loop variables as locals at base+3 .. base+2+nvars
		local nvars = #stmt.idents
		ctx.regCount = math.max(ctx.regCount, base + 3 + nvars)

		local names = {}
		for _, ident in ipairs(stmt.idents) do
			names[#names + 1] = ident
		end

		enterScope(ctx)
		for i, name in ipairs(names) do
			-- Prevent shadowing of const variables.
			if ctx.constLocals[name] then
				error("cannot declare '" .. name .. "' - shadows a const variable")
			end
			local reg = base + 2 + i
			if #ctx.scopeStack > 0 then
				local frame = ctx.scopeStack[#ctx.scopeStack]
				local old = ctx.locals[name]
				if old and not frame.prev[name] then
					frame.prev[name] = old
				end
				-- Save const status of shadowed outer variable.
				if ctx.constLocals[name] and not frame.prevConst[name] then
					frame.prevConst[name] = true
					ctx.constLocals[name] = nil
				end
			end
			ctx.locals[name] = reg
		end
		if #ctx.scopeStack > 0 then
			ctx.scopeStack[#ctx.scopeStack].decls[#ctx.scopeStack[#ctx.scopeStack].decls + 1] = names
		end

		-- Jump to TFORCALL (skip body on first entry)
		jumpTo(ctx, labelBody)

		-- labelStart: body re-entry point (after successful TFORLOOP)
		defineLabel(ctx, labelStart)

		-- Compile loop body
		compileStmt(ctx, stmt.body)

		-- Close loop variable upvalues so closures inside capture per-iteration values
		for i = 1, nvars do
			ctx.chunk:closeUpval(base + 2 + i)
		end

		-- labelBody: TFORCALL to request the next batch of values
		defineLabel(ctx, labelBody)
		ctx.chunk:tforCall(base, nvars)

		-- TFORLOOP with direct offset: jump back to body if first result non-nil
		local tforLoopPc = patchPos(ctx) + 1
		local targetPc = ctx.labels[labelStart]
		ctx.chunk:tforLoop(base, targetPc - tforLoopPc - 1)

		exitScope(ctx)

		defineLabel(ctx, labelEnd)
		ctx.loopStack[#ctx.loopStack] = nil
	elseif t == "call" then
		local funcReg = allocReg(ctx)
		compileExpr(ctx, stmt, funcReg)
	end
end

---@param node Node
---@param params? string[]  function parameter names
---@param vararg? boolean    whether the function accepts varargs
---@param outerCtx? lj.Codegen.Context  enclosing scope for upvalue resolution
---@return lj.Proto?
compileChunk = function(node, params, vararg, outerCtx, varargName)
	assert(node.type == "block", "codegen root must be a block")
	-- Empty top-level programs return nil, but functions always produce a chunk.
	if #node.body == 0 and params == nil then
		return nil
	end

	local chunk = Proto.new()
	chunk.numParams = params and #params or 0
	chunk.hasVararg = vararg or false
	chunk.upvalues = {} -- list: positive=outer reg, negative=outer uv index
	local ctx = makeContext(chunk)
	ctx.outerCtx = outerCtx
	ctx.capturedRegs = {} -- reg -> true for locals captured by inner functions
	ctx.uvMap = {}     -- name -> uvIdx for locals captured as upvalues

	if params then
		for i, name in ipairs(params) do
			ctx.locals[name] = i
		end
		ctx.regCount = #params + 1
		if vararg then
			ctx.regCount = math.max(ctx.regCount, VARARG_RESA)
		end
		if varargName then
			local vaReg = allocReg(ctx)
			ctx.locals[varargName] = vaReg
			ctx.constLocals[varargName] = true
			chunk.varargReg = vaReg
			chunk.varargName = varargName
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
