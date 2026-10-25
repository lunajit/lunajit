-- math.fmod must truncate like C (the result keeps the dividend's sign) and
-- math.randomseed must reseed libc's rand() sequence.  Both are Lua 5.1
-- compatibility points: the old fmod used floor division and randomseed was a
-- no-op.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string
local function out(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Runs `expr` through print() so multiple results are visible.
---@param expr string
---@param prelude? string
---@return string
local function p(expr, prelude)
	return out((prelude or "") .. " print(" .. expr .. ")")
end

-- ============================================================================
-- math.fmod: C truncates the quotient, floor-based modulo does not
-- ============================================================================

test.it("fmod keeps the dividend's sign", function()
	test.equal(p("math.fmod(-5, 3), math.fmod(5, -3), math.fmod(-5, -3), math.fmod(5, 3)"),
		"-2\t2\t-2\t2")
end)

test.it("fmod handles fractional operands", function()
	test.equal(p("math.fmod(5.5, 2), math.fmod(-5.5, 2), math.fmod(5.5, -2)"),
		"1.5\t-1.5\t1.5")
end)

test.it("fmod keeps the sign of an exact multiple's zero", function()
	test.equal(p("math.fmod(0, 3), math.fmod(9, 3), math.fmod(-9, 3), math.fmod(-0.0, 3)"),
		"0\t0\t-0\t-0")
end)

test.it("fmod is exact for large dividends", function()
	-- 10^18 = 1 mod 7, and fmod is exact even though x/y is not.
	test.equal(p("math.fmod(1e18, 7), math.fmod(-1e18, 7), math.fmod(1e300, 7)"),
		"1\t-1\t1")
end)

test.it("fmod leaves a tiny dividend alone", function()
	test.equal(p("math.fmod(1e-300, 3)"), "1e-300")
end)

test.it("fmod with an infinite divisor returns the dividend", function()
	test.equal(p("math.fmod(5, math.huge), math.fmod(-5, math.huge)"), "5\t-5")
end)

test.it("fmod is NaN for a zero divisor or an infinite dividend", function()
	-- A NaN is unordered, so it fails <, > and == alike.
	test.equal(out([[
		local fmod = math.fmod
		local function isnan(v) return not (v < 0 or v > 0 or v == 0) end
		local a = fmod(1, 0)
		local b = fmod(0, 0)
		local c = fmod(math.huge, 5)
		local d = fmod(5, 0 / 0)
		print(isnan(a), isnan(b), isnan(c), isnan(d))
	]]), "true\ttrue\ttrue\ttrue")
end)

test.it("floor, ceil and sqrt are still the C functions", function()
	test.equal(p("math.floor(-1.5), math.ceil(-1.5), math.sqrt(9)"), "-2\t-1\t3")
end)

-- ============================================================================
-- math.randomseed: srand-backed, same seed gives the same sequence
-- ============================================================================

test.it("randomseed restarts the same sequence", function()
	test.equal(out([[
		math.randomseed(12345)
		local a1, a2, a3 = math.random(), math.random(), math.random()
		math.randomseed(12345)
		local b1, b2, b3 = math.random(), math.random(), math.random()
		print(a1 == b1, a2 == b2, a3 == b3)
	]]), "true\ttrue\ttrue")
end)

test.it("randomseed truncates a fractional seed toward zero", function()
	test.equal(out([[
		math.randomseed(3.9)
		local a = math.random()
		math.randomseed(3)
		local b = math.random()
		print(a == b)
	]]), "true")
end)

test.it("randomseed converts a negative seed modulo 2^32", function()
	-- luaL_checkint's cast is toward zero and srand takes an unsigned int, so
	-- -1 is srand(4294967295).
	test.equal(out([[
		math.randomseed(-1)
		local a1, a2 = math.random(), math.random()
		math.randomseed(4294967295)
		local b1, b2 = math.random(), math.random()
		print(a1 == b1, a2 == b2)
	]]), "true\ttrue")
end)

test.it("randomseed defines a NaN or infinite seed as 0", function()
	test.equal(out([[
		math.randomseed(0 / 0)
		local a = math.random()
		math.randomseed(math.huge)
		local b = math.random()
		math.randomseed(0)
		local c = math.random()
		print(a == c, b == c)
	]]), "true\ttrue")
end)

test.it("randomseed rejects a non-number seed", function()
	test.equal(out([[
		local ok, err = pcall(function() math.randomseed("x") end)
		local none, errNone = pcall(function() math.randomseed() end)
		print(ok, string.find(err, "number expected") ~= nil,
			none, string.find(errNone, "no value") ~= nil)
	]]), "false\ttrue\tfalse\ttrue")
end)

test.it("randomseed coerces a numeric string like Lua 5.1", function()
	test.equal(out([[
		math.randomseed("123")
		local a = math.random()
		math.randomseed(123)
		local b = math.random()
		print(a == b)
	]]), "true")
end)

test.it("random stays in range after seeding", function()
	test.equal(out([[
		math.randomseed(1)
		local ok = true
		for i = 1, 10000 do
			local unit = math.random()
			if unit < 0 or unit >= 1 then ok = false end
			local one = math.random(10)
			if one < 1 or one > 10 then ok = false end
			local span = math.random(-5, 5)
			if span < -5 or span > 5 then ok = false end
		end
		print(ok)
	]]), "true")
end)
