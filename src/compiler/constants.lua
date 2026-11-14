-- Constant handling: compile-time folding, interning, and the constant-operand
-- forms of field access and arithmetic.
---
---@module "lj.compiler.constants"

local context = require("lj.compiler.context")
local allocReg = context.allocReg

-- Captured at load time from the table the standard library stashed before any
-- user code ran: user code can shadow math.floor while the compiler is running
-- (compiling source at run time), and the encoded bytes must not change.
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor = rawmath.floor

--- Sentinel for "not a compile-time constant": a folded value may itself be
--- nil, so absence cannot be the signal.
local NO_CONST = {}

--- Intern keys for the two numbers that cannot stand in for themselves in
--- `ctx.constantIndexes`: NaN is illegal as a table key, and -0.0 hashes as
--- 0.0.  Tables are unique values, so unlike the strings "nan"/"-0.0" they can
--- never collide with a real string constant.
local NAN_KEY = {}
local NEG_ZERO_KEY = {}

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
	["=="] = { fn = "equals", kfn = "equalsK", cmp = true },
	["~="] = { fn = "equals", kfn = "equalsK", invert = true, cmp = true },
	["!="] = { fn = "equals", kfn = "equalsK", invert = true, cmp = true },
	["<"]  = { fn = "lessThan", kfn = "lessThanK", cmp = true },
	[">"]  = { fn = "lessThan", kfn = "lessThanK", flip = true, cmp = true },
	["<="] = { fn = "lessEqual", kfn = "lessEqualK", cmp = true },
	[">="] = { fn = "lessEqual", kfn = "lessEqualK", flip = true, cmp = true },
}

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
	-- NaN cannot be a table key and -0.0 hashes as 0.0, and constant folding
	-- can produce both.  Numeric tests avoid lj's bit-equality == (see
	-- oddNumber), and unique table sentinels keep real strings like "nan" out
	-- of the namespace.
	local key = value
	if type(value) == "number" then
		if not (value > 0 or value < 0) then
			local reciprocal = 1 / value
			if not (reciprocal > 0 or reciprocal < 0) then key = NAN_KEY
			elseif reciprocal < 0 then key = NEG_ZERO_KEY end
		end
	end
	local index = ctx.constantIndexes[key]
	if not index then
		local constants = ctx.chunk.constants
		index = #constants + 1
		constants[index] = value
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

--- Fold `node` to a Lua value, or NO_CONST when it is not a constant.
---@param ctx lj.Codegen.Context
---@param node Node
---@return any value
local function constOf(ctx, node)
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
	if nodeType == "//" then return floor(a / b) end
	if nodeType == "%" then return a % b end
	if nodeType == "^" then return a ^ b end
	return NO_CONST   -- bitwise ops: folding would need lj's integer semantics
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

--- The constant index of a comparison's right operand.  Unlike `constantIndex`
--- this accepts nil, which is index 0 in every *K opcode (the LOADK
--- convention), because `x == nil` is one of the patterns worth folding.
---@return number? index
local function compareConstantIndex(ctx, node)
	local value = constOf(ctx, node)
	if value == NO_CONST then return nil end
	if value == nil then return 0 end
	local index = constIdx(ctx, value)
	if index > 255 then return nil end
	return index
end

return {
	NO_CONST = NO_CONST,
	BINOPS = BINOPS,
	isMultiValue = isMultiValue,
	constIdx = constIdx,
	getField = getField,
	setField = setField,
	isConstKey = isConstKey,
	constOf = constOf,
	constantIndex = constantIndex,
	compareConstantIndex = compareConstantIndex,
}
