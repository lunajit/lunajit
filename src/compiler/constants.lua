-- Compile-time constant folding and the operator tables.
--
-- Folding is deliberately conservative: only expressions whose runtime result
-- cannot differ from the folded value are replaced.  Arithmetic folds only when
-- both operands are numbers, comparisons only on same-type numbers or strings
-- (anything else may raise at run time), and `..` only on string/number pairs.
-- Bitwise operators are not folded: their integer conversion is the VM's.
---
---@module "lj.compiler.constants"

-- Captured at load time from the table the standard library stashed before any
-- user code ran: user code can shadow math.floor while the compiler is running
-- (compiling source at run time), and the encoded bytes must not change.
local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor = rawmath.floor

--- Sentinel for "not a compile-time constant": a folded value may itself be
--- nil, so absence cannot be the signal.
local NO_CONST = {}

--- Binary operator table.  Arithmetic entries name the register/register and
--- register/constant opcodes of src/ops.lua; comparison entries name the
--- positive comparison and its constant form, with `swap` marking operators
--- whose register form is compiled by exchanging the operands (`a > b` is
--- `b < a` in Lua).
local BINOPS = {
	["+"]   = { vv = "ADDVV", vk = "ADDVK", commutative = true },
	["-"]   = { vv = "SUBVV", vk = "SUBVK", kv = "SUBKV" },
	["*"]   = { vv = "MULVV", vk = "MULVK", commutative = true },
	["/"]   = { vv = "DIVVV", vk = "DIVVK", kv = "DIVKV" },
	["//"]  = { vv = "IDIVVV", vk = "IDIVVK" },
	["%"]   = { vv = "MODVV", vk = "MODVK" },
	["^"]   = { vv = "POWVV", vk = "POWVK" },
	["|"]   = { vv = "BORVV", vk = "BORVK", commutative = true },
	["~"]   = { vv = "BXORVV", vk = "BXORVK", commutative = true },
	["&"]   = { vv = "BANDVV", vk = "BANDVK", commutative = true },
	["<<"]  = { vv = "SHLVV", vk = "SHLVK" },
	[">>"]  = { vv = "SHRVV", vk = "SHRVK" },
	["~>>"] = { vv = "SARVV", vk = "SARVK" },
	[".."]  = { concat = true },
	["=="]  = { cmp = true, op = "ISEQV", kop = "ISEQK" },
	["~="]  = { cmp = true, op = "ISNEV", kop = "ISNEK" },
	["!="]  = { cmp = true, op = "ISNEV", kop = "ISNEK" },
	["<"]   = { cmp = true, op = "ISLT", kop = "ISLTK" },
	["<="]  = { cmp = true, op = "ISLE", kop = "ISLEK" },
	[">"]   = { cmp = true, op = "ISLT", kop = "ISGTK", swap = true },
	[">="]  = { cmp = true, op = "ISLE", kop = "ISGEK", swap = true },
}

--- Mirror of a comparison, for a constant on the left: `2 < x` is `x > 2`.
local MIRROR = { ["<"] = ">", ["<="] = ">=", [">"] = "<", [">="] = "<=", ["=="] = "==", ["~="] = "~=", ["!="] = "!=" }

--- True for a NaN or a negative zero: the two numbers for which lj's
--- bit-equality `==` differs from Lua's numeric `==`.
local function oddNumber(n)
	if n > 0 or n < 0 then return false end
	local reciprocal = 1 / n
	return not (reciprocal > 0 or reciprocal < 0) or reciprocal < 0
end

--- True for the node types that can yield any number of values.  A safe call
--- is not one: its short-circuit path produces exactly one value (nil).
local function isMultiValue(node)
	local nodeType = node.type
	return (nodeType == "call" or nodeType == "vararg") and not node.paren
end

--- A compile-time constant usable as a table key (string or number literal).
local function isConstKey(node)
	return (node.type == "string" or node.type == "number") and not node.paren
end

--- Fold `node` to a Lua value, or NO_CONST when it is not a constant.
---@param f lj.Func
---@param node Node
---@return any value
local function constOf(f, node)
	local nodeType = node.type
	if nodeType == "number" or nodeType == "string" or nodeType == "bool" then return node.value end
	if nodeType == "nil" then return nil end
	if nodeType == "ident" then
		-- A const local with a constant initializer folds to its value.
		local value = f.cv[node.value]
		if value ~= nil then return value end
		return NO_CONST
	end
	if nodeType == "unm" then
		local value = constOf(f, node.rhs)
		if value == NO_CONST or type(value) ~= "number" then return NO_CONST end
		return -value
	end
	if nodeType == "not" then
		local value = constOf(f, node.rhs)
		if value == NO_CONST then return NO_CONST end
		return not value
	end
	local binop = BINOPS[nodeType]
	if not binop then return NO_CONST end
	local a = constOf(f, node.lhs)
	local b = constOf(f, node.rhs)
	if a == NO_CONST or b == NO_CONST then return NO_CONST end
	local aType, bType = type(a), type(b)
	if nodeType == ".." then
		-- A number operand converts through the same toStr the VM uses.
		if (aType == "string" or aType == "number") and (bType == "string" or bType == "number") then
			return a .. b
		end
		return NO_CONST
	end
	if binop.cmp then
		if aType ~= bType then return NO_CONST end
		if aType == "number" or aType == "string" then
			if aType == "number" and (oddNumber(a) or oddNumber(b)) then
				-- NaN breaks every comparison and -0.0 versus 0.0 would fold
				-- to the wrong bit pattern for lj's equality; leave it.
				if nodeType == "==" or nodeType == "~=" or nodeType == "!=" then return NO_CONST end
			end
			if nodeType == "==" then return a == b end
			if nodeType == "~=" or nodeType == "!=" then return a ~= b end
			if nodeType == "<" then return a < b end
			if nodeType == "<=" then return a <= b end
			if nodeType == ">" then return a > b end
			return a >= b
		end
		if aType == "boolean" or a == nil then
			if nodeType == "==" then return a == b end
			return a ~= b
		end
		return NO_CONST
	end
	-- Arithmetic: numbers only (any other operand errors at run time).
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

return {
	NO_CONST = NO_CONST,
	BINOPS = BINOPS,
	MIRROR = MIRROR,
	isMultiValue = isMultiValue,
	isConstKey = isConstKey,
	constOf = constOf,
}
