-- The tracing IR (src/trace/ir.lua), constant folding / identities / CSE
-- (src/trace/opt/fold.lua) and dead code elimination (src/trace/opt/dce.lua).
--
-- These modules run on the LuaJIT host under `lde test` and later inside lj,
-- so the cases stick to plain Lua 5.1 values and compare refs and values
-- rather than depending on any host-only facility.
local test = require("lde-test")
local IR = require("lj.trace.ir")
local fold = require("lj.trace.opt.fold")
local dce = require("lj.trace.opt.dce")

local T, OP = IR.T, IR.OP
local DROP, FAIL = fold.DROP, fold.FAIL

--- The Lua value behind a constant ref.
local function kval(J, ref) return J:kval(ref) end

--- Fold a constant instruction and return its constant ref.
local function cfold(J, op, t, a, b) return fold(J, op, t, a, b) end

-- ------------------------------------------------------------ op table

test.it("ops keep PLAN order and expose name/id maps", function()
	test.equal(IR.OP.LT, 0)
	test.equal(IR.OP.ADD, 12)
	-- Ops appended after the PLAN set: side-trace link/exit, the call
	-- argument chain node and the frame-slot store.
	test.equal(IR.OP.LINK, IR.OPN - 4)
	test.equal(IR.OP.EXIT, IR.OPN - 3)
	test.equal(IR.OP.CARG, IR.OPN - 2)
	test.equal(IR.OP.SSTORE, IR.OPN - 1)
	for id = 0, IR.OPN - 1 do
		test.equal(IR.OP[IR.NAME[id]], id)
	end
	test.equal(IR.REF_BIAS, 0x8000)
	test.equal(IR.GUARD, 0x80)
end)

test.it("modes describe operands, purity and side effects", function()
	local add = IR.MODE[IR.OP.ADD]
	test.equal(add.a, "ref")
	test.equal(add.b, "ref")
	test.truthy(add.commutative)
	test.truthy(add.cse)
	test.falsy(add.guard)

	test.truthy(IR.MODE[IR.OP.LT].guard)
	test.truthy(IR.MODE[IR.OP.ASTORE].store)
	test.truthy(IR.MODE[IR.OP.SSTORE].store)
	test.equal(IR.MODE[IR.OP.SSTORE].a, "lit")
	test.truthy(IR.MODE[IR.OP.TNEW].alloc)
	test.truthy(IR.MODE[IR.OP.CALLS].call)
	test.truthy(IR.MODE[IR.OP.CALLS].store)
	test.falsy(IR.MODE[IR.OP.ALOAD].cse)
	test.falsy(IR.MODE[IR.OP.LOOP].cse)
	test.equal(IR.MODE[IR.OP.SLOAD].a, "lit")
	test.equal(IR.MODE[IR.OP.FPMATH].b, "lit")
end)

-- ------------------------------------------------------------ constants

test.it("integer constants intern, wrap to int32 and stay below the bias", function()
	local J = IR.new()
	local a, b = J:kint(5), J:kint(5)
	test.equal(a, b)
	test.notEqual(a, J:kint(6))
	test.equal(J:kint(0x80000000), J:kint(-0x80000000))
	test.equal(J:kint(0x100000001), J:kint(1))
	test.truthy(a < IR.REF_BIAS)
	test.equal(J.t[a], T.INT)
	test.equal(kval(J, a), 5)
	test.truthy(J:isk(a))
end)

test.it("numbers intern by exact bits: -0.0 differs from 0.0, NaN is one", function()
	local J = IR.new()
	local zero, nzero = J:knum(0.0), J:knum(-0.0)
	test.notEqual(zero, nzero)
	test.equal(1 / kval(J, zero), math.huge)
	test.equal(1 / kval(J, nzero), -math.huge)
	test.notEqual(J:knum(1.5), J:knum(1.5000000000000002))
	test.equal(J:knum(1.5), J:knum(1.5))

	local nan1 = J:knum(0 / 0)
	local nan2 = J:knum(-(0 / 0))
	test.equal(nan1, nan2)
	test.truthy(kval(J, nan1) ~= kval(J, nan1), "stored value is still NaN")
	test.equal(J:knum(math.huge), J:knum(1 / 0))
	test.notEqual(J:knum(math.huge), J:knum(-math.huge))
end)

test.it("GC, pointer and primitive constants intern by identity/value", function()
	local J = IR.new()
	test.equal(J:kgc("abc", T.STR), J:kgc("abc", T.STR))
	local t1, t2 = {}, {}
	test.equal(J:kgc(t1, T.TAB), J:kgc(t1, T.TAB))
	test.notEqual(J:kgc(t1, T.TAB), J:kgc(t2, T.TAB))
	test.equal(kval(J, J:kgc(t1, T.TAB)), t1)

	test.equal(J:kptr(0x1000), J:kptr(0x1000))
	test.notEqual(J:kptr(0x1000), J:kptr(0x1008))

	local nil1, nil2 = J:kpri(T.NIL), J:kpri(T.NIL)
	test.equal(nil1, nil2)
	test.equal(kval(J, nil1), nil)
	test.equal(kval(J, J:kpri(T.FALSE)), false)
	test.equal(kval(J, J:kpri(T.TRUE)), true)
	test.notEqual(J:kpri(T.TRUE), J:kpri(T.FALSE))
	test.equal(J.t[nil1], T.NIL)
	test.equal(kval(J, J:knull()), nil)

	test.falsy(J:isk(J:emit("NOP", T.NIL)))
end)

test.it("snapshots copy the entry and frame arrays", function()
	local J = IR.new()
	local a = J:emit("SLOAD", T.INT, 0, 0)
	local entries = { { 3, a } }
	local frames = { { J:kgc("f", T.FUNC), 12, 4 } }
	local no = J:snapshot(42, entries, frames)
	test.equal(no, 1)
	test.equal(J.snaps[no].pc, 42)
	test.equal(J.snaps[no].nslots, 1)
	test.equal(J.snaps[no].entries[1][1], 3)
	test.equal(J.snaps[no].entries[1][2], a)
	test.equal(J.snaps[no].frames[1][2], 12)
	entries[1][2] = 0
	frames[1][2] = 99
	test.equal(J.snaps[no].entries[1][2], a)
	test.equal(J.snaps[no].frames[1][2], 12)
end)

test.it("dump prints one -jdump-style line per instruction", function()
	local J = IR.new()
	local a = J:emit("SLOAD", T.INT, 0, 0)
	local b = J:emit("ADD", T.INT, a, a)
	local c = J:emit("PHI", T.INT, b, b)
	J:emit("LOOP", T.NIL)
	test.equal(J:dump(), table.concat({
		"0001    int SLOAD  +0 +0",
		"0002    int ADD    0001 0001",
		"0003    int PHI    0002 0002",
		"0004    nil LOOP",
	}, "\n"))
	-- A constant operand is shown by value; a literal with a leading +.
	local K = IR.new()
	local k = K:kint(7)
	local a2 = K:emit("SLOAD", T.INT, 0, 0)
	K:emit("ADD", T.INT, a2, k)
	test.includes(K:dump(), "0002    int ADD    0001 7")
end)

-- -------------------------------------------------------- numeric folding

test.it("constant-folds number arithmetic with Lua MOD and POW", function()
	local J = IR.new()
	local function f(op, a, b)
		return kval(J, cfold(J, op, T.NUM, J:knum(a), J:knum(b)))
	end
	test.equal(f("ADD", 1.5, 2.25), 3.75)
	test.equal(f("SUB", 1.5, 2.25), -0.75)
	test.equal(f("MUL", 1.5, 2.0), 3.0)
	test.equal(f("DIV", 7.0, 2.0), 3.5)
	test.equal(f("MOD", 7.0, 3.0), 1.0)
	test.equal(f("MOD", -7.0, 3.0), 2.0)
	test.equal(f("MOD", 7.0, -3.0), -2.0)
	test.equal(f("POW", 2.0, 10.0), 1024.0)
	test.equal(f("MIN", 2.0, 3.0), 2.0)
	test.equal(f("MAX", 2.0, 3.0), 3.0)
	local neg = cfold(J, "NEG", T.NUM, J:knum(2.5), 0)
	test.equal(kval(J, neg), -2.5)
	test.equal(kval(J, cfold(J, "ABS", T.NUM, J:knum(-2.5), 0)), 2.5)
	local floor = cfold(J, "FPMATH", T.NUM, J:knum(1.7), IR.FPM.FLOOR)
	test.equal(kval(J, floor), 1)
	local sqrt = cfold(J, "FPMATH", T.NUM, J:knum(9.0), IR.FPM.SQRT)
	test.equal(kval(J, sqrt), 3)
end)

test.it("constant-folds int arithmetic with 32-bit wraparound", function()
	local J = IR.new()
	local function f(op, a, b)
		return kval(J, cfold(J, op, T.INT, J:kint(a), J:kint(b)))
	end
	test.equal(f("ADD", 0x7fffffff, 1), -0x80000000)
	test.equal(f("SUB", 0, 1), -1)
	test.equal(f("MUL", 65536, 65536), 0)
	-- The exact product has more than 53 significant bits; only its low 32
	-- may reach the result, so this catches a double-multiply mistake.
	test.equal(f("MUL", 0x7fffffff, 0x7fffffff), 1)
	test.equal(f("MUL", -308332977, 2053059652), 1118009596)
	test.equal(f("MOD", -5, 3), 1)
	test.equal(f("MOD", 5, -3), -1)
	test.equal(f("MIN", -1, 2), -1)
	test.equal(f("MAX", -1, 2), 2)
	test.equal(kval(J, cfold(J, "NEG", T.INT, J:kint(5), 0)), -5)
	test.equal(kval(J, cfold(J, "NEG", T.INT, J:kint(-0x80000000), 0)),
		-0x80000000)
end)

test.it("constant-folds the bit operations with TOBIT semantics", function()
	local J = IR.new()
	local function f(op, a, b)
		return kval(J, cfold(J, op, T.INT, J:kint(a), J:kint(b)))
	end
	test.equal(f("BAND", 0xf0f0, 0x0ff0), 0x00f0)
	test.equal(f("BOR", 0xf000, 0x0f), 0xf00f)
	test.equal(f("BXOR", 0xff, 0x0f), 0xf0)
	test.equal(f("BSHL", 1, 31), -0x80000000)
	test.equal(f("BSHR", -1, 1), 0x7fffffff)
	test.equal(f("BSAR", -8, 2), -2)
	test.equal(f("BROL", 1, 4), 16)
	test.equal(f("BROR", 16, 4), 1)
	test.equal(kval(J, cfold(J, "BNOT", T.INT, J:kint(0), 0)), -1)
	test.equal(kval(J, cfold(J, "BSWAP", T.INT, J:kint(0x11223344), 0)),
		0x44332211)
end)

test.it("TOBIT rounds to nearest even and keeps the low 32 bits", function()
	local J = IR.new()
	local function tobit(x)
		return kval(J, cfold(J, "TOBIT", T.INT, J:knum(x), 0))
	end
	test.equal(tobit(1.9), 2)
	test.equal(tobit(-1.9), -2)
	test.equal(tobit(0.5), 0)
	test.equal(tobit(1.5), 2)
	test.equal(tobit(4294967297), 1)
	test.equal(tobit(1e300), -2013235812)
	test.equal(tobit(0 / 0), 0)
end)

-- ---------------------------------------------------------- conversions

test.it("constant-folds CONV in both directions and fails a bad guard", function()
	local J = IR.new()
	local to_num = IR.convmode(T.INT, T.NUM)
	local to_int = IR.convmode(T.NUM, T.INT)

	local n = cfold(J, "CONV", T.NUM, J:kint(-3), to_num)
	test.equal(J.t[n], T.NUM)
	test.equal(kval(J, n), -3)

	local i = cfold(J, "CONV", T.INT, J:knum(3.0), to_int)
	test.equal(J.t[i], T.INT)
	test.equal(kval(J, i), 3)

	local guarded = cfold(J, "CONV", T.INT + IR.GUARD, J:knum(3.5), to_int)
	test.equal(guarded, FAIL)
	test.equal(cfold(J, "CONV", T.INT + IR.GUARD, J:knum(3.0), to_int) ~= FAIL,
		true)
end)

-- --------------------------------------------------------- comparisons

test.it("constant comparisons drop true guards and fail false ones", function()
	local J = IR.new()
	local k1, k2 = J:kint(1), J:kint(2)
	local g = T.INT + IR.GUARD
	test.equal(cfold(J, "LT", g, k1, k2), DROP)
	test.equal(cfold(J, "LT", g, k2, k1), FAIL)
	test.equal(cfold(J, "GE", g, k2, k1), DROP)
	test.equal(cfold(J, "EQ", g, k1, k1), DROP)
	test.equal(cfold(J, "EQ", g, k1, k2), FAIL)
	test.equal(cfold(J, "NE", g, k1, k2), DROP)
	test.equal(cfold(J, "ULT", g, J:kint(-1), k1), FAIL)
	test.equal(cfold(J, "UGT", g, J:kint(-1), k1), DROP)
	-- ABC guards "array size > key" unsigned.
	test.equal(cfold(J, "ABC", g, J:kint(5), J:kint(2)), DROP)
	test.equal(cfold(J, "ABC", g, J:kint(2), J:kint(5)), FAIL)

	local ng = T.NUM + IR.GUARD
	local nan = J:knum(0 / 0)
	test.equal(cfold(J, "LT", ng, J:knum(1), J:knum(2)), DROP)
	test.equal(cfold(J, "ULT", ng, nan, J:knum(1)), DROP)
	test.equal(cfold(J, "EQ", ng, nan, nan), FAIL)
end)

-- ---------------------------------------------------------- identities

test.it("applies the INT and NUM algebraic identities", function()
	local J = IR.new()
	local x = J:emit("SLOAD", T.INT, 0, 0)
	local n = J:emit("SLOAD", T.NUM, 0, 0)

	test.equal(fold(J, "ADD", T.INT, J:kint(0), x), x)
	test.equal(fold(J, "ADD", T.INT, x, J:kint(0)), x)
	local nz = fold(J, "ADD", T.NUM, J:knum(0.0), n)
	test.notEqual(nz, n, "x + 0 is not an identity for numbers")
	test.equal(J.op[nz], OP.ADD)

	test.equal(fold(J, "SUB", T.INT, x, J:kint(0)), x)
	test.equal(fold(J, "SUB", T.NUM, n, J:knum(0.0)), n)
	local negzero = J:knum(-0.0)
	test.notEqual(fold(J, "SUB", T.NUM, n, negzero), n)

	test.equal(fold(J, "MUL", T.INT, x, J:kint(1)), x)
	test.equal(fold(J, "MUL", T.NUM, n, J:knum(1)), n)
	test.equal(fold(J, "DIV", T.NUM, n, J:knum(1)), n)

	test.equal(kval(J, fold(J, "SUB", T.INT, x, x)), 0)
	local numsub = fold(J, "SUB", T.NUM, n, n)
	test.notEqual(numsub, n)
	test.equal(J.op[numsub], OP.SUB)

	local neg = fold(J, "NEG", T.INT, x, 0)
	test.equal(fold(J, "NEG", T.INT, neg, 0), x)
	local bnot = fold(J, "BNOT", T.INT, x, 0)
	test.equal(fold(J, "BNOT", T.INT, bnot, 0), x)

	test.equal(fold(J, "BAND", T.INT, x, J:kint(-1)), x)
	test.equal(fold(J, "BOR", T.INT, x, J:kint(0)), x)
	test.equal(fold(J, "BXOR", T.INT, x, J:kint(0)), x)
	test.equal(kval(J, fold(J, "BXOR", T.INT, x, x)), 0)
	for _, op in ipairs({ "BSHL", "BSHR", "BSAR", "BROL", "BROR" }) do
		test.equal(fold(J, op, T.INT, x, J:kint(0)), x)
	end
end)

test.it("reassociates int constant chains", function()
	local J = IR.new()
	local x = J:emit("SLOAD", T.INT, 0, 0)
	local first = fold(J, "ADD", T.INT, x, J:kint(2))
	local second = fold(J, "ADD", T.INT, first, J:kint(3))
	test.equal(J.op[second], OP.ADD)
	test.equal(J.a[second], x)
	test.equal(kval(J, J.b[second]), 5)
end)

test.it("folds INT->NUM->INT conversions through the rule table", function()
	local J = IR.new()
	local x = J:emit("SLOAD", T.INT, 0, 0)
	local to_num = IR.convmode(T.INT, T.NUM)
	local to_int = IR.convmode(T.NUM, T.INT)
	local inner = fold(J, "CONV", T.NUM, x, to_num)
	test.equal(J.op[inner], OP.CONV)
	test.equal(fold(J, "CONV", T.INT, inner, to_int), x)
end)

-- ---------------------------------------------------------------- CSE

test.it("CSE returns the first identical instruction and misses differ", function()
	local J = IR.new()
	local x = J:emit("SLOAD", T.INT, 0, 0)
	local y = J:emit("SLOAD", T.INT, 1, 0)
	local a = fold(J, "ADD", T.INT, x, y)
	test.equal(fold(J, "ADD", T.INT, x, y), a)
	-- Different result type: not the same expression.
	local b = fold(J, "ADD", T.NUM, x, y)
	test.notEqual(b, a)
	test.equal(J.op[b], OP.ADD)
	-- Canonicalization puts the constant on the right, so both orders common.
	local c = fold(J, "ADD", T.INT, J:kint(2), y)
	test.equal(fold(J, "ADD", T.INT, y, J:kint(2)), c)
end)

-- ---------------------------------------------------------------- DCE

test.it("DCE removes unused pure instructions, keeps guards and snapshots", function()
	local J = IR.new()
	local k = J:kint(1)
	local dead = fold(J, "ADD", T.INT, J:emit("SLOAD", T.INT, 0, 0),
		J:emit("SLOAD", T.INT, 1, 0))
	local guard = J:emit("LT", T.INT + IR.GUARD, k, k)
	local keep = J:emit("SUB", T.INT, J:emit("SLOAD", T.INT, 2, 0), k)
	local stored = J:emit("SUB", T.INT, J:emit("SLOAD", T.INT, 3, 0), k)
	local store = J:emit("ASTORE", T.NIL, J:emit("SLOAD", T.TAB, 0, 0), stored)
	J:snapshot(7, { { 1, keep } }, { { J:kgc("f", T.FUNC), 0, 0 } })

	dce(J)
	test.equal(J.op[dead], OP.NOP)
	test.equal(J.op[guard], OP.LT, "a guard is a trace exit and must survive")
	test.equal(J.op[keep], OP.SUB, "a snapshot-referenced value must survive")
	test.equal(J.op[stored], OP.SUB, "a store operand must survive")
	test.equal(J.op[store], OP.ASTORE, "a store must survive")
	test.equal(J.snaps[1].entries[1][2], keep)
	-- The rebuilt chain no longer contains the NOP.
	test.equal(J.chain[OP.ADD], 0)
	test.equal(J.chain[OP.SUB], stored)
end)

test.it("DCE leaves constants alone", function()
	local J = IR.new()
	local k = J:kint(3)
	local dead = J:emit("SLOAD", T.INT, 0, 0)
	dce(J)
	test.equal(J.op[dead], OP.NOP)
	test.equal(J.op[k], OP.KINT)
	test.equal(kval(J, k), 3)
end)

-- --------------------------------------------------------------- misuse

test.it("kval rejects non-constant refs and kint rejects fractions", function()
	local J = IR.new()
	local x = J:emit("SLOAD", T.INT, 0, 0)
	test.falsy(pcall(J.kval, J, x))
	test.falsy(pcall(J.kint, J, 1.5))
end)

test.it("drop and fail are distinct sentinels outside the ref space", function()
	test.truthy(DROP < 0)
	test.truthy(FAIL < 0)
	test.notEqual(DROP, FAIL)
end)
