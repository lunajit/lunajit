local Proto      = require("lj.compiler.opcode")
local Op = Proto.Op

local ENV_REG    = 0
local MULTI      = -1
local PACK       = 0

local function makeContext(chunk)
	return {
		chunk = chunk,
		ci = {},
		constCount = 0,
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
		scopeStack = {},
		loopStack = {},
	}
end

local function enterScope(ctx)
	ctx.scopeStack[#ctx.scopeStack + 1] =
		{ regCount = ctx.regCount, liveTop = ctx.liveTop, decls = {}, prev = {}, prevConst = {} }
end

local function closeFrom(ctx, reg)
	if not ctx.capturedRegs then return end
	local found = false
	for r in pairs(ctx.capturedRegs) do
		if r >= reg then
			found = true
			ctx.capturedRegs[r] = nil
		end
	end
	if found then ctx.chunk:closeUpval(reg) end
end

local function exitScope(ctx)
	local frame = ctx.scopeStack[#ctx.scopeStack]
	ctx.scopeStack[#ctx.scopeStack] = nil

	closeFrom(ctx, frame.regCount)

	for name, prevReg in pairs(frame.prev) do
		ctx.locals[name] = prevReg
	end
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
	for name, _ in pairs(frame.prevConst) do
		ctx.constLocals[name] = true
	end
	ctx.regCount = frame.regCount
	ctx.liveTop = frame.liveTop
end

local function allocReg(ctx)
	local reg = ctx.regCount
	ctx.regCount = reg + 1
	if ctx.regCount > ctx.maxReg then ctx.maxReg = ctx.regCount end
	if reg > 250 then error("codegen: out of registers") end
	return reg
end

local function allocRegs(ctx, n)
	local base = ctx.regCount
	for _ = 1, n do allocReg(ctx) end
	return base
end

local function markReg(ctx)
	if ctx.regCount > ctx.maxReg then ctx.maxReg = ctx.regCount end
end

local function bindLocals(ctx, names, base)
	local frame = ctx.scopeStack[#ctx.scopeStack]
	for i, name in ipairs(names) do
		if frame then
			local old = ctx.locals[name]
			if old and not frame.prev[name] then
				frame.prev[name] = old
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

local function resolveOuter(ctx, name)
	if not ctx.outerCtx then return nil end
	if ctx.uvMap[name] then return ctx.uvMap[name] end

	local outerReg = ctx.outerCtx.locals[name]
	if outerReg then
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

	local outerUvIdx = ctx.outerCtx.uvMap[name]
	if outerUvIdx then
		local uvIdx = #ctx.chunk.upvalues + 1
		ctx.chunk.upvalues[uvIdx] = -outerUvIdx
		ctx.uvMap[name] = uvIdx
		return uvIdx
	end

	local innerUvIdx = resolveOuter(ctx.outerCtx, name)
	if innerUvIdx then
		local uvIdx = #ctx.chunk.upvalues + 1
		ctx.chunk.upvalues[uvIdx] = -innerUvIdx
		ctx.uvMap[name] = uvIdx
		return uvIdx
	end

	return nil
end

local function patchPos(ctx)
	return ctx.chunk.opCount
end

local function newLabel(ctx, kind)
	ctx.labelSeq = ctx.labelSeq + 1
	return "@" .. kind .. ctx.labelSeq
end

local function defineLabel(ctx, name)
	ctx.labels[name] = patchPos(ctx) + 1
end

local function jumpTo(ctx, name)
	ctx.chunk:jmp(0)
	local pos = patchPos(ctx)
	ctx.patches[name] = ctx.patches[name] or {}
	ctx.patches[name][#ctx.patches[name] + 1] = { pos = pos }
end

local function jumpIfFalseTo(ctx, cond, name)
	ctx.chunk:jmpIfFalse(cond, 0)
	local pos = patchPos(ctx)
	ctx.patches[name] = ctx.patches[name] or {}
	ctx.patches[name][#ctx.patches[name] + 1] = { pos = pos }
end

local function applyPatches(ctx)
	for name, patches in pairs(ctx.patches) do
		local target = ctx.labels[name]
		if target then
			for _, p in ipairs(patches) do
				local off = target - p.pos - 1
				if off < -32768 or off > 32767 then error("codegen: jump out of range") end
				ctx.chunk.ops[p.pos][3] = off
			end
		end
	end
	ctx.patches = {}
	ctx.labels = {}
end

local compileExpr
local compileChunk
local constOf
local NO_CONST = {}

local function flattenConcat(node, out)
	if node.type == ".." then
		flattenConcat(node.lhs, out)
		flattenConcat(node.rhs, out)
	else
		out[#out + 1] = node
	end
end

local function oddNumber(x)
	if x > 0 or x < 0 then return false end
	local r = 1 / x
	return not (r > 0 or r < 0) or r < 0
end

local function constIdx(ctx, value)
	local key = value
	if type(value) == "number" then
		if not (value > 0 or value < 0) then
			local r = 1 / value
			if not (r > 0 or r < 0) then key = "nan"
			elseif r < 0 then key = "-0.0" end
		end
	end
	local idx = ctx.ci[key]
	if not idx then
		ctx.constCount = ctx.constCount + 1
		idx = ctx.constCount
		ctx.chunk.constants[idx] = value
		ctx.ci[key] = idx
	end
	return idx
end

local function getField(ctx, dst, tbl, key)
	local k = constIdx(ctx, key)
	if k <= 255 then
		ctx.chunk:getFieldConst(dst, tbl, k)
	else
		local kReg = allocReg(ctx)
		ctx.chunk:loadConstant(kReg, k)
		ctx.chunk:getTable(dst, tbl, kReg)
		ctx.regCount = kReg
	end
end

local function setField(ctx, tbl, key, val)
	local k = constIdx(ctx, key)
	if k <= 255 then
		ctx.chunk:setFieldConst(tbl, val, k)
	else
		local kReg = allocReg(ctx)
		ctx.chunk:loadConstant(kReg, k)
		ctx.chunk:setTable(tbl, kReg, val)
		ctx.regCount = kReg
	end
end

local function isConstKey(node)
	return (node.type == "string" or node.type == "number") and not node.paren
end

local function operandReg(ctx, node)
	if node.type == "ident" then
		local reg = resolveLocal(ctx, node.value)
		if reg then return reg end
	end
	local reg = allocReg(ctx)
	compileExpr(ctx, node, reg)
	return reg
end

local function isMulti(node)
	local t = node.type
	return (t == "call" or t == "vararg") and not node.paren
end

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
	getField(ctx, dst, ENV_REG, name)
end

local BINOPS = {
	["+"]  = { fn = "add",  kfn = "addK", commutative = true },
	["-"]  = { fn = "sub",  kfn = "subK" },
	["*"]  = { fn = "mul",  kfn = "mulK", commutative = true },
	["/"]  = { fn = "div" },
	["//"] = { fn = "idiv" },
	["%"]  = { fn = "mod", kfn = "modK" },
	["^"]  = { fn = "pow" },
	["|"]  = { fn = "bor" },
	["~"]  = { fn = "bxor" },
	["&"]  = { fn = "band" },
	["<<"] = { fn = "shl" },
	[">>"] = { fn = "shr" },
	["~>>"] = { fn = "sar" },
	[".."] = { fn = "concat" },
	["=="] = { fn = "equals" },
	["~="] = { fn = "equals", invert = true },
	["!="] = { fn = "equals", invert = true },
	["<"]  = { fn = "lessThan" },
	[">"]  = { fn = "lessThan", flip = true },
	["<="] = { fn = "lessEqual" },
	[">="] = { fn = "lessEqual", flip = true },
}

local DIRECT = {
	number = true, string = true, bool = true,
	vararg = true, ident = true, func = true,
	["not"] = true, unm = true, len = true, bnot = true,
	dot = true, index = true,
}
for t in pairs(BINOPS) do DIRECT[t] = true end

local function emitBinop(ctx, dst, a, b, bo)
	if bo.flip then a, b = b, a end
	ctx.chunk[bo.fn](ctx.chunk, dst, a, b)
	if bo.invert then ctx.chunk:logicalNot(dst, dst) end
end

local function plainLocalReg(ctx, node)
	if node.type ~= "ident" then return nil end
	local reg = resolveLocal(ctx, node.value)
	if reg and not (ctx.capturedRegs and ctx.capturedRegs[reg]) then return reg end
	return nil
end

local function operandValue(ctx, node)
	local reg = plainLocalReg(ctx, node)
	if reg then return reg end
	reg = allocReg(ctx)
	compileExpr(ctx, node, reg)
	return reg
end

local function compileBinaryOp(ctx, node, dst, bo)
	local save = ctx.regCount

	if bo.kfn then
		if bo.commutative then
			local cv = constOf(ctx, node.lhs)
			if cv ~= NO_CONST and cv ~= nil then
				local k = constIdx(ctx, cv)
				if k <= 255 then
					local bReg = plainLocalReg(ctx, node.rhs)
					if not bReg then
						bReg = allocReg(ctx)
						compileExpr(ctx, node.rhs, bReg)
					end
					ctx.chunk[bo.kfn](ctx.chunk, dst, bReg, k)
					ctx.regCount = save
					return
				end
			end
		end
		local cv = constOf(ctx, node.rhs)
		if cv ~= NO_CONST and cv ~= nil then
			local k = constIdx(ctx, cv)
			if k <= 255 then
				local aReg = plainLocalReg(ctx, node.lhs)
				if not aReg then
					aReg = dst
					if dst < save - 1 then aReg = allocReg(ctx) end
					compileExpr(ctx, node.lhs, aReg)
				end
				ctx.chunk[bo.kfn](ctx.chunk, dst, aReg, k)
				ctx.regCount = save
				return
			end
		end
	end

	local aReg = plainLocalReg(ctx, node.lhs)
	if not aReg then
		aReg = dst
		if dst < save - 1 then aReg = allocReg(ctx) end
		compileExpr(ctx, node.lhs, aReg)
	end
	local bReg = plainLocalReg(ctx, node.rhs)
	if not bReg then
		bReg = allocReg(ctx)
		compileExpr(ctx, node.rhs, bReg)
	end
	emitBinop(ctx, dst, aReg, bReg, bo)
	ctx.regCount = save
end

local function recordNames(ctx, node)
	if node.type ~= "table" then return nil end
	local fields = node.fields
	local n = #fields
	if n == 0 or n > 255 then return nil end
	for i = 1, n do
		if not fields[i].name then return nil end
	end
	if ctx.constCount + n > 255 then return nil end
	local first = ctx.constCount + 1
	for i = 1, n do
		ctx.constCount = ctx.constCount + 1
		ctx.chunk.constants[ctx.constCount] = fields[i].name
	end
	return first, n
end

local function emitCall(ctx, args, base, argBase, nres)
	local n = #args
	if n == 1 and argBase == base + 1 then
		local k, nf = recordNames(ctx, args[1])
		if k then
			local fields = args[1].fields
			for i = 1, nf do
				local reg = base + 1 + i
				ctx.regCount = reg + 1
				markReg(ctx)
				compileExpr(ctx, fields[i].value, reg, 1)
			end
			ctx.chunk:newRecord(base, nf, k)
			ctx.regCount = math.max(ctx.regCount, base + 2)
			markReg(ctx)
			ctx.chunk:call(base, 1, nres)
			return
		end
	end
	local nargs = (argBase - base - 1) + n
	for i, a in ipairs(args) do
		local reg = argBase + i - 1
		ctx.regCount = reg + 1
		markReg(ctx)
		if i == n and isMulti(a) then
			compileExpr(ctx, a, reg, MULTI)
			nargs = MULTI
		else
			compileExpr(ctx, a, reg, 1)
		end
	end
	ctx.regCount = math.max(ctx.regCount, base + 1)
	markReg(ctx)
	ctx.chunk:call(base, nargs, nres)
end

local function emitCallOn(ctx, node, base, recv, nres)
	local argBase = base + 1
	if node.method then
		local k = constIdx(ctx, node.method)
		ctx.regCount = math.max(ctx.regCount, base + 2)
		markReg(ctx)
		if k <= 255 then
			ctx.chunk:selfGet(base, recv, k)
		else
			getField(ctx, base, recv, node.method)
			ctx.chunk:move(base + 1, recv)
		end
		argBase = base + 2
	elseif recv then
		ctx.chunk:move(base, recv)
	end
	emitCall(ctx, node.args, base, argBase, nres)
end

local function compileCallAt(ctx, node, base, nres)
	ctx.regCount = math.max(ctx.regCount, base + 1)
	markReg(ctx)
	if node.method then
		local recv = plainLocalReg(ctx, node.prefix)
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
	if nres == 1 and dst < save - 1 then
		local base = allocReg(ctx)
		compileCallAt(ctx, node, base, 1)
		ctx.chunk:move(dst, base)
	else
		compileCallAt(ctx, node, dst, nres)
	end
	ctx.regCount = save
end

local function emitIsNil(ctx, dst, src)
	ctx.chunk:loadNil(dst)
	ctx.chunk:equals(dst, src, dst)
end

constOf = function(ctx, node)
	local t = node.type
	if t == "number" or t == "string" or t == "bool" then return node.value end
	if t == "nil" then return nil end
	if t == "ident" then
		local v = ctx.constVals[node.value]
		if v then return v end
		return NO_CONST
	end
	if t == "unm" then
		local v = constOf(ctx, node.rhs)
		if v == NO_CONST or type(v) ~= "number" then return NO_CONST end
		return -v
	end
	if t == "not" then
		local v = constOf(ctx, node.rhs)
		if v == NO_CONST then return NO_CONST end
		return not v
	end
	local bo = BINOPS[t]
	if not bo then return NO_CONST end
	local a, b = constOf(ctx, node.lhs), constOf(ctx, node.rhs)
	if a == NO_CONST or b == NO_CONST then return NO_CONST end
	local ta, tb = type(a), type(b)
	if t == ".." then
		if (ta == "string" or ta == "number") and (tb == "string" or tb == "number") then
			return a .. b
		end
		return NO_CONST
	end
	if t == "==" or t == "~=" then
		if ta == "number" and tb == "number" and (oddNumber(a) or oddNumber(b)) then
			return NO_CONST
		end
		if t == "==" then return a == b end
		return a ~= b
	end
	if t == "<" or t == "<=" or t == ">" or t == ">=" then
		if ta == tb and (ta == "number" or ta == "string") then
			if t == "<" then return a < b end
			if t == "<=" then return a <= b end
			if t == ">" then return a > b end
			return a >= b
		end
		return NO_CONST
	end
	if ta ~= "number" or tb ~= "number" then return NO_CONST end
	if t == "+" then return a + b end
	if t == "-" then return a - b end
	if t == "*" then return a * b end
	if t == "/" then return a / b end
	if t == "//" then return math.floor(a / b) end
	if t == "%" then return a % b end
	if t == "^" then return a ^ b end
	return NO_CONST   -- bitwise ops: folding would need lj's integer semantics
end

compileExpr = function(ctx, node, dst, nresults)
	nresults = nresults or 1
	local t = node.type

	if nresults == 1 then
		local cv = constOf(ctx, node)
		if cv ~= NO_CONST then
			if cv == nil then ctx.chunk:loadNil(dst)
			else ctx.chunk:loadConstant(dst, constIdx(ctx, cv)) end
			return
		end
	end

	if t == "number" or t == "string" then
		ctx.chunk:loadConstant(dst, constIdx(ctx, node.value))
	elseif t == "bool" then
		ctx.chunk:loadConstant(dst, constIdx(ctx, node.value))
	elseif t == "nil" then
		ctx.chunk:loadNil(dst)
	elseif t == "vararg" then
		ctx.chunk:vararg(dst, nresults)
	elseif t == "ident" then
		compileIdent(ctx, node, dst)
	elseif BINOPS[t] then
		compileBinaryOp(ctx, node, dst, BINOPS[t])
	elseif t == "not" or t == "unm" or t == "len" or t == "bnot" then
		local save = ctx.regCount
		local src = plainLocalReg(ctx, node.rhs)
		if not src then
			src = dst
			if dst < save - 1 then src = allocReg(ctx) end
			compileExpr(ctx, node.rhs, src)
		end
		local fn = t == "not" and "logicalNot" or t == "unm" and "unm" or t == "len" and "length" or "bnot"
		ctx.chunk[fn](ctx.chunk, dst, src)
		ctx.regCount = save
	elseif t == "?:" then
		local labelElse = newLabel(ctx, "tern_else")
		local labelEnd = newLabel(ctx, "tern_end")
		compileExpr(ctx, node.cond, dst)
		jumpIfFalseTo(ctx, dst, labelElse)
		compileExpr(ctx, node.consequent, dst)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelElse)
		compileExpr(ctx, node.alternate, dst)
		defineLabel(ctx, labelEnd)
	elseif t == "??" then
		local save = ctx.regCount
		local labelEnd = newLabel(ctx, "coalesce_end")
		compileExpr(ctx, node.lhs, dst)
		local cReg = allocReg(ctx)
		emitIsNil(ctx, cReg, dst)
		jumpIfFalseTo(ctx, cReg, labelEnd)
		compileExpr(ctx, node.rhs, dst)
		defineLabel(ctx, labelEnd)
		ctx.regCount = save
	elseif t == "safedot" or t == "safeindex" or t == "safecall" then
		local save = ctx.regCount
		local label = newLabel(ctx, "safe")
		local pReg = allocReg(ctx)
		compileExpr(ctx, node.prefix, pReg)
		local cReg = allocReg(ctx)
		emitIsNil(ctx, cReg, pReg)
		jumpIfFalseTo(ctx, cReg, label .. "_ok")
		ctx.regCount = cReg
		ctx.chunk:loadNil(dst)
		jumpTo(ctx, label .. "_end")
		defineLabel(ctx, label .. "_ok")
		if t == "safedot" then
			getField(ctx, dst, pReg, node.field)
		elseif t == "safeindex" then
			local kReg = allocReg(ctx)
			compileExpr(ctx, node.key, kReg)
			ctx.chunk:getTable(dst, pReg, kReg)
			ctx.regCount = kReg
		else
			local base = allocReg(ctx)
			emitCallOn(ctx, node, base, pReg, nresults)
			if base ~= dst then ctx.chunk:move(dst, base) end
		end
		defineLabel(ctx, label .. "_end")
		ctx.regCount = save
	elseif t == "and" then
		compileExpr(ctx, node.lhs, dst)
		local labelDone = newLabel(ctx, "and_done")
		jumpIfFalseTo(ctx, dst, labelDone)
		compileExpr(ctx, node.rhs, dst)
		defineLabel(ctx, labelDone)
	elseif t == "or" then
		compileExpr(ctx, node.lhs, dst)
		local labelRhs = newLabel(ctx, "or_rhs")
		local labelEnd = newLabel(ctx, "or_end")
		jumpIfFalseTo(ctx, dst, labelRhs)
		jumpTo(ctx, labelEnd)
		defineLabel(ctx, labelRhs)
		compileExpr(ctx, node.rhs, dst)
		defineLabel(ctx, labelEnd)
	elseif t == "table" then
		local save = ctx.regCount
		local tReg = dst
		if dst < save - 1 then tReg = allocReg(ctx) end
		local fields = node.fields
		local last = fields[#fields]

		local arrHint, hashHint = 0, 0
		for _, f in ipairs(fields) do
			if f.name or f.key then hashHint = hashHint + 1 else arrHint = arrHint + 1 end
		end
		ctx.chunk:newTableSized(tReg, arrHint, hashHint)

		local prefix = 0
		while prefix < #fields do
			local f = fields[prefix + 1]
			if f.name or f.key then break end
			if prefix + 1 == #fields and isMulti(f.value) then break end
			prefix = prefix + 1
		end
		if prefix >= 1 then
			local vBase = allocRegs(ctx, prefix)
			for j = 1, prefix do
				compileExpr(ctx, fields[j].value, vBase + j - 1)
			end
			ctx.chunk:setListK(tReg, vBase, prefix)
			ctx.regCount = vBase
		end

		local arrIdx = 1 + prefix
		for i, f in ipairs(fields) do
			if i <= prefix then goto nextField end
			local mark = ctx.regCount
			if f == last and not f.name and not f.key and isMulti(f.value) then
				local iReg = allocReg(ctx)
				ctx.chunk:loadConstant(iReg, constIdx(ctx, arrIdx))
				local vBase = allocReg(ctx)
				compileExpr(ctx, f.value, vBase, MULTI)
				ctx.chunk:setList(tReg, vBase, iReg)
			elseif f.name then
				setField(ctx, tReg, f.name, operandValue(ctx, f.value))
			else
				local kReg = allocReg(ctx)
				if f.key then
					compileExpr(ctx, f.key, kReg)
				else
					ctx.chunk:loadConstant(kReg, constIdx(ctx, arrIdx))
					arrIdx = arrIdx + 1
				end
				local vReg = allocReg(ctx)
				compileExpr(ctx, f.value, vReg)
				ctx.chunk:setTable(tReg, kReg, vReg)
			end
			ctx.regCount = mark
			::nextField::
		end
		if tReg ~= dst then ctx.chunk:move(dst, tReg) end
		ctx.regCount = save
	elseif t == "dot" then
		local save = ctx.regCount
		local tblReg = operandReg(ctx, node.prefix)
		getField(ctx, dst, tblReg, node.field)
		ctx.regCount = save
	elseif t == "index" then
		local save = ctx.regCount
		local tblReg = operandReg(ctx, node.prefix)
		if isConstKey(node.key) then
			getField(ctx, dst, tblReg, node.key.value)
		else
			local keyReg = operandReg(ctx, node.key)
			ctx.chunk:getTable(dst, tblReg, keyReg)
		end
		ctx.regCount = save
	elseif t == "call" then
		compileCall(ctx, node, dst, nresults)
	elseif t == "func" then
		local subChunk = compileChunk(node.body, node.params, node.vararg, ctx, node.varargName)
		ctx.constCount = ctx.constCount + 1
		local fidx = ctx.constCount
		ctx.chunk.constants[fidx] = subChunk
		ctx.chunk:closure(dst, fidx)
	else
		error("codegen: unsupported expression type: " .. tostring(t))
	end
end

local function compileExprList(ctx, exprs, base, want)
	local n = #exprs
	ctx.regCount = math.max(ctx.regCount, base + want)
	markReg(ctx)
	for i, e in ipairs(exprs) do
		if i > want then
			local tmp = allocReg(ctx)
			compileExpr(ctx, e, tmp)
			ctx.regCount = tmp
		else
			local reg = base + i - 1
			local nres = 1
			if i == n and want > n and isMulti(e) then nres = want - n + 1 end
			compileExpr(ctx, e, reg, nres)
			if nres > 1 then return end
		end
	end
	for i = n + 1, want do
		ctx.chunk:loadNil(base + i - 1)
	end
end

local compileStmt

local function resolvePos(ctx, offset)
	local starts = ctx.lineStarts
	if not starts then
		starts = { 1 }
		local src = ctx.src
		for i = 1, #src do
			if string.byte(src, i) == 10 then starts[#starts + 1] = i + 1 end
		end
		ctx.lineStarts = starts
	end
	local lo, hi = 1, #starts
	while lo < hi do
		local mid = math.floor((lo + hi) / 2)
		if starts[mid + 1] <= offset then lo = mid + 1 else hi = mid end
	end
	return lo, offset - starts[lo] + 1
end

local function compileStmts(ctx, block)
	for _, stmt in ipairs(block.body) do
		local save = math.max(ctx.regCount, ctx.liveTop)
		if stmt.span then
			ctx.chunk:mark(resolvePos(ctx, stmt.span[1]))
		end
		compileStmt(ctx, stmt)
		ctx.regCount = math.max(ctx.liveTop, math.min(save, ctx.regCount))
	end
end

local function compileBlock(ctx, block)
	enterScope(ctx)
	compileStmts(ctx, block)
	exitScope(ctx)
end

local function compileLocal(ctx, stmt)
	local names = {}
	for _, v in ipairs(stmt.vars) do
		names[#names + 1] = v.value
	end
	for _, name in ipairs(names) do
		if ctx.constLocals[name] then
			error("cannot declare '" .. name .. "' - shadows a const variable")
		end
	end

	local base = allocRegs(ctx, #names)
	if stmt.recursive then bindLocals(ctx, names, base) end

	if #stmt.exprs > 0 then
		compileExprList(ctx, stmt.exprs, base, #names)
	else
		for i = 1, #names do ctx.chunk:loadNil(base + i - 1) end
	end

	if not stmt.recursive then bindLocals(ctx, names, base) end
	if stmt.isConst then
		for i, name in ipairs(names) do
			ctx.constLocals[name] = true
			if stmt.exprs and stmt.exprs[i] then
				local cv = constOf(ctx, stmt.exprs[i])
				if cv ~= NO_CONST and cv ~= nil then ctx.constVals[name] = cv end
			end
		end
	end
end

local function compileStore(ctx, v, valReg)
	if v.type == "ident" then
		if ctx.constLocals[v.value] or ctx.loopConsts[v.value] then
			error("cannot assign to const variable '" .. v.value .. "'")
		end
		local reg = resolveLocal(ctx, v.value)
		if reg then
			ctx.chunk:move(reg, valReg)
			return
		end
		local uvIdx = resolveOuter(ctx, v.value)
		if uvIdx then
			ctx.chunk:setUpval(uvIdx, valReg)
		else
			setField(ctx, ENV_REG, v.value, valReg)
		end
	elseif v.type == "dot" then
		local save = ctx.regCount
		local tblReg = operandReg(ctx, v.prefix)
		setField(ctx, tblReg, v.field, valReg)
		ctx.regCount = save
	elseif v.type == "index" then
		local save = ctx.regCount
		local tblReg = operandReg(ctx, v.prefix)
		if isConstKey(v.key) then
			setField(ctx, tblReg, v.key.value, valReg)
		else
			local keyReg = operandReg(ctx, v.key)
			ctx.chunk:setTable(tblReg, keyReg, valReg)
		end
		ctx.regCount = save
	else
		error("codegen: cannot assign to " .. tostring(v.type))
	end
end

local function compileAssign(ctx, stmt)
	if stmt.compound then
		local bo = BINOPS[stmt.compound]
		if not bo then error("codegen: unsupported compound operator " .. stmt.compound) end
		local save = ctx.regCount
		local rhsReg = allocReg(ctx)
		compileExpr(ctx, stmt.exprs[1], rhsReg)
		for _, v in ipairs(stmt.vars) do
			if v.type == "ident" and (ctx.constLocals[v.value] or ctx.loopConsts[v.value]) then
				error("cannot assign to const variable '" .. v.value .. "'")
			end
			local reg = v.type == "ident" and resolveLocal(ctx, v.value)
			if reg then
				emitBinop(ctx, reg, reg, rhsReg, bo)
			else
				local cur = allocReg(ctx)
				compileExpr(ctx, v, cur)
				emitBinop(ctx, cur, cur, rhsReg, bo)
				compileStore(ctx, v, cur)
				ctx.regCount = cur
			end
		end
		ctx.regCount = save
		return
	end

	local save = ctx.regCount
	local n = #stmt.vars
	if n == 1 and #stmt.exprs == 1 and DIRECT[stmt.exprs[1].type] then
		local v = stmt.vars[1]
		if v.type == "ident" and ctx.constLocals[v.value] then
			error("cannot assign to const variable '" .. v.value .. "'")
		end
		local reg = v.type == "ident" and plainLocalReg(ctx, v)
		if reg then
			compileExpr(ctx, stmt.exprs[1], reg, 1)
			ctx.regCount = save
			return
		end
	end
	local base = allocRegs(ctx, n)
	compileExprList(ctx, stmt.exprs, base, n)
	for i, v in ipairs(stmt.vars) do
		compileStore(ctx, v, base + i - 1)
	end
	ctx.regCount = save
end

local WRITES_A = {}
for _, op in ipairs({
	Op.MOVE, Op.LOADK, Op.GETTAB, Op.GETFIELD, Op.SELF, Op.NEWTAB, Op.LEN,
	Op.NOT, Op.UNM, Op.BNOT,
	Op.ADD, Op.SUB, Op.MUL, Op.DIV, Op.IDIV, Op.MOD, Op.POW,
	Op.ADDK, Op.SUBK, Op.MULK, Op.MODK,
	Op.BAND, Op.BOR, Op.BXOR, Op.SHL, Op.SHR, Op.SAR,
	Op.CONCAT, Op.EQ, Op.LT, Op.LE,
	Op.CLOSURE, Op.GETUPV,
}) do WRITES_A[op] = true end

local function opWritesReg(ins, r)
	local op, a = ins[1], ins[2]
	if op == Op.CALL or op == Op.VARARG then return true end
	if op == Op.FPREP then return r >= a and r <= a + 2 end
	if op == Op.SELF then return r == a or r == a + 1 end
	return WRITES_A[op] and a == r
end

local function compileNumericFor(ctx, stmt)
	local labelStart = newLabel(ctx, "for_start")
	local labelEnd = newLabel(ctx, "for_end")
	local labelCont = newLabel(ctx, "for_cont")

	for _, name in ipairs(stmt.idents) do
		if ctx.constLocals[name] then
			error("cannot declare '" .. name .. "' - shadows a const variable")
		end
	end

	enterScope(ctx)
	ctx.loopStack[#ctx.loopStack + 1] = { cont = labelCont, end_ = labelEnd, base = ctx.regCount }

	local iterReg = allocReg(ctx)
	local finReg = allocReg(ctx)
	local stepReg = allocReg(ctx)
	compileExpr(ctx, stmt.start, iterReg)
	compileExpr(ctx, stmt.finish, finReg)
	if stmt.step then
		compileExpr(ctx, stmt.step, stepReg)
	else
		ctx.chunk:loadConstant(stepReg, constIdx(ctx, 1))
	end
	bindLocals(ctx, { stmt.idents[1] }, iterReg)
	ctx.loopConsts[stmt.idents[1]] = true
	ctx.liveTop = ctx.regCount

	ctx.chunk:fprep(iterReg, 0)
	local fprepIdx = ctx.chunk.opCount
	do
		local pos = patchPos(ctx)
		ctx.patches[labelEnd] = ctx.patches[labelEnd] or {}
		ctx.patches[labelEnd][#ctx.patches[labelEnd] + 1] = { pos = pos }
	end

	defineLabel(ctx, labelStart)
	compileStmt(ctx, stmt.body)

	defineLabel(ctx, labelCont)
	if ctx.capturedRegs and ctx.capturedRegs[iterReg] then
		ctx.chunk:closeUpval(iterReg)
	end
	local safe = true
	for j = fprepIdx + 1, ctx.chunk.opCount do
		if opWritesReg(ctx.chunk.ops[j], iterReg)
		   or opWritesReg(ctx.chunk.ops[j], finReg)
		   or opWritesReg(ctx.chunk.ops[j], stepReg) then
			safe = false
			break
		end
	end
	if safe then ctx.chunk:ffloop(iterReg, 0) else ctx.chunk:floop(iterReg, 0) end
	do
		local pos = patchPos(ctx)
		ctx.patches[labelStart] = ctx.patches[labelStart] or {}
		ctx.patches[labelStart][#ctx.patches[labelStart] + 1] = { pos = pos }
	end
	defineLabel(ctx, labelEnd)

	ctx.loopStack[#ctx.loopStack] = nil
	exitScope(ctx)
end

local function compileGenericFor(ctx, stmt)
	local labelStart = newLabel(ctx, "tfor_start")
	local labelCont = newLabel(ctx, "tfor_cont")
	local labelEnd = newLabel(ctx, "tfor_end")

	for _, name in ipairs(stmt.idents) do
		if ctx.constLocals[name] then
			error("cannot declare '" .. name .. "' - shadows a const variable")
		end
	end

	enterScope(ctx)
	ctx.loopStack[#ctx.loopStack + 1] = { cont = labelCont, end_ = labelEnd, base = ctx.regCount }

	local base = allocRegs(ctx, 3)
	compileExprList(ctx, stmt.exprs, base, 3)
	ctx.regCount = base + 3
	markReg(ctx)

	local nvars = #stmt.idents
	local varBase = allocRegs(ctx, nvars)
	bindLocals(ctx, stmt.idents, varBase)
	for _, name in ipairs(stmt.idents) do
		ctx.loopConsts[name] = true
	end

	local callBase = allocRegs(ctx, math.max(nvars, 3))
	local nilReg = allocReg(ctx)
	ctx.liveTop = ctx.regCount

	defineLabel(ctx, labelStart)
	ctx.chunk:move(callBase, base)
	ctx.chunk:move(callBase + 1, base + 1)
	ctx.chunk:move(callBase + 2, base + 2)
	ctx.chunk:call(callBase, 2, nvars)
	ctx.chunk:loadNil(nilReg)
	ctx.chunk:equals(nilReg, callBase, nilReg)
	ctx.chunk:logicalNot(nilReg, nilReg)
	jumpIfFalseTo(ctx, nilReg, labelEnd)
	ctx.chunk:move(base + 2, callBase)
	for i = 1, nvars do
		ctx.chunk:move(varBase + i - 1, callBase + i - 1)
	end

	compileStmt(ctx, stmt.body)

	defineLabel(ctx, labelCont)
	closeFrom(ctx, varBase)
	jumpTo(ctx, labelStart)
	defineLabel(ctx, labelEnd)

	ctx.loopStack[#ctx.loopStack] = nil
	exitScope(ctx)
end

local function compileReturn(ctx, stmt)
	local n = #stmt.exprs
	if n == 0 then
		ctx.chunk:ret(0, 0)
		return
	end
	local save = ctx.regCount
	local base = allocRegs(ctx, n)
	local count = n
	for i, e in ipairs(stmt.exprs) do
		local reg = base + i - 1
		ctx.regCount = math.max(ctx.regCount, reg + 1)
		markReg(ctx)
		if i == n and isMulti(e) then
			compileExpr(ctx, e, reg, MULTI)
			count = MULTI
		else
			compileExpr(ctx, e, reg, 1)
		end
	end
	ctx.chunk:ret(base, count)
	ctx.regCount = save
end

compileStmt = function(ctx, stmt)
	local t = stmt.type

	if t == "block" then
		compileBlock(ctx, stmt)
	elseif t == "local" then
		compileLocal(ctx, stmt)
	elseif t == "assign" then
		compileAssign(ctx, stmt)
	elseif t == "if" then
		local labelEnd = newLabel(ctx, "if_end")
		local labelNext = newLabel(ctx, "if_next")

		local save = ctx.regCount
		local condReg = operandValue(ctx, stmt.cond)
		ctx.regCount = save
		jumpIfFalseTo(ctx, condReg, labelNext)
		compileStmt(ctx, stmt.body)
		local function bodyReturns(block)
			local b = block.body
			return #b > 0 and b[#b].type == "return"
		end
		if not bodyReturns(stmt.body) then jumpTo(ctx, labelEnd) end

		for _, eif in ipairs(stmt.elseifs) do
			defineLabel(ctx, labelNext)
			labelNext = newLabel(ctx, "if_next")
			if eif.cond then
				local save = ctx.regCount
				local cReg = operandValue(ctx, eif.cond)
				ctx.regCount = save
				jumpIfFalseTo(ctx, cReg, labelNext)
			end
			compileStmt(ctx, eif.body)
			if eif.cond and not bodyReturns(eif.body) then
				jumpTo(ctx, labelEnd)
			end
		end
		defineLabel(ctx, labelNext)
		defineLabel(ctx, labelEnd)
	elseif t == "while" then
		local labelStart = newLabel(ctx, "while_start")
		local labelEnd = newLabel(ctx, "while_end")

		ctx.loopStack[#ctx.loopStack + 1] = { cont = labelStart, end_ = labelEnd, base = ctx.regCount }
		defineLabel(ctx, labelStart)
		local save = ctx.regCount
		local condReg = operandValue(ctx, stmt.cond)
		ctx.regCount = save
		jumpIfFalseTo(ctx, condReg, labelEnd)
		compileStmt(ctx, stmt.body)
		jumpTo(ctx, labelStart)
		defineLabel(ctx, labelEnd)
		ctx.loopStack[#ctx.loopStack] = nil
	elseif t == "repeat" then
		local labelStart = newLabel(ctx, "repeat_start")
		local labelCont = newLabel(ctx, "repeat_cont")
		local labelEnd = newLabel(ctx, "repeat_end")

		enterScope(ctx)
		local base = ctx.regCount
		ctx.loopStack[#ctx.loopStack + 1] = { cont = labelCont, end_ = labelEnd, base = base }
		defineLabel(ctx, labelStart)
		compileStmts(ctx, stmt.body)
		defineLabel(ctx, labelCont)
		local save = ctx.regCount
		local condReg = operandValue(ctx, stmt.cond)
		ctx.regCount = save
		closeFrom(ctx, base)
		jumpIfFalseTo(ctx, condReg, labelStart)
		defineLabel(ctx, labelEnd)
		ctx.loopStack[#ctx.loopStack] = nil
		exitScope(ctx)
	elseif t == "return" then
		compileReturn(ctx, stmt)
	elseif t == "break" or t == "continue" then
		local loop = ctx.loopStack[#ctx.loopStack]
		if not loop then error("codegen: '" .. t .. "' outside of a loop") end
		closeFrom(ctx, loop.base)
		jumpTo(ctx, t == "break" and loop.end_ or loop.cont)
	elseif t == "goto" then
		jumpTo(ctx, stmt.label)
	elseif t == "label" then
		defineLabel(ctx, stmt.label)
	elseif t == "ifor" then
		compileNumericFor(ctx, stmt)
	elseif t == "tfor" then
		compileGenericFor(ctx, stmt)
	elseif t == "call" or t == "safecall" then
		local save = ctx.regCount
		local base = allocReg(ctx)
		compileExpr(ctx, stmt, base, 0)
		ctx.regCount = save
	end
end

compileChunk = function(node, params, vararg, outerCtx, varargName)
	assert(node.type == "block", "codegen root must be a block")
	if #node.body == 0 and params == nil then
		return nil
	end

	local chunk = Proto.new()
	chunk.numParams = params and #params or 0
	chunk.hasVararg = vararg or false
	chunk.upvalues = {} -- list: positive=outer reg, negative=outer uv index
	local ctx = makeContext(chunk)
	ctx.outerCtx = outerCtx
	ctx.src = outerCtx and outerCtx.src or node.src or ""
	ctx.capturedRegs = {} -- reg -> true for locals captured by inner functions
	ctx.uvMap = {}        -- name -> uvIdx for locals captured as upvalues

	if params then
		for i, name in ipairs(params) do
			ctx.locals[name] = i
		end
		ctx.regCount = #params + 1
		markReg(ctx)
		ctx.liveTop = ctx.regCount
		if varargName then
			local vaReg = allocReg(ctx)
			ctx.chunk:vararg(vaReg, PACK)
			ctx.locals[varargName] = vaReg
			ctx.constLocals[varargName] = true
			ctx.liveTop = ctx.regCount
		end
	end

	compileBlock(ctx, node)

	chunk:ret(0, 0)

	chunk.numRegs = ctx.maxReg

	applyPatches(ctx)

	return chunk
end

return compileChunk
