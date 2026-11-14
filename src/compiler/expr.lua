-- Expressions as PUC-style descriptors, plus the destination-directed
-- compilers used by statements and expression lists.
--
-- A descriptor names where a value can be found without forcing it into a
-- register: a constant, an existing register, an instruction whose A field is
-- still free (RELOC), a pending call, or a conditional with jump lists.  Code
-- is emitted left to right; a descriptor that owns a register leaves f.reg
-- above it until the consumer materializes it, and consumers materialize a
-- descriptor before emitting anything else.
--
-- Comparisons and `and`/`or` are not materialized into booleans for control
-- flow.  condJumps(e, want) emits code and returns the list of JMP positions
-- taken when the expression's truthiness equals `want`; the caller patches
-- them to its target.  The fallthrough after those instructions is the other
-- truthiness, which is what makes `not` correct for NaN: the negation is a
-- branch-direction choice, never an inverted IEEE comparison.
---
---@module "lj.compiler.expr"

local constants = require("lj.compiler.constants")

local NO_CONST = constants.NO_CONST
local BINOPS = constants.BINOPS
local MIRROR = constants.MIRROR
local constOf = constants.constOf
local isMultiValue = constants.isMultiValue

--- A wanted value count of "as many as there are".
local MULTI = -1

-- Descriptor kinds.
local E = {
	NIL = 1, TRUE = 2, FALSE = 3, KNUM = 4, KSTR = 5, LOCAL = 6, UPVAL = 7,
	GLOBAL = 8, RELOC = 9, NONRELOC = 10, CALL = 11, VARARG = 12, CMP = 13,
	AND = 14, OR = 15, NOT = 16,
}

local rawmath = package.loaded and package.loaded["lj.rawmath"] or math
local floor = rawmath.floor

local compileExpr, compileInto, condJumps, toReg, toTemp
local compileCallAt

--- True when the descriptor is a compile-time truthiness constant.
---@return boolean? value  nil when not a constant
local function constTruth(e)
	local k = e.k
	if k == E.NIL or k == E.FALSE then return false end
	if k == E.TRUE or k == E.KNUM or k == E.KSTR then return true end
	return nil
end

--- True when `value` can be loaded with KSHORT without changing its bits.
local function shortNumber(value)
	if not (value == 0 or value > 0 or value < 0) then return false end -- NaN
	if value ~= floor(value) or value < -32768 or value > 32767 then return false end
	if value == 0 and 1 / value < 0 then return false end               -- -0.0
	return true
end

--- Materializes a number constant into `reg`.
local function loadNum(f, reg, e)
	local value = e.value
	if value == nil then value = f.p.k[e.idx] end
	if shortNumber(value) then
		f.p:emit("KSHORT", reg, 0, value < 0 and value + 65536 or value)
	else
		f.p:emit("KGET", reg, 0, e.idx)
	end
end

--- Emits the positive comparison of a CMP descriptor.  `a` is the register
--- operand; `b` is a register, a constant index or a primitive code.
local function emitCmp(f, e)
	f.p:emit(e.op, e.a or 0, 0, e.b or 0)
end

--- The constant index of a numeric descriptor when it fits an 8-bit VK field.
---@return integer?
local function numK(e)
	if e.k == E.KNUM and e.idx <= 255 then return e.idx end
	return nil
end

local function concatLists(a, b)
	local out = {}
	for i = 1, #a do out[#out + 1] = a[i] end
	for i = 1, #b do out[#out + 1] = b[i] end
	return out
end

--- Emits jumps taken when `e`'s truthiness equals `wantTrue`; the fallthrough
--- is the opposite.  Returns the (possibly empty) list of JMP positions.
condJumps = function(f, e, wantTrue)
	local truth = constTruth(e)
	if truth ~= nil then
		if truth == wantTrue then return { f.p:emit("JMP", 0, 0, 0) } end
		return {}
	end
	local k = e.k
	if k == E.CMP then
		emitCmp(f, e)
		local jumpTrue = f.p:emit("JMP", 0, 0, 0)
		if wantTrue then return { jumpTrue } end
		-- The requested edge is "false", but the compare only knows how to
		-- take its jump when true: jump over the false jump when true.
		local jumpFalse = f.p:emit("JMP", 0, 0, 0)
		f.p:patchJump(jumpTrue, jumpFalse + 1)
		return { jumpFalse }
	elseif k == E.NOT then
		return condJumps(f, e.e, not wantTrue)
	elseif k == E.AND then
		local leftFalse = condJumps(f, e.l, false)
		local save = f.reg
		local right = compileExpr(f, e.node)
		if wantTrue then
			local rightTrue = condJumps(f, right, true)
			f.reg = save
			-- A false left skips the right side and falls through (false).
			f:patchList(leftFalse, f.p.ncode + 1)
			return rightTrue
		end
		local rightFalse = condJumps(f, right, false)
		f.reg = save
		return concatLists(leftFalse, rightFalse)
	elseif k == E.OR then
		local leftTrue = condJumps(f, e.l, true)
		local save = f.reg
		local right = compileExpr(f, e.node)
		if wantTrue then
			local rightTrue = condJumps(f, right, true)
			f.reg = save
			return concatLists(leftTrue, rightTrue)
		end
		local rightFalse = condJumps(f, right, false)
		f.reg = save
		-- A true left skips the right side and falls through (true).
		f:patchList(leftTrue, f.p.ncode + 1)
		return rightFalse
	end
	-- A value: put it in a register and test it.
	local save = f.reg
	local reg = toTemp(f, e)
	f.p:emit(wantTrue and "IST" or "ISF", 0, 0, reg)
	local jump = f.p:emit("JMP", 0, 0, 0)
	f.reg = save
	return { jump }
end

--- Value of an `and`/`or` expression into `reg`, with the two branches
--- writing the register directly.
local function andInto(f, e, reg)
	local left = e.l
	local leftReg
	if (left.k == E.LOCAL and not f.captured[left.reg]) or left.k == E.NONRELOC then
		leftReg = left.reg
	else
		leftReg = reg
		toReg(f, left, reg)
	end
	if leftReg == reg then
		f.p:emit("ISF", 0, 0, reg)
	else
		f.p:emit("ISFC", reg, 0, leftReg)
	end
	local done = f.p:emit("JMP", 0, 0, 0)
	local save = f.reg
	compileInto(f, e.node, reg, 1)
	f.reg = save
	f.p:patchJump(done, f.p.ncode + 1)
end

local function orInto(f, e, reg)
	local left = e.l
	local leftReg
	if (left.k == E.LOCAL and not f.captured[left.reg]) or left.k == E.NONRELOC then
		leftReg = left.reg
	else
		leftReg = reg
		toReg(f, left, reg)
	end
	if leftReg == reg then
		f.p:emit("IST", 0, 0, reg)
	else
		f.p:emit("ISTC", reg, 0, leftReg)
	end
	local done = f.p:emit("JMP", 0, 0, 0)
	local save = f.reg
	compileInto(f, e.node, reg, 1)
	f.reg = save
	f.p:patchJump(done, f.p.ncode + 1)
end

--- Puts `e`'s value in `reg`.
toReg = function(f, e, reg)
	local k = e.k
	if k == E.LOCAL or k == E.NONRELOC then
		if e.reg ~= reg then f.p:emit("MOV", reg, 0, e.reg) end
	elseif k == E.NIL then f.p:emit("KPRI", reg, 0, 0)
	elseif k == E.FALSE then f.p:emit("KPRI", reg, 0, 1)
	elseif k == E.TRUE then f.p:emit("KPRI", reg, 0, 2)
	elseif k == E.KNUM then loadNum(f, reg, e)
	elseif k == E.KSTR then f.p:emit("KGET", reg, 0, e.idx)
	elseif k == E.UPVAL then f.p:emit("UGET", reg, 0, e.idx)
	elseif k == E.GLOBAL then f.p:emit("GGET", reg, 0, e.idx)
	elseif k == E.RELOC then
		f.p:patchA(e.pc, reg)
		e.k, e.reg = E.NONRELOC, reg
	elseif k == E.CALL then
		f.p:patchC(e.pc, 2)
		if e.base ~= reg then f.p:emit("MOV", reg, 0, e.base) end
		e.k, e.reg = E.NONRELOC, reg
	elseif k == E.VARARG then
		f.p:patchB(e.pc, 2)
		if e.base ~= reg then f.p:emit("MOV", reg, 0, e.base) end
		e.k, e.reg = E.NONRELOC, reg
	elseif k == E.CMP then
		local trueJumps = condJumps(f, e, true)
		f.p:emit("KPRI", reg, 0, 1)                 -- false
		local done = f.p:emit("JMP", 0, 0, 0)
		f:patchList(trueJumps, f.p.ncode + 1)
		f.p:emit("KPRI", reg, 0, 2)                 -- true
		f.p:patchJump(done, f.p.ncode + 1)
	elseif k == E.NOT then
		local src = toTemp(f, e.e)
		f.p:emit("NOT", reg, 0, src)
	elseif k == E.AND then
		andInto(f, e, reg)
	elseif k == E.OR then
		orInto(f, e, reg)
	else
		error("codegen: cannot materialize expression kind " .. tostring(k), 0)
	end
end

--- The register holding `e`, reusing an existing one when safe.  A captured
--- local is copied: an intervening call may write it through the upvalue.
toTemp = function(f, e)
	local k = e.k
	if k == E.NONRELOC then return e.reg end
	if k == E.LOCAL and not f.captured[e.reg] then return e.reg end
	local reg = f:alloc()
	toReg(f, e, reg)
	return reg
end

-- ============================================================================
-- Operators
-- ============================================================================

local function compileArith(f, node, binop)
	local save = f.reg
	local left = compileExpr(f, node.lhs)
	local leftK = numK(left)
	if leftK and binop.commutative then
		local rightReg = toTemp(f, compileExpr(f, node.rhs))
		local pc = f.p:emit(binop.vk, 0, rightReg, leftK)
		f.reg = save
		return { k = E.RELOC, pc = pc }
	end
	if leftK and binop.kv then
		local rightReg = toTemp(f, compileExpr(f, node.rhs))
		local pc = f.p:emit(binop.kv, 0, leftK, rightReg)
		f.reg = save
		return { k = E.RELOC, pc = pc }
	end
	local leftReg = toTemp(f, left)
	local right = compileExpr(f, node.rhs)
	local rightK = binop.vk and numK(right)
	if rightK then
		local pc = f.p:emit(binop.vk, 0, leftReg, rightK)
		f.reg = save
		return { k = E.RELOC, pc = pc }
	end
	local rightReg = toTemp(f, right)
	local pc = f.p:emit(binop.vv, 0, leftReg, rightReg)
	f.reg = save
	return { k = E.RELOC, pc = pc }
end

--- Compiles `a .. b`.  CAT concatenates a register range, so both operands are
--- laid out consecutively; nested concatenations keep their own grouping.
local function compileConcat(f, node)
	local save = f.reg
	local base = f:allocN(2)
	compileInto(f, node.lhs, base, 1)
	compileInto(f, node.rhs, base + 1, 1)
	local pc = f.p:emit("CAT", 0, base, base + 1)
	f.reg = save
	return { k = E.RELOC, pc = pc }
end

--- `a .. b` into `dst` for compound assignment; `a` and `b` are registers.
local function concatRegs(f, dst, aReg, bReg)
	local save = f.reg
	if bReg == aReg + 1 then
		f.p:emit("CAT", dst, aReg, bReg)
	else
		local base = f:allocN(2)
		f.p:emit("MOV", base, 0, aReg)
		f.p:emit("MOV", base + 1, 0, bReg)
		f.p:emit("CAT", dst, base, base + 1)
	end
	f.reg = save
end

--- A comparison descriptor.  `binop` is the table entry of the operator.
local function compileCompare(f, node, binop)
	local save = f.reg
	local lhs, rhs = node.lhs, node.rhs
	-- A constant on the left turns into its mirror with the operands swapped.
	if constOf(f, lhs) ~= NO_CONST and constOf(f, rhs) == NO_CONST then
		lhs, rhs = rhs, lhs
		binop = BINOPS[MIRROR[node.type]]
	end
	local left = compileExpr(f, lhs)
	-- The left operand is materialized before the right side is compiled: the
	-- right side's temporaries start above it, so its instructions cannot
	-- clobber the register holding the left value at run time.
	local leftReg = toTemp(f, left)
	local right = compileExpr(f, rhs)
	local op, a, b
	if binop.op == "ISEQV" or binop.op == "ISNEV" then
		local rightType = right.k
		if rightType == E.NIL then
			op, a, b = binop.op == "ISEQV" and "ISEQP" or "ISNEP", leftReg, 0
		elseif rightType == E.FALSE or rightType == E.TRUE then
			op = binop.op == "ISEQV" and "ISEQP" or "ISNEP"
			a, b = leftReg, (rightType == E.TRUE and 2 or 1)
		elseif rightType == E.KNUM or rightType == E.KSTR then
			op, a, b = binop.kop, leftReg, right.idx
		else
			op, a, b = binop.op, leftReg, toTemp(f, right)
		end
	else
		-- Order comparison.  A number K on the right uses the K form; a
		-- swapped pair (`a > b` is `b < a`) exchanges the registers, which is
		-- the same runtime comparison.
		if right.k == E.KNUM then
			op, a, b = binop.kop, leftReg, right.idx
		else
			a, b = leftReg, toTemp(f, right)
			op = binop.op
			if binop.swap then a, b = b, a end
		end
	end
	f.reg = save
	return { k = E.CMP, op = op, a = a, b = b }
end

local function compileNot(f, node)
	local inner = compileExpr(f, node.rhs)
	local truth = constTruth(inner)
	if truth ~= nil then
		return { k = truth and E.FALSE or E.TRUE }
	end
	return { k = E.NOT, e = inner }
end

local function compileUnary(f, node, op)
	local save = f.reg
	local src = toTemp(f, compileExpr(f, node.rhs))
	local pc = f.p:emit(op, 0, 0, src)
	f.reg = save
	return { k = E.RELOC, pc = pc }
end

-- ============================================================================
-- Fields and tables
-- ============================================================================

--- The value of a compile-time string or number key, or nil.
local function constKeyOf(f, node)
	if not node then return nil end
	local value = constOf(f, node)
	if value ~= NO_CONST and (type(value) == "string" or type(value) == "number") then
		return value
	end
	return nil
end

--- Emits a load of `key` from `treg` into a fresh register.
local function getField(f, treg, key)
	local kid = f.p:addConst(key)
	if type(key) == "string" then
		if kid <= 255 then
			return { k = E.RELOC, pc = f.p:emit("TGETS", 0, treg, kid) }
		end
		local keyReg = f:alloc()
		f.p:emit("KGET", keyReg, 0, kid)
		return { k = E.RELOC, pc = f.p:emit("TGETV", 0, treg, keyReg) }
	end
	if key == floor(key) and key >= 0 and key <= 255 and not (key == 0 and 1 / key < 0) then
		return { k = E.RELOC, pc = f.p:emit("TGETI", 0, treg, key) }
	end
	local keyReg = f:alloc()
	f.p:emit("KGET", keyReg, 0, kid)
	return { k = E.RELOC, pc = f.p:emit("TGETV", 0, treg, keyReg) }
end

local function compileIndex(f, node)
	local save = f.reg
	local treg = toTemp(f, compileExpr(f, node.prefix))
	local key = constKeyOf(f, node.key)
	if key ~= nil then
		local desc = getField(f, treg, key)
		if desc then return desc end
	end
	local keyReg = toTemp(f, compileExpr(f, node.key))
	local pc = f.p:emit("TGETV", 0, treg, keyReg)
	f.reg = save
	return { k = E.RELOC, pc = pc }
end

--- Sets a field/key on the table in `treg` from the value in `vreg`.
local function setField(f, treg, vreg, key, keyNode)
	local kid = key ~= nil and f.p:addConst(key) or nil
	if key ~= nil then
		if type(key) == "string" then
			if kid <= 255 then
				f.p:emit("TSETS", vreg, treg, kid)
				return
			end
			local keyReg = f:alloc()
			f.p:emit("KGET", keyReg, 0, kid)
			f.p:emit("TSETV", vreg, treg, keyReg)
			return
		end
		if key == floor(key) and key >= 0 and key <= 255 and not (key == 0 and 1 / key < 0) then
			f.p:emit("TSETI", vreg, treg, key)
			return
		end
		local keyReg = f:alloc()
		f.p:emit("KGET", keyReg, 0, kid)
		f.p:emit("TSETV", vreg, treg, keyReg)
		return
	end
	local keyReg = toTemp(f, compileExpr(f, keyNode))
	f.p:emit("TSETV", vreg, treg, keyReg)
end

local function log2ceil(count)
	local power, exponent = 1, 0
	while power < count do
		power = power * 2
		exponent = exponent + 1
	end
	return exponent
end

local function compileTable(f, node)
	local save = f.reg
	local treg = f:alloc()
	local fields = node.fields
	local fieldCount = #fields

	local arrayCount, hashCount = 0, 0
	for i = 1, fieldCount do
		local field = fields[i]
		if field.name or field.key then hashCount = hashCount + 1 else arrayCount = arrayCount + 1 end
	end
	f.p:emit("TNEW", treg, arrayCount < 255 and arrayCount or 255,
		math.min(log2ceil(hashCount), 30))

	-- The leading run of positional fields is one SETLIST: values at
	-- R[treg+1..], the starting array index in the constant operand.
	local prefix = 0
	while prefix < fieldCount do
		local field = fields[prefix + 1]
		if field.name or field.key then break end
		if prefix + 1 == fieldCount and isMultiValue(field.value) then break end
		prefix = prefix + 1
	end
	local arrayIndex = 1
	local at = 1
	while at <= prefix do
		local count = math.min(prefix - at + 1, 250)
		local base = f:allocN(count)
		for i = 0, count - 1 do
			compileInto(f, fields[at + i].value, base + i, 1)
		end
		f.p:emit("SETLIST", treg, count + 1, f.p:addConst(arrayIndex))
		f.reg = base
		arrayIndex = arrayIndex + count
		at = at + count
	end
	f.reg = treg + 1

	for i = prefix + 1, fieldCount do
		local field = fields[i]
		local last = i == fieldCount
		if last and not field.name and not field.key and isMultiValue(field.value) then
			local base = f:alloc()
			compileInto(f, field.value, base, MULTI)
			f.p:emit("SETLIST", treg, 0, f.p:addConst(arrayIndex))
			f.reg = treg + 1
		elseif field.name then
			local vreg = f:alloc()
			compileInto(f, field.value, vreg, 1)
			setField(f, treg, vreg, field.name)
			f.reg = treg + 1
		elseif field.key then
			local keyValue = constKeyOf(f, field.key)
			if keyValue ~= nil then
				local vreg = f:alloc()
				compileInto(f, field.value, vreg, 1)
				setField(f, treg, vreg, keyValue)
			else
				local keyReg = toTemp(f, compileExpr(f, field.key))
				local vreg = f:alloc()
				compileInto(f, field.value, vreg, 1)
				f.p:emit("TSETV", vreg, treg, keyReg)
			end
			f.reg = treg + 1
		else
			local vreg = f:alloc()
			compileInto(f, field.value, vreg, 1)
			if arrayIndex <= 255 then
				f.p:emit("TSETI", vreg, treg, arrayIndex)
			else
				local keyReg = f:alloc()
				f.p:emit("KGET", keyReg, 0, f.p:addConst(arrayIndex))
				f.p:emit("TSETV", vreg, treg, keyReg)
			end
			arrayIndex = arrayIndex + 1
			f.reg = treg + 1
		end
	end
	-- Leave the table register reserved for the consumer.
	f:reserve(treg + 1)
	return { k = E.NONRELOC, reg = treg }
end

-- ============================================================================
-- Calls and safe navigation
-- ============================================================================

--- Emits the callee/arguments/call at `base`.  Returns the CALL position.
--- `nres` is a fixed result count, MULTI, or nil to leave CALL at "all
--- results" for the consumer to patch.
local function compileCallAt(f, node, base, nres, tail)
	local entry = f.reg
	f:reserve(base + 2)
	local argBase
	if node.method then
		local receiver = compileExpr(f, node.prefix)
		local recv
		if receiver.k == E.LOCAL and not f.captured[receiver.reg] and receiver.reg < base then
			recv = receiver.reg
		else
			recv = f:alloc()
			toReg(f, receiver, recv)
		end
		local kid = f.p:addConst(node.method)
		if kid <= 255 then
			f.p:emit("SELF", base, recv, kid)
		else
			local keyReg = f:alloc()
			f.p:emit("KGET", keyReg, 0, kid)
			f.p:emit("TGETV", base, recv, keyReg)
			f.p:emit("MOV", base + 1, 0, recv)
		end
		argBase = base + 2
		f:reserve(base + 2)
	else
		compileInto(f, node.prefix, base, 1)
		argBase = base + 1
	end

	local args = node.args
	local argCount = #args
	local multi
	for i = 1, argCount do
		local reg = argBase + i - 1
		f:reserve(reg + 1)
		if i == argCount and isMultiValue(args[i]) then
			compileInto(f, args[i], reg, MULTI)
			multi = true
		else
			compileInto(f, args[i], reg, 1)
		end
	end
	local count = multi and 0 or argCount + (node.method and 2 or 1)
	local pc
	if tail then
		pc = f.p:emit("CALLT", base, count, 0)
	else
		local results = nres == nil and 0 or (nres == MULTI and 0 or nres + 1)
		pc = f.p:emit("CALL", base, count, results)
	end
	if entry > base + 1 then f.reg = entry else f.reg = base + 1 end
	return pc
end

--- Compiles a call expression at a fresh base and returns a CALL descriptor.
local function compileCall(f, node)
	local base = f:alloc()
	local pc = compileCallAt(f, node, base, nil)
	return { k = E.CALL, base = base, pc = pc }
end

--- Emits the body of a `?.`/`?[`/`?(` expression so that `dst` receives either
--- nil or the result.  `nres` follows the CALL convention.
local function compileSafeAt(f, node, dst, nres)
	local entry = f.reg
	local prefix = toTemp(f, compileExpr(f, node.prefix))
	f.p:emit("ISEQP", prefix, 0, 0)               -- prefix == nil
	local skip = f.p:emit("JMP", 0, 0, 0)
	f:reserve(dst + 1)
	if node.type == "safedot" then
		local desc = getField(f, prefix, node.field)
		toReg(f, desc, dst)
	elseif node.type == "safeindex" then
		local keyValue = constKeyOf(f, node.key)
		if keyValue ~= nil then
			local desc = getField(f, prefix, keyValue)
			toReg(f, desc, dst)
		else
			local keyReg = f:alloc()
			compileInto(f, node.key, keyReg, 1)
			f.p:emit("TGETV", dst, prefix, keyReg)
		end
	else
		-- Safe call: the callee (or method) goes in dst, the receiver after it.
		local argBase
		if node.method then
			local kid = f.p:addConst(node.method)
			if kid <= 255 then
				f.p:emit("SELF", dst, prefix, kid)
			else
				local keyReg = f:alloc()
				f.p:emit("KGET", keyReg, 0, kid)
				f.p:emit("TGETV", dst, prefix, keyReg)
				f.p:emit("MOV", dst + 1, 0, prefix)
			end
			argBase = dst + 2
		else
			f.p:emit("MOV", dst, 0, prefix)
			argBase = dst + 1
		end
		f:reserve(dst + 2)
		local multi
		for i, arg in ipairs(node.args) do
			local reg = argBase + i - 1
			f:reserve(reg + 1)
			if i == #node.args and isMultiValue(arg) then
				compileInto(f, arg, reg, MULTI)
				multi = true
			else
				compileInto(f, arg, reg, 1)
			end
		end
		local count = multi and 0 or #node.args + (node.method and 2 or 1)
		local results = nres == MULTI and 0 or 2
		if nres == 0 then results = 1 end
		f.p:emit("CALL", dst, count, results)
	end
	local done = f.p:emit("JMP", 0, 0, 0)
	f.p:patchJump(skip, f.p.ncode + 1)
	f.p:emit("KPRI", dst, 0, 0)
	f.p:patchJump(done, f.p.ncode + 1)
	if entry > dst + 1 then f.reg = entry else f.reg = dst + 1 end
end

local function compileSafe(f, node)
	local dst = f:alloc()
	compileSafeAt(f, node, dst, 1)
	return { k = E.NONRELOC, reg = dst }
end

--- `cond ? a : b` into `dst`.
local function ternaryInto(f, node, dst)
	local entry = f.reg
	f:reserve(dst + 1)
	local falseJumps = condJumps(f, compileExpr(f, node.cond), false)
	f:reserve(dst + 1)
	compileInto(f, node.consequent, dst, 1)
	local done = f.p:emit("JMP", 0, 0, 0)
	f:patchList(falseJumps, f.p.ncode + 1)
	f:reserve(dst + 1)
	compileInto(f, node.alternate, dst, 1)
	f.p:patchJump(done, f.p.ncode + 1)
	if entry > dst + 1 then f.reg = entry else f.reg = dst + 1 end
end

--- `a ?? b` into `dst`: only nil falls through to the right side.
local function coalesceInto(f, node, dst)
	local entry = f.reg
	f:reserve(dst + 1)
	compileInto(f, node.lhs, dst, 1)
	f.p:emit("ISNEP", dst, 0, 0)                  -- dst ~= nil
	local done = f.p:emit("JMP", 0, 0, 0)
	compileInto(f, node.rhs, dst, 1)
	f.p:patchJump(done, f.p.ncode + 1)
	if entry > dst + 1 then f.reg = entry else f.reg = dst + 1 end
end

-- ============================================================================
-- compileExpr
-- ============================================================================

compileExpr = function(f, node)
	local value = constOf(f, node)
	if value ~= NO_CONST then
		if value == nil then return { k = E.NIL } end
		if value == true then return { k = E.TRUE } end
		if value == false then return { k = E.FALSE } end
		if type(value) == "number" then
			return { k = E.KNUM, idx = f.p:addConst(value), value = value }
		end
		return { k = E.KSTR, idx = f.p:addConst(value) }
	end

	local nodeType = node.type
	if nodeType == "vararg" then
		local base = f:alloc()
		local pc = f.p:emit("VARG", base, 0, 0)
		return { k = E.VARARG, base = base, pc = pc }
	elseif nodeType == "ident" then
		local localVar = f:localOf(node.value)
		if localVar then return { k = E.LOCAL, reg = localVar.reg } end
		local upvalue = f:resolveUpvalue(node.value)
		if upvalue then return { k = E.UPVAL, idx = upvalue } end
		return { k = E.GLOBAL, idx = f.p:addConst(node.value) }
	elseif BINOPS[nodeType] then
		local binop = BINOPS[nodeType]
		if binop.cmp then return compileCompare(f, node, binop) end
		if binop.concat then return compileConcat(f, node) end
		return compileArith(f, node, binop)
	elseif nodeType == "not" then
		return compileNot(f, node)
	elseif nodeType == "unm" then
		return compileUnary(f, node, "UNM")
	elseif nodeType == "len" then
		return compileUnary(f, node, "LEN")
	elseif nodeType == "bnot" then
		return compileUnary(f, node, "BNOT")
	elseif nodeType == "and" or nodeType == "or" then
		local left = compileExpr(f, node.lhs)
		local truth = constTruth(left)
		if truth ~= nil then
			-- A constant left side decides which value the expression is.
			if (nodeType == "or") == truth then return left end
			return compileExpr(f, node.rhs)
		end
		return { k = nodeType == "and" and E.AND or E.OR, l = left, node = node.rhs }
	elseif nodeType == "table" then
		return compileTable(f, node)
	elseif nodeType == "dot" then
		local save = f.reg
		local treg = toTemp(f, compileExpr(f, node.prefix))
		local kid = f.p:addConst(node.field)
		local desc
		if kid <= 255 then
			desc = { k = E.RELOC, pc = f.p:emit("TGETS", 0, treg, kid) }
		else
			local keyReg = f:alloc()
			f.p:emit("KGET", keyReg, 0, kid)
			desc = { k = E.RELOC, pc = f.p:emit("TGETV", 0, treg, keyReg) }
		end
		f.reg = save
		return desc
	elseif nodeType == "index" then
		return compileIndex(f, node)
	elseif nodeType == "call" then
		return compileCall(f, node)
	elseif nodeType == "func" then
		local child = f.compileFn(node.body, node.params, node.vararg, node.varargName, f, f.src)
		local kid = f.p:addProto(child)
		return { k = E.RELOC, pc = f.p:emit("FNEW", 0, 0, kid) }
	elseif nodeType == "safedot" or nodeType == "safeindex" or nodeType == "safecall" then
		return compileSafe(f, node)
	elseif nodeType == "?:" or nodeType == "??" then
		local dst = f:alloc()
		if nodeType == "?:" then ternaryInto(f, node, dst) else coalesceInto(f, node, dst) end
		return { k = E.NONRELOC, reg = dst }
	end
	error("codegen: unsupported expression type: " .. tostring(nodeType), 0)
end

-- ============================================================================
-- compileInto: destination-directed compiling
-- ============================================================================

--- Compiles `node` into `dst`.  `nres` is 1, 0 (result discarded) or MULTI;
--- only calls and varargs honour anything but 1.
compileInto = function(f, node, dst, nres)
	local nodeType = node.type
	local save = f.reg
	if nodeType == "call" then
		if dst >= f.liveTop then
			compileCallAt(f, node, dst, nres)
		else
			local base = f:alloc()
			compileCallAt(f, node, base, nres)
			if nres ~= 0 then f.p:emit("MOV", dst, 0, base) end
		end
	elseif nodeType == "safecall" then
		if dst >= f.liveTop then
			compileSafeAt(f, node, dst, nres)
		else
			local base = f:alloc()
			compileSafeAt(f, node, base, nres)
			if nres ~= 0 then f.p:emit("MOV", dst, 0, base) end
		end
	elseif nodeType == "safedot" or nodeType == "safeindex" then
		if dst >= f.liveTop then
			compileSafeAt(f, node, dst, nres)
		else
			local base = f:alloc()
			compileSafeAt(f, node, base, nres)
			f.p:emit("MOV", dst, 0, base)
		end
	elseif nodeType == "vararg" and not node.paren then
		f.p:emit("VARG", dst, nres == MULTI and 0 or (nres == 0 and 1 or nres + 1), 0)
	elseif nodeType == "and" then
		-- The value form: the left side's value is the result when falsy.
		andInto(f, { k = E.AND, l = compileExpr(f, node.lhs), node = node.rhs }, dst)
	elseif nodeType == "or" then
		orInto(f, { k = E.OR, l = compileExpr(f, node.lhs), node = node.rhs }, dst)
	elseif nodeType == "?:" then
		ternaryInto(f, node, dst)
	elseif nodeType == "??" then
		coalesceInto(f, node, dst)
	else
		toReg(f, compileExpr(f, node), dst)
	end
	f.reg = save
end

--- True when an expression may yield more than one value in a list tail.
local function expands(node)
	return (node.type == "call" or node.type == "vararg") and not node.paren
end

--- Compiles an expression list into `want` consecutive registers at `base`.
--- The last expression expands to all of its results only when `expand` is
--- set (return lists and table tails, whose consumer reads the runtime top);
--- otherwise it is compiled to the exact count and the VM nil-fills the rest.
local function compileExprList(f, exprs, base, want, expand)
	local count = #exprs
	f:reserve(base + want)
	for i = 1, count do
		local reg = base + i - 1
		f:reserve(reg + 1)
		if i > want then
			local expr = exprs[i]
			if expands(expr) then
				compileInto(f, expr, reg, 0)
			else
				toReg(f, compileExpr(f, expr), reg)
			end
		elseif i == count and expand and expands(exprs[i]) then
			compileInto(f, exprs[i], reg, MULTI)
			return
		else
			local nres = 1
			local wide = i == count and want > count and expands(exprs[i])
			if wide then nres = want - count + 1 end
			compileInto(f, exprs[i], reg, nres)
			-- A call or `...` compiled with an exact count already wrote (and
			-- nil-padded) every wanted slot; padding again would overwrite the
			-- extra results with nil.
			if wide then return end
		end
	end
	for i = count + 1, want do
		f.p:emit("KPRI", base + i - 1, 0, 0)
	end
end

--- Compiles `node` as a tail call (`return f(args)`), which must be a plain
--- call: the results go straight to the caller.
local function compileTailCall(f, node)
	local save = f.reg
	local base = f:alloc()
	compileCallAt(f, node, base, nil, true)
	f.reg = save
end

return {
	E = E,
	MULTI = MULTI,
	compileExpr = compileExpr,
	compileInto = compileInto,
	compileExprList = compileExprList,
	compileTailCall = compileTailCall,
	compileCallAt = compileCallAt,
	condJumps = condJumps,
	toReg = toReg,
	toTemp = toTemp,
	concatRegs = concatRegs,
}
