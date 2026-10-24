local Proto = require("lj.compiler.opcode")
local Op = Proto.Op

--- Register holding the environment table.
local ENV_REG = 0
--- A wanted value count of "as many as there are".
local MULTI = -1
--- A wanted vararg count of "pack them into a table".
local PACK = 0
--- Sentinel for "not a compile-time constant": a folded value may itself be
--- nil, so absence cannot be the signal.
local NO_CONST = {}

---@class lj.Codegen.Context
---@field chunk lj.Proto
---@field constantIndexes table<any, number>
---@field constantCount number
---@field locals table<string, number>
---@field constLocals table<string, true>
---@field regCount number  first free register
---@field liveTop number   first register above every named local currently in scope
---@field labels table<string, number>
---@field patches table<string, {pos:number}[]>
---@field scopeStack {regCount:number, liveTop:number, decls:string[][], prev:table<string,number>, prevConst:table<string,true>}[]
---@field loopStack {cont:string, end_:string, base:number}[]
---@field outerCtx? lj.Codegen.Context
---@field capturedRegs? table<number, boolean>
---@field uvMap? table<string, number>
local function makeContext(chunk)
	return {
		chunk = chunk,
		constantIndexes = {},
		constantCount = 0,
		constants = {},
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

--- Emit a CLOSE if any local at or above `reg` was captured by a closure.
--- CLOSE takes the lowest register to close; everything above it goes too.
local function closeFrom(ctx, reg)
	if not ctx.capturedRegs then return end
	local found = false
	for capturedReg in pairs(ctx.capturedRegs) do
		if capturedReg >= reg then
			found = true
			ctx.capturedRegs[capturedReg] = nil
		end
	end
	if found then ctx.chunk:closeUpval(reg) end
end

local function exitScope(ctx)
	local frame = ctx.scopeStack[#ctx.scopeStack]
	ctx.scopeStack[#ctx.scopeStack] = nil

	closeFrom(ctx, frame.regCount)

	for name, outerReg in pairs(frame.prev) do
		ctx.locals[name] = outerReg
	end
	-- Unconditional: for-loop variables are marked const, so a shadowing scope
	-- can leave a stale entry behind.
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
	-- Re-mark shadowed outer consts.
	for name in pairs(frame.prevConst) do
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

local function allocRegs(ctx, count)
	local base = ctx.regCount
	for _ = 1, count do allocReg(ctx) end
	return base
end

--- After a direct regCount assignment: keep the high-water mark in sync.
local function markReg(ctx)
	if ctx.regCount > ctx.maxReg then ctx.maxReg = ctx.regCount end
end

--- A register to compile an expression into, given that `save` was the first
--- free register when the caller started.  `dst` is only safe when nothing
--- live sits above it; otherwise the expression gets a fresh register rather
--- than clobbering a local.
---@return number
local function scratchReg(ctx, dst, save)
	if dst < save - 1 then return allocReg(ctx) end
	return dst
end

--- Bind names to already-reserved consecutive registers starting at `base`.
--- Binding happens after the initializers are compiled, so `local x = x` sees
--- the outer x.
local function bindLocals(ctx, names, base)
	local frame = ctx.scopeStack[#ctx.scopeStack]
	for i, name in ipairs(names) do
		if frame then
			local outerReg = ctx.locals[name]
			if outerReg and not frame.prev[name] then
				frame.prev[name] = outerReg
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

--- The upvalue index `name` has in `ctx`, adding the entry to ctx.chunk.upvalues.
---@return number? upvalueIndex
local function resolveUpvalue(ctx, name)
	if not ctx.outerCtx then return nil end
	if ctx.uvMap[name] then return ctx.uvMap[name] end

	local outerReg = ctx.outerCtx.locals[name]
	if outerReg then
		for i, upvalueReg in ipairs(ctx.chunk.upvalues) do
			if upvalueReg == outerReg then
				ctx.uvMap[name] = i
				return i
			end
		end
		local upvalueIndex = #ctx.chunk.upvalues + 1
		ctx.chunk.upvalues[upvalueIndex] = outerReg
		ctx.uvMap[name] = upvalueIndex
		markCaptured(ctx.outerCtx, outerReg)
		return upvalueIndex
	end

	local outerUpvalueIndex = ctx.outerCtx.uvMap[name]
	if not outerUpvalueIndex then
		outerUpvalueIndex = resolveUpvalue(ctx.outerCtx, name)
		if not outerUpvalueIndex then return nil end
	end
	local upvalueIndex = #ctx.chunk.upvalues + 1
	ctx.chunk.upvalues[upvalueIndex] = -outerUpvalueIndex
	ctx.uvMap[name] = upvalueIndex
	return upvalueIndex
end

--- A fresh internal label.  The '@' prefix keeps these out of the namespace of
--- user-written goto labels.
local function newLabel(ctx, kind)
	ctx.labelSeq = ctx.labelSeq + 1
	return "@" .. kind .. ctx.labelSeq
end

local function defineLabel(ctx, name)
	ctx.labels[name] = ctx.chunk.opCount + 1
end

--- Queue a patch at the current end of the code, for a jump already emitted.
local function patchTo(ctx, name)
	local patches = ctx.patches[name]
	if not patches then
		patches = {}
		ctx.patches[name] = patches
	end
	patches[#patches + 1] = { pos = ctx.chunk.opCount }
end

local function jumpTo(ctx, name)
	ctx.chunk:jmp(0)
	patchTo(ctx, name)
end

local function jumpIfFalseTo(ctx, cond, name)
	ctx.chunk:jmpIfFalse(cond, 0)
	patchTo(ctx, name)
end

local function applyPatches(ctx)
	for name, patches in pairs(ctx.patches) do
		local target = ctx.labels[name]
		if target then
			for _, patch in ipairs(patches) do
				local offset = target - patch.pos - 1
				if offset < -32768 or offset > 32767 then error("codegen: jump out of range") end
				ctx.chunk.ops[patch.pos][3] = offset
			end
		end
	end
	ctx.patches = {}
	ctx.labels = {}
end

local compileExpr
local compileChunk
local constOf

--- True when `n` is a number lj's bit-equality == treats differently from
--- Lua's numeric ==: a NaN or a negative zero.
local function oddNumber(n)
	if n > 0 or n < 0 then return false end
	-- n is NaN or ±0.0, so 1/n is NaN, +inf or -inf.
	local reciprocal = 1 / n
	return not (reciprocal > 0 or reciprocal < 0) or reciprocal < 0
end

--- True for the node types that can yield any number of values.  A safe call is
--- not one: its short-circuit path produces exactly one value (nil).
local function isMultiValue(node)
	local nodeType = node.type
	return (nodeType == "call" or nodeType == "vararg") and not node.paren
end

local function constIdx(ctx, value)
	-- NaN keys are illegal and -0.0 collides with 0.0 as a table key, and
	-- constant folding can produce both.  The tests are numeric comparisons
	-- because lj's == compares raw Value bits (see oddNumber).
	local key = value
	if type(value) == "number" then
		if not (value > 0 or value < 0) then
			local reciprocal = 1 / value
			if not (reciprocal > 0 or reciprocal < 0) then key = "nan"
			elseif reciprocal < 0 then key = "-0.0" end
		end
	end
	local index = ctx.constantIndexes[key]
	if not index then
		index = ctx.constantCount + 1
		ctx.constantCount = index
		ctx.chunk.constants[index] = value
		ctx.constantIndexes[key] = index
	end
	return index
end

--- Intern `value` and return the scratch register holding it when its index
--- does not fit the opcodes' one-byte constant field.
---@return number? keyReg, number? index
local function constantReg(ctx, value)
	local index = constIdx(ctx, value)
	if index <= 255 then return nil, index end
	local keyReg = allocReg(ctx)
	ctx.chunk:loadConstant(keyReg, index)
	return keyReg, nil
end

--- R[dst] = R[tbl][key], where key is a compile-time constant.
local function getField(ctx, dst, tbl, key)
	local keyReg, index = constantReg(ctx, key)
	if keyReg then
		ctx.chunk:getTable(dst, tbl, keyReg)
		ctx.regCount = keyReg
	else
		ctx.chunk:getFieldConst(dst, tbl, index)
	end
end

--- R[tbl][key] = R[val], where key is a compile-time constant.
local function setField(ctx, tbl, key, val)
	local keyReg, index = constantReg(ctx, key)
	if keyReg then
		ctx.chunk:setTable(tbl, keyReg, val)
		ctx.regCount = keyReg
	else
		ctx.chunk:setFieldConst(tbl, val, index)
	end
end

--- A compile-time constant usable as a table key (string or number literal).
local function isConstKey(node)
	return (node.type == "string" or node.type == "number") and not node.paren
end

---@return number? reg, number? upvalueIndex
local function resolveName(ctx, name)
	local reg = resolveLocal(ctx, name)
	if reg then return reg end
	return nil, resolveUpvalue(ctx, name)
end

--- If `node` is a name bound to an uncaptured local, return its register.
--- Uncaptured locals cannot be written through a closure or a metamethod, so
--- the register can be read in place.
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

--- Binary-op AST type -> { Proto method, constant form, operand flags }.
--- `kfn` names the R[a] <op> K[k] form; ops with it also carry `commutative`
--- so a constant on the left still folds into the op.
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

--- The constant index of `node`, or nil when it is not a constant or the index
--- would not fit the opcode's byte field.
---@return number? index
local function constantIndex(ctx, node)
	local value = constOf(ctx, node)
	if value == NO_CONST or value == nil then return nil end
	local index = constIdx(ctx, value)
	if index > 255 then return nil end
	return index
end

local function compileBinaryOp(ctx, node, dst, binop)
	local save = ctx.regCount

	if binop.kfn then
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
				leftReg = scratchReg(ctx, dst, save)
				compileExpr(ctx, node.lhs, leftReg)
			end
			ctx.chunk[binop.kfn](ctx.chunk, dst, leftReg, index)
			ctx.regCount = save
			return
		end
	end

	local aReg = plainLocalReg(ctx, node.lhs)
	if not aReg then
		-- The result register may alias a live local, so the operand goes to a
		-- scratch register unless dst is already the top of the stack.
		aReg = scratchReg(ctx, dst, save)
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
		src = scratchReg(ctx, dst, save)
		compileExpr(ctx, node.rhs, src)
	end
	ctx.chunk[method](ctx.chunk, dst, src)
	ctx.regCount = save
end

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
	if ctx.constantCount + count > 255 then return nil end
	local firstIndex = ctx.constantCount + 1
	for i = 1, count do
		ctx.constantCount = ctx.constantCount + 1
		ctx.chunk.constants[ctx.constantCount] = fields[i].name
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

--- R[dst] = (R[src] == nil), using one scratch register.
local function emitIsNil(ctx, dst, src)
	ctx.chunk:loadNil(dst)
	ctx.chunk:equals(dst, src, dst)
end

constOf = function(ctx, node)
	local nodeType = node.type
	if nodeType == "number" or nodeType == "string" or nodeType == "bool" then return node.value end
	if nodeType == "nil" then return nil end
	if nodeType == "ident" then
		-- A const-declared local with a constant initializer (see compileLocal).
		local value = ctx.constVals[node.value]
		if value then return value end
		return NO_CONST
	end
	if nodeType == "unm" then
		local value = constOf(ctx, node.rhs)
		if value == NO_CONST or type(value) ~= "number" then return NO_CONST end
		return -value
	end
	if nodeType == "not" then
		local value = constOf(ctx, node.rhs)
		if value == NO_CONST then return NO_CONST end
		return not value
	end
	if not BINOPS[nodeType] then return NO_CONST end
	local a = constOf(ctx, node.lhs)
	local b = constOf(ctx, node.rhs)
	if a == NO_CONST or b == NO_CONST then return NO_CONST end
	local aType, bType = type(a), type(b)
	if nodeType == ".." then
		-- A number operand converts through the same toStr the VM uses.
		if (aType == "string" or aType == "number") and (bType == "string" or bType == "number") then
			return a .. b
		end
		return NO_CONST
	end
	if nodeType == "==" or nodeType == "~=" then
		-- Strings, booleans and nil compare identically either way.
		if aType == "number" and bType == "number" and (oddNumber(a) or oddNumber(b)) then
			return NO_CONST
		end
		if nodeType == "==" then return a == b end
		return a ~= b
	end
	if nodeType == "<" or nodeType == "<=" or nodeType == ">" or nodeType == ">=" then
		-- Same-type number or string only: anything else errors at runtime.
		if aType ~= bType or (aType ~= "number" and aType ~= "string") then return NO_CONST end
		if nodeType == "<" then return a < b end
		if nodeType == "<=" then return a <= b end
		if nodeType == ">" then return a > b end
		return a >= b
	end
	-- Arithmetic: numbers only (any other operand errors at runtime).
	if aType ~= "number" or bType ~= "number" then return NO_CONST end
	if nodeType == "+" then return a + b end
	if nodeType == "-" then return a - b end
	if nodeType == "*" then return a * b end
	if nodeType == "/" then return a / b end
	if nodeType == "//" then return math.floor(a / b) end
	if nodeType == "%" then return a % b end
	if nodeType == "^" then return a ^ b end
	return NO_CONST   -- bitwise ops: folding would need lj's integer semantics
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
	local tReg = scratchReg(ctx, dst, save)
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
		getField(ctx, dst, operandReg(ctx, node.prefix), node.field)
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
		local index = ctx.constantCount + 1
		ctx.constantCount = index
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

local compileStmt

--- Resolves a span's start offset to a line and column.  The line-start table
--- is built once per chunk; offsets are binary-searched.
---@return integer line, integer col
local function resolvePos(ctx, offset)
	local lineStarts = ctx.lineStarts
	if not lineStarts then
		lineStarts = { 1 }
		local src = ctx.src
		for i = 1, #src do
			if string.byte(src, i) == 10 then lineStarts[#lineStarts + 1] = i + 1 end
		end
		ctx.lineStarts = lineStarts
	end
	local lo, hi = 1, #lineStarts
	while lo < hi do
		local mid = math.floor((lo + hi) / 2)
		if lineStarts[mid + 1] <= offset then lo = mid + 1 else hi = mid end
	end
	return lo, offset - lineStarts[lo] + 1
end

local function compileStmts(ctx, block)
	for _, stmt in ipairs(block.body) do
		local save = math.max(ctx.regCount, ctx.liveTop)
		if stmt.span then
			ctx.chunk:mark(resolvePos(ctx, stmt.span[1]))
		end
		compileStmt(ctx, stmt)
		-- Statement temporaries die with the statement; declared locals do not.
		ctx.regCount = math.max(ctx.liveTop, math.min(save, ctx.regCount))
	end
end

local function compileBlock(ctx, block)
	enterScope(ctx)
	compileStmts(ctx, block)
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

local function checkNoConstShadow(ctx, names)
	for _, name in ipairs(names) do
		if ctx.constLocals[name] then
			error("cannot declare '" .. name .. "' - shadows a const variable")
		end
	end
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

--- Ops that write their destination register R[ins[2]]; everything else writes
--- no register.  Used to prove a numeric-for body leaves the loop state alone,
--- so the loop can use FFLOOP.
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

--- True when executing `ins` can write register `reg` (conservative: dynamic
--- ops count as writing anything).
local function opWritesReg(ins, reg)
	local op, a = ins[1], ins[2]
	if op == Op.CALL or op == Op.VARARG then return true end
	if op == Op.FPREP then return reg >= a and reg <= a + 2 end
	-- SELF also writes the slot after its destination, so it is not `a` alone.
	if op == Op.SELF then return reg == a or reg == a + 1 end
	return WRITES_A[op] and a == reg
end

--- True when the block's last statement is a return, so control never falls out
--- of the bottom of the block.
local function bodyReturns(block)
	local body = block.body
	return #body > 0 and body[#body].type == "return"
end

local function enterLoop(ctx, labelCont, labelEnd)
	ctx.loopStack[#ctx.loopStack + 1] = { cont = labelCont, end_ = labelEnd, base = ctx.regCount }
end

local function leaveLoop(ctx)
	ctx.loopStack[#ctx.loopStack] = nil
end

--- Compile a condition into a register, releasing the scratch it used.
---@return number
local function compileCondition(ctx, cond)
	local save = ctx.regCount
	local condReg = operandValue(ctx, cond)
	ctx.regCount = save
	return condReg
end

local function compileNumericFor(ctx, stmt)
	local labelStart = newLabel(ctx, "for_start")
	local labelEnd = newLabel(ctx, "for_end")
	-- `continue` must still run the increment, so it targets its own label.
	local labelCont = newLabel(ctx, "for_cont")

	checkNoConstShadow(ctx, stmt.idents)

	enterScope(ctx)
	enterLoop(ctx, labelCont, labelEnd)

	local counterReg = allocReg(ctx)
	local limitReg = allocReg(ctx)
	local stepReg = allocReg(ctx)
	compileExpr(ctx, stmt.start, counterReg)
	compileExpr(ctx, stmt.finish, limitReg)
	if stmt.step then
		compileExpr(ctx, stmt.step, stepReg)
	else
		ctx.chunk:loadConstant(stepReg, constIdx(ctx, 1))
	end
	local loopVar = stmt.idents[1]
	bindLocals(ctx, { loopVar }, counterReg)
	-- Only the FPREP/FLOOP pair writes the loop variable, so an assignment to
	-- it in the body is a compile error.
	ctx.loopConsts[loopVar] = true
	-- The loop state lives for the whole loop, so keep the body from reusing it.
	ctx.liveTop = ctx.regCount

	-- FPREP skips an empty range; FLOOP steps the counter and re-tests it.
	ctx.chunk:fprep(counterReg, 0)
	local fprepIndex = ctx.chunk.opCount
	patchTo(ctx, labelEnd)

	defineLabel(ctx, labelStart)
	compileStmt(ctx, stmt.body)

	defineLabel(ctx, labelCont)
	-- Each iteration rebinds the control variable, so any closure that captured
	-- it keeps this iteration's value.
	if ctx.capturedRegs and ctx.capturedRegs[counterReg] then
		ctx.chunk:closeUpval(counterReg)
	end
	-- The body ran from just after the FPREP to here; the loop state survives
	-- it exactly when no emitted op can write the counter, limit, or step.
	-- FFLOOP then skips FLOOP's per-iteration type checks in the interpreter.
	local canSkipChecks = true
	for i = fprepIndex + 1, ctx.chunk.opCount do
		local ins = ctx.chunk.ops[i]
		if opWritesReg(ins, counterReg)
		   or opWritesReg(ins, limitReg)
		   or opWritesReg(ins, stepReg) then
			canSkipChecks = false
			break
		end
	end
	if canSkipChecks then ctx.chunk:ffloop(counterReg, 0) else ctx.chunk:floop(counterReg, 0) end
	patchTo(ctx, labelStart)
	defineLabel(ctx, labelEnd)

	leaveLoop(ctx)
	exitScope(ctx)
end

local function compileGenericFor(ctx, stmt)
	local labelStart = newLabel(ctx, "tfor_start")
	local labelCont = newLabel(ctx, "tfor_cont")
	local labelEnd = newLabel(ctx, "tfor_end")

	checkNoConstShadow(ctx, stmt.idents)

	enterScope(ctx)
	enterLoop(ctx, labelCont, labelEnd)

	-- Iterator function, state, control variable.
	local base = allocRegs(ctx, 3)
	compileExprList(ctx, stmt.exprs, base, 3)
	ctx.regCount = base + 3
	markReg(ctx)

	local varCount = #stmt.idents
	local varBase = allocRegs(ctx, varCount)
	bindLocals(ctx, stmt.idents, varBase)
	-- The iterator machinery owns the loop variables' writes, so an assignment
	-- to one in the body is a compile error.
	for _, name in ipairs(stmt.idents) do
		ctx.loopConsts[name] = true
	end

	-- Scratch area for the iterator call; results are copied down to the loop
	-- variables so that closures capturing them see per-iteration values.
	local callBase = allocRegs(ctx, math.max(varCount, 3))
	local nilReg = allocReg(ctx)
	ctx.liveTop = ctx.regCount

	defineLabel(ctx, labelStart)
	for i = 0, 2 do
		ctx.chunk:move(callBase + i, base + i)
	end
	ctx.chunk:call(callBase, 2, varCount)
	ctx.chunk:loadNil(nilReg)
	ctx.chunk:equals(nilReg, callBase, nilReg)
	ctx.chunk:logicalNot(nilReg, nilReg)
	jumpIfFalseTo(ctx, nilReg, labelEnd)
	ctx.chunk:move(base + 2, callBase)
	for i = 1, varCount do
		ctx.chunk:move(varBase + i - 1, callBase + i - 1)
	end

	compileStmt(ctx, stmt.body)

	defineLabel(ctx, labelCont)
	closeFrom(ctx, varBase)
	jumpTo(ctx, labelStart)
	defineLabel(ctx, labelEnd)

	leaveLoop(ctx)
	exitScope(ctx)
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
	for i, expr in ipairs(stmt.exprs) do
		local reg = base + i - 1
		if i == exprCount and isMultiValue(expr) then
			compileInto(ctx, expr, reg, MULTI)
			count = MULTI
		else
			compileInto(ctx, expr, reg, 1)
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
		exitScope(ctx)
	elseif stmtType == "return" then
		compileReturn(ctx, stmt)
	elseif stmtType == "break" or stmtType == "continue" then
		local loop = ctx.loopStack[#ctx.loopStack]
		if not loop then error("codegen: '" .. stmtType .. "' outside of a loop") end
		closeFrom(ctx, loop.base)
		jumpTo(ctx, stmtType == "break" and loop.end_ or loop.cont)
	elseif stmtType == "goto" then
		jumpTo(ctx, stmt.label)
	elseif stmtType == "label" then
		defineLabel(ctx, stmt.label)
	elseif stmtType == "ifor" then
		compileNumericFor(ctx, stmt)
	elseif stmtType == "tfor" then
		compileGenericFor(ctx, stmt)
	elseif stmtType == "call" or stmtType == "safecall" then
		local save = ctx.regCount
		compileExpr(ctx, stmt, allocReg(ctx), 0)
		ctx.regCount = save
	end
end

---@param node Node
---@param params? string[]  function parameter names
---@param vararg? boolean    whether the function accepts varargs
---@param outerCtx? lj.Codegen.Context  enclosing scope for upvalue resolution
---@param varargName? string  name for the packed vararg table, if any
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
	chunk.upvalues = {} -- list: positive = outer reg, negative = outer upvalue index
	local ctx = makeContext(chunk)
	ctx.outerCtx = outerCtx
	-- Spans are offsets into the chunk's source; nested functions share it.
	ctx.src = outerCtx and outerCtx.src or node.src or ""
	ctx.capturedRegs = {} -- reg -> true for locals captured by inner functions
	ctx.uvMap = {}        -- name -> upvalue index for locals captured as upvalues

	if params then
		for i, name in ipairs(params) do
			ctx.locals[name] = i
		end
		ctx.regCount = #params + 1
		markReg(ctx)
		ctx.liveTop = ctx.regCount
		if varargName then
			local varargReg = allocReg(ctx)
			ctx.chunk:vararg(varargReg, PACK)
			ctx.locals[varargName] = varargReg
			ctx.constLocals[varargName] = true
			ctx.liveTop = ctx.regCount
		end
	end

	compileBlock(ctx, node)

	-- Every chunk ends with a RETURN so the VM terminates.
	chunk:ret(0, 0)

	-- The number of registers this chunk can touch; the VM clears only these.
	chunk.numRegs = ctx.maxReg

	applyPatches(ctx)

	return chunk
end

return compileChunk
