-- FOLD: constant folding, algebraic identities, commutativity and CSE, run
-- on every emitted instruction (PLAN.md "Optimizer" step 1-2).
--
-- fold(J, op, t, a, b) returns a ref, or one of the two special values
-- fold.DROP / fold.FAIL.  Those only come from guarded comparisons whose
-- operands are both constants: DROP means the guard always passes and was
-- eliminated (the recorder should emit nothing), FAIL means it always fails
-- (the recorder must abort the trace).
--
-- Pattern rules live in `fold.rules` keyed
-- "OP/leftop/rightop" (the last two are operand op names, or "any"), exactly
-- like lj_opt_fold.c's LJFOLD specs.  A rule receives (J, ins) and returns a
-- ref, nil to fall through to the next, less specific key, or a special
-- value.  Constant folding is done first and directly, because it needs the
-- constant values, not just their op names.
--
-- Portability: bit operations use native syntax with explicit i32
-- normalization, only in forms that agree on LuaJIT (32-bit) and lj
-- (64-bit): i32(a & b), i32(a | b), i32(a ~ b), i32(a << n) with n masked
-- to 0..31, logical right as i32((a % 2^32) >> n), and a ~>> n on int32 a.

local IR = require("lj.trace.ir")
local mem = require("lj.trace.opt.mem")

-- The module is callable (fold(J, op, t, a, b)) and carries the rules table
-- and the two special results.  A plain function cannot carry fields, so the
-- call is a metamethod.
local fold = { rules = {}, DROP = -1, FAIL = -2 }
local foldimpl
setmetatable(fold, {
	__call = function(self, ...) return foldimpl(...) end,
})

local T, OP, NAME, MODE = IR.T, IR.OP, IR.NAME, IR.MODE
local REF_BIAS, GUARD = IR.REF_BIAS, IR.GUARD
local TWO32, TWO31 = 4294967296, 2147483648
local rawmath = package and package.loaded and package.loaded["lj.rawmath"]
	or math
local floor, ceil = rawmath.floor, rawmath.ceil
local huge = 1/0
local numbits = IR.numbits

local function isconst(J, ref) return J.kref[ref] == true end
local function isguard(t) return t % 0x100 >= GUARD end
local function basetype(t) return t % 32 end

-- -------------------------------------------------------- 32-bit arithmetic
-- Native bit operators, normalized to int32 so LuaJIT's 32-bit width and
-- lj's 64-bit width produce the same result (see the portability note above).

local function i32(x)
	x = x % 4294967296
	if x >= 2147483648 then x = x - 4294967296 end
	return x
end

local function band(x, y) return i32(x & y) end
local function bor(x, y) return i32(x | y) end
local function bxor(x, y) return i32(x ~ y) end
local function bnot(x) return i32(~x) end
local function bshl(x, n) return i32(x << (n % 32)) end
local function bshr(x, n) return i32((x % TWO32) >> (n % 32)) end
local function bsar(x, n) return i32(x ~>> (n % 32)) end
local function brol(x, n)
	n = n % 32
	if n == 0 then return i32(x) end
	return i32((x << n) | ((x % TWO32) >> (32 - n)))
end
local function bror(x, n)
	n = n % 32
	if n == 0 then return i32(x) end
	return i32(((x % TWO32) >> n) | (x << (32 - n)))
end
local function bswap(x)
	x = x % TWO32
	return i32(((x & 0xFF) << 24) | ((x & 0xFF00) << 8)
		| ((x >> 8) & 0xFF00) | (x >> 24))
end

-- TOBIT rounds to nearest (even) through the classic 2^52+2^51 trick, then
-- keeps the low 32 bits of the resulting double's representation.
local TOBIT_ADD = 6755399441055744.0
local function num2bit(x)
	if x ~= x then return 0 end
	local _, lo = numbits(x + TOBIT_ADD)
	return i32(lo)
end

-- ------------------------------------------------------------- comparisons

local COMPARE = {}
for _, name in ipairs({
	"LT", "GE", "LE", "GT", "ULT", "UGE", "ULE", "UGT", "EQ", "NE", "ABC",
}) do
	COMPARE[name] = true
end

local function numcmp(a, b, name)
	if name == "EQ" then return a == b end
	if name == "NE" then return a ~= b end
	if name == "LT" then return a < b end
	if name == "GE" then return a >= b end
	if name == "LE" then return a <= b end
	if name == "GT" then return a > b end
	if name == "ULT" then return not (a >= b) end
	if name == "UGE" then return not (a < b) end
	if name == "ULE" then return not (a > b) end
	if name == "UGT" or name == "ABC" then return not (a <= b) end
end

local function uintcmp(a, b, name)
	local ua = a < 0 and a + TWO32 or a
	local ub = b < 0 and b + TWO32 or b
	if name == "EQ" then return a == b end
	if name == "NE" then return a ~= b end
	if name == "LT" then return a < b end
	if name == "GE" then return a >= b end
	if name == "LE" then return a <= b end
	if name == "GT" then return a > b end
	if name == "ULT" then return ua < ub end
	if name == "UGE" then return ua >= ub end
	if name == "ULE" then return ua <= ub end
	if name == "UGT" or name == "ABC" then return ua > ub end
end

--- The truth of comparing constant refs a and b under `name`, or nil when
--- the constants are of a kind the comparison cannot fold.
local function compare(J, name, a, b)
	local ta, tb = basetype(J.t[a]), basetype(J.t[b])
	local va, vb = J.kvals[a], J.kvals[b]
	local anum = ta == T.NUM or ta == T.INT
	local bnum = tb == T.NUM or tb == T.INT
	if anum and bnum and (ta ~= tb) then
		return numcmp(va, vb, name) -- mixed int/number
	elseif ta == T.INT and tb == T.INT then
		return uintcmp(va, vb, name)
	elseif ta == T.NUM and tb == T.NUM then
		return numcmp(va, vb, name)
	elseif ta == T.STR and tb == T.STR then
		if name == "EQ" then return va == vb end
		if name == "NE" then return va ~= vb end
		if name == "LT" then return va < vb end
		if name == "GE" then return va >= vb end
		if name == "LE" then return va <= vb end
		if name == "GT" then return va > vb end
		return nil
	elseif name == "EQ" or name == "NE" then
		local eq = va == vb
		return name == "EQ" and eq or not eq
	end
	return nil
end

-- ----------------------------------------------------- constant folding

local NUMARITH = { ADD = true, SUB = true, MUL = true, DIV = true,
	MOD = true, POW = true }
local INTARITH = { ADD = true, SUB = true, MUL = true, MOD = true }

local FPMFNS = {
	[IR.FPM.FLOOR] = floor,
	[IR.FPM.CEIL] = ceil,
	[IR.FPM.TRUNC] = function(x) return x < 0 and ceil(x) or floor(x) end,
	[IR.FPM.SQRT] = math.sqrt,
}

local function foldnum(name, x, y)
	if name == "ADD" then return x + y end
	if name == "SUB" then return x - y end
	if name == "MUL" then return x * y end
	if name == "DIV" then return x / y end
	if name == "MOD" then
		if y == 0 then return 0 / 0 end
		return x - floor(x / y) * y
	end
	if name == "POW" then return x ^ y end
	if name == "NEG" then return -x end
	if name == "ABS" then return math.abs(x) end
	if name == "MIN" then return x < y and x or y end
	if name == "MAX" then return x > y and x or y end
end

-- (a * b) mod 2^32 exactly: the double product of two int32s has up to 62
-- significant bits, but only the low 32 matter, so split into 16-bit halves.
local function mulint32(a, b)
	local ua, ub = a % TWO32, b % TWO32
	local al, ah = ua % 65536, floor(ua / 65536)
	local bl, bh = ub % 65536, floor(ub / 65536)
	local lo = al * bl
	local cross = (al * bh + ah * bl) % 65536
	return i32((lo + cross * 65536) % TWO32)
end

local function foldint(name, x, y)
	if name == "ADD" then return i32(x + y) end
	if name == "SUB" then return i32(x - y) end
	if name == "MUL" then return mulint32(x, y) end
	if name == "MOD" then
		if y == 0 then return nil end
		return i32(x - floor(x / y) * y)
	end
	if name == "NEG" then return i32(-x) end
	if name == "MIN" then return x < y and x or y end
	if name == "MAX" then return x > y and x or y end
end

local BITUNA = { BNOT = bnot, BSWAP = bswap }
local BITBIN = {
	BAND = band, BOR = bor, BXOR = bxor,
	BSHL = bshl, BSHR = bshr, BSAR = bsar, BROL = brol, BROR = bror,
}

local constFold -- forward; the fold entry point is below the rules table

constFold = function(J, op, t, a, b)
	local name = NAME[op]
	local tt = basetype(t)
	if COMPARE[name] then
		if not (isconst(J, a) and isconst(J, b)) then return nil end
		local cond = compare(J, name, a, b)
		if cond == nil then return nil end
		if cond then return fold.DROP else return fold.FAIL end
	end
	if tt == T.NUM and NUMARITH[name] then
		if not (isconst(J, a) and isconst(J, b)) then return nil end
		if basetype(J.t[a]) ~= T.NUM or basetype(J.t[b]) ~= T.NUM then
			return nil
		end
		return J:knum(foldnum(name, J.kvals[a], J.kvals[b]))
	end
	if tt == T.INT and INTARITH[name] then
		if not (isconst(J, a) and isconst(J, b)) then return nil end
		if basetype(J.t[a]) ~= T.INT or basetype(J.t[b]) ~= T.INT then
			return nil
		end
		local v = foldint(name, J.kvals[a], J.kvals[b])
		if v ~= nil then return J:kint(v) end
		return nil
	end
	if name == "NEG" or name == "ABS" then
		if not isconst(J, a) then return nil end
		if tt == T.NUM and basetype(J.t[a]) == T.NUM then
			return J:knum(foldnum(name, J.kvals[a]))
		end
		if name == "NEG" and tt == T.INT and basetype(J.t[a]) == T.INT then
			return J:kint(foldint(name, J.kvals[a]))
		end
		return nil
	end
	if name == "MIN" or name == "MAX" then
		if not (isconst(J, a) and isconst(J, b)) then return nil end
		if tt == T.NUM and basetype(J.t[a]) == T.NUM
			and basetype(J.t[b]) == T.NUM then
			return J:knum(foldnum(name, J.kvals[a], J.kvals[b]))
		end
		if tt == T.INT and basetype(J.t[a]) == T.INT
			and basetype(J.t[b]) == T.INT then
			return J:kint(foldint(name, J.kvals[a], J.kvals[b]))
		end
		return nil
	end
	if name == "FPMATH" then
		if tt ~= T.NUM or not isconst(J, a) then return nil end
		if basetype(J.t[a]) ~= T.NUM then return nil end
		local fn = FPMFNS[b]
		if not fn then return nil end
		return J:knum(fn(J.kvals[a]))
	end
	if BITUNA[name] then
		if tt ~= T.INT or not isconst(J, a) then return nil end
		if basetype(J.t[a]) ~= T.INT then return nil end
		return J:kint(BITUNA[name](J.kvals[a]))
	end
	if BITBIN[name] then
		if tt ~= T.INT or not (isconst(J, a) and isconst(J, b)) then
			return nil
		end
		if basetype(J.t[a]) ~= T.INT or basetype(J.t[b]) ~= T.INT then
			return nil
		end
		return J:kint(BITBIN[name](J.kvals[a], J.kvals[b]))
	end
	if name == "CONV" then
		if not isconst(J, a) then return nil end
		local src, dst = b % 32, floor(b / 32) % 32
		local ta = basetype(J.t[a])
		if src == T.INT and dst == T.NUM and ta == T.INT then
			return J:knum(J.kvals[a])
		elseif src == T.NUM and dst == T.INT and ta == T.NUM then
			local x = J.kvals[a]
			local xi = floor(x)
			if x ~= xi or x < -TWO31 or x > TWO31 - 1 then
				if isguard(t) then return fold.FAIL end
				return nil
			end
			return J:kint(xi)
		end
		return nil
	end
	if name == "TOBIT" then
		if not isconst(J, a) then return nil end
		local ta = basetype(J.t[a])
		if ta == T.INT then return a end
		if ta == T.NUM then return J:kint(num2bit(J.kvals[a])) end
		return nil
	end
	return nil
end

-- ------------------------------------------------------------ fold rules

local rules = fold.rules

rules["NEG/NEG/any"] = function(J, ins) return J.a[ins.a] end
rules["BNOT/BNOT/any"] = function(J, ins) return J.a[ins.a] end
rules["BSWAP/BSWAP/any"] = function(J, ins) return J.a[ins.a] end

rules["SUB/any/any"] = function(J, ins)
	if basetype(ins.t) == T.INT and ins.a == ins.b then
		return J:kint(0)
	end
	return nil
end

-- x + 0 ==> x, INT only: for numbers x+0 is not the identity (-0 vs +0).
rules["ADD/any/KINT"] = function(J, ins)
	if basetype(ins.t) ~= T.INT then return nil end
	if J.kvals[ins.b] == 0 then return ins.a end
	return nil
end

-- (x + k1) + k2 ==> x + (k1 + k2), INT only.
rules["ADD/ADD/KINT"] = function(J, ins)
	if basetype(ins.t) ~= T.INT then return nil end
	local inner = ins.a
	local k2 = J.kvals[J.b[inner]]
	if k2 == nil then return nil end
	return fold(J, OP.ADD, ins.t, J.a[inner], J:kint(J.kvals[ins.b] + k2))
end

-- x - 0 ==> x.  For a number, only +0: -0 would flip the sign.
rules["SUB/any/KINT"] = function(J, ins)
	if J.kvals[ins.b] == 0 then return ins.a end
	return nil
end

rules["SUB/any/KNUM"] = function(J, ins)
	local v = J.kvals[ins.b]
	if v == 0 and 1 / v > 0 then return ins.a end
	return nil
end

rules["MUL/any/KINT"] = function(J, ins)
	if J.kvals[ins.b] == 1 then return ins.a end
	return nil
end

rules["MUL/any/KNUM"] = function(J, ins)
	if J.kvals[ins.b] == 1 then return ins.a end
	return nil
end

rules["DIV/any/KNUM"] = function(J, ins)
	if J.kvals[ins.b] == 1 then return ins.a end
	return nil
end

rules["BAND/any/KINT"] = function(J, ins)
	if J.kvals[ins.b] == -1 then return ins.a end
	return nil
end

rules["BOR/any/KINT"] = function(J, ins)
	if J.kvals[ins.b] == 0 then return ins.a end
	return nil
end

rules["BXOR/any/KINT"] = function(J, ins)
	if J.kvals[ins.b] == 0 then return ins.a end
	return nil
end

rules["BXOR/any/any"] = function(J, ins)
	if ins.a == ins.b then return J:kint(0) end
	return nil
end

for _, name in ipairs({ "BSHL", "BSHR", "BSAR", "BROL", "BROR" }) do
	rules[name .. "/any/KINT"] = function(J, ins)
		if J.kvals[ins.b] == 0 then return ins.a end
		return nil
	end
end

-- INT -> NUM -> INT round trips.  NUM -> INT must be guarded for the first
-- direction, or truncation would lose the fractional part.
rules["CONV/CONV/any"] = function(J, ins)
	local inner = ins.a
	local mode, imode = ins.b, J.b[inner]
	local src, dst = mode % 32, floor(mode / 32) % 32
	local isrc, idst = imode % 32, floor(imode / 32) % 32
	if dst == T.NUM and src == T.INT and isrc == T.NUM and idst == T.INT
		and isguard(J.t[inner]) then
		return J.a[inner]
	end
	if dst == T.INT and src == T.NUM and isrc == T.INT and idst == T.NUM then
		return J.a[inner]
	end
	return nil
end

-- ------------------------------------------------------------ the entry

local function operandOp(J, ref)
	if type(ref) ~= "number" then return "any" end
	if ref >= REF_BIAS or J.kref[ref] then return NAME[J.op[ref]] end
	return "any"
end

local function tryrules(J, op, t, a, b)
	local name = NAME[op]
	local la, lb = operandOp(J, a), operandOp(J, b)
	local keys = {
		name .. "/" .. la .. "/" .. lb,
		name .. "/any/" .. lb,
		name .. "/" .. la .. "/any",
		name .. "/any/any",
	}
	local ins = { op = op, t = t, a = a, b = b, name = name }
	local seen = {}
	for i = 1, 4 do
		local key = keys[i]
		if not seen[key] then
			seen[key] = true
			local fn = rules[key]
			if fn then
				local result = fn(J, ins)
				if result ~= nil then return result end
			end
		end
	end
	return nil
end

local function cse(J, op, t, a, b)
	local ref = J.chain[op]
	local lim = a
	if b > lim then lim = b end
	while ref > lim do
		if J.t[ref] == t and J.a[ref] == a and J.b[ref] == b then
			return ref
		end
		ref = J.prev[ref]
	end
	return nil
end

--- Fold and emit one instruction.  The order is: constant folding, pattern
--- rules/identities, constant-to-the-right canonicalization, CSE, emit.
foldimpl = function(J, op, t, a, b)
	if type(op) ~= "number" then
		op = OP[op]
		if op == nil then error("fold: unknown op", 2) end
	end
	if a == nil then a = 0 end
	if b == nil then b = 0 end
	local result = constFold(J, op, t, a, b)
	if result ~= nil then return result end
	result = tryrules(J, op, t, a, b)
	if result ~= nil then return result end
	local m = MODE[op]
	-- Load forwarding/CSE (mem.lua): a load whose value is already known
	-- folds to that ref, which hoists invariant table-shape loads out of the
	-- copied loop body.
	if m.load then
		result = mem.fwd(J, op, t, a, b)
		if result ~= nil then return result end
	end
	if m.commutative and isconst(J, a) and not isconst(J, b) then
		return fold(J, op, t, b, a)
	end
	if m.cse then
		result = cse(J, op, t, a, b)
		if result ~= nil then return result end
	end
	return J:emit(op, t, a, b)
end

return fold
