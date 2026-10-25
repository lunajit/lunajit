-- The fresh-table scalar replacement (jit.analysis.sink / jit.emit.sink):
-- a NEWTAB whose only uses are constant-string SETFIELD/GETFIELD in a
-- straight-line live range keeps its fields in frame slots, and the table is
-- materialized at the region exits (and only there).  These tests pin the
-- observable semantics: the results, the exit materialization, the bail path
-- and both bisection knobs.

local test = require("lde-test")
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

local function bytecode(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- Runs `src` on the VM, returning stdout (trailing newline stripped),
--- stderr, and the exit code.
local function run(src, env)
	local code, stdout, stderr = process.exec(VM, { "-" },
		{ stdin = bytecode(src), env = env })
	return code, ((stdout or ""):gsub("\n$", "")), stderr or ""
end

--- Runs `src`, insisting on a clean exit, and returns stdout and stderr.
local function out(src, env)
	local code, stdout, stderr = run(src, env)
	if code ~= 0 then error(stderr or "vm failed") end
	return stdout, stderr
end

-- A loop body whose table is only touched through two constant fields.  This
-- is the shape the proof accepts; n must be large enough for the hot loop to
-- compile.
local SUM = [[
local function sum(n)
	local s = 0
	for i = 1, n do
		local t = {}
		t.x = i
		t.y = i * 2
		s = s + t.x + t.y
	end
	return s
end
print(sum(20000), sum(3), sum(0))
]]

local EXPECT_SUM = "600030000\t18\t0"

test.it("a fresh-table loop computes the same result with the sink on and off", function()
	test.equal(out(SUM), EXPECT_SUM)
	test.equal(out(SUM, { LJ_NOSINK = "1" }), EXPECT_SUM)
	test.equal(out(SUM, { LJ_NOREGION = "1" }), EXPECT_SUM)
	test.equal(out(SUM, { LJ_NOJIT = "1" }), EXPECT_SUM)
end)

test.it("the sink is engaged, and LJ_NOSINK refuses it", function()
	local _, stderr = out(SUM, { LJ_SINKDEBUG = "1" })
	test.includes(stderr, "sink: 1 table(s), region")
	local _, nostderr = out(SUM, { LJ_SINKDEBUG = "1", LJ_NOSINK = "1" })
	test.falsy(nostderr:find("sink:", 1, true))
end)

test.it("keeps sinking when the loop body also compares against a constant", function()
	-- B2's EQK/LTK/LEK are harmless to a virtual table: they read the
	-- register operand and treat the constant index as a constant.  A region
	-- that both sinks `t` and runs `i < 100000` must still elide the NEWTAB,
	-- with and without the compare-constant opcodes.
	local src = [[
local function sum(n)
	local s = 0
	for i = 1, n do
		local t = {}
		t.x = i
		t.y = i * 2
		s = s + t.x + t.y
		if i < 100000 then s = s + 1 end
	end
	return s
end
print(sum(20000), sum(3))
]]
	local expect = "600050000\t21"
	test.equal(out(src), expect)
	test.equal(out(src, { LJ_NOCMPK = "1" }), expect)
	test.equal(out(src, { LJ_NOSINK = "1" }), expect)
	local _, stderr = out(src, { LJ_SINKDEBUG = "1" })
	test.includes(stderr, "sink: 1 table(s), region")
end)

test.it("materializes the table the register holds after the region exits", function()
	local src = [[
local function last(n)
	local t
	local s = 0
	for i = 1, n do
		t = {}
		t.x = i
		t.y = -i
		s = s + t.x
	end
	return t, s
end
local t, s = last(5000)
print(type(t), t.x, t.y, s)
]]
	local stdout = out(src)
	test.equal(stdout, "table\t5000\t-5000\t12502500")
end)

test.it("materializes before bailing out of the middle of the live range", function()
	-- `a == b` on two tables makes the region hand the comparison back to the
	-- interpreter (the __eq protocol), which is a bail between the NEWTAB and
	-- the last GETFIELD.  The resume pc must survive the materialization's
	-- runtime calls, and the register must hold the table with the fields
	-- written so far.
	local src = [[
local function bails(n)
	local s = 0
	local a, b = {}, {}
	for i = 1, n do
		local t = {}
		t.x = i
		local eq = (a == b)
		s = s + t.x
		if eq then s = s + 1000000 end
	end
	return s
end
local function same(n)
	local s = 0
	local a = {}
	for i = 1, n do
		local t = {}
		t.x = i
		if a == a then s = s + 1 end
		s = s + t.x
	end
	return s
end
local n = 20000
print(bails(n), same(n))
]]
	local stdout = out(src)
	local n = 20000
	test.equal(stdout, string.format("%d\t%d", n * (n + 1) / 2, n * (n + 1) / 2 + n))
end)

test.it("leaves an escaping table alone", function()
	local src = [[
local function escape(n)
	local out = {}
	for i = 1, n do
		local t = {}
		t.x = i
		out[i] = t
	end
	return out
end
local o = escape(2000)
print(#o, o[1].x, o[2000].x, o[1] ~= o[2])
]]
	local stdout, stderr = out(src, { LJ_SINKDEBUG = "1" })
	test.equal(stdout, "2000\t1\t2000\ttrue")
	test.falsy(stderr:find("sink:", 1, true))
end)

test.it("leaves dynamic keys, length and iteration alone", function()
	local src = [[
local function dyn(n)
	local s = 0
	for i = 1, n do
		local t = {}
		t[i % 2 == 0 and "e" or "o"] = i
		t[1] = i
		t[2] = i
		s = s + (t.o or 0) + #t
	end
	return s
end
print(dyn(1000))
]]
	local stdout = out(src)
	-- odd i (500 of them) add i, every iteration adds #t == 2
	test.equal(stdout, tostring(500 * 500 + 1000 * 2))
end)

test.it("keeps unset and nil fields nil", function()
	local src = [[
local function nilf(n)
	local s = 0
	for i = 1, n do
		local t = {}
		t.a = nil
		t.b = 5
		t.a = i
		t.b = 6
		s = s + t.b + (t.a or 0) + (t.zzz == nil and 1 or 0)
	end
	return s
end
print(nilf(1000))
]]
	test.equal(out(src), tostring(1000 * 6 + 500500 + 1000))
end)

-- Two fresh tables in one straight-line body: both live ranges are proved
-- independently, each table owns its state and field slots, and both are
-- materialized at the exits.  The literal `{x = i, y = i + 1}` carries the
-- compiler's size hints, which the materialization replays.
local PAIR = [[
local function pairsum(n)
	local s = 0
	for i = 1, n do
		local a = { x = i, y = i + 1 }
		local b = {}
		b.x = i * 2
		b.y = i * 3
		s = s + a.x + a.y + b.x + b.y
	end
	return s
end
print(pairsum(20000), pairsum(3), pairsum(0))
]]

local EXPECT_PAIR = "1400090000\t45\t0"

test.it("sinks several fresh tables in one region, and LJ_NOSINKMULTI restores the single-table rule", function()
	test.equal(out(PAIR), EXPECT_PAIR)
	test.equal(out(PAIR, { LJ_NOSINK = "1" }), EXPECT_PAIR)
	test.equal(out(PAIR, { LJ_NOSINKMULTI = "1" }), EXPECT_PAIR)
	test.equal(out(PAIR, { LJ_NOJIT = "1" }), EXPECT_PAIR)
	local _, stderr = out(PAIR, { LJ_SINKDEBUG = "1" })
	test.includes(stderr, "sink: 2 table(s), region")
	local _, one = out(PAIR, { LJ_SINKDEBUG = "1", LJ_NOSINKMULTI = "1" })
	test.falsy(one:find("sink:", 1, true))
end)

test.it("materializes both tables the registers hold after the region exits", function()
	local src = [[
local function last(n)
	local a, b
	local s = 0
	for i = 1, n do
		a = { x = i, y = -i }
		b = { x = i + 1 }
		s = s + a.x + b.x
	end
	return a, b, s
end
local a, b, s = last(5000)
print(type(a), a.x, a.y, type(b), b.x, a ~= b, s)
]]
	local stdout = out(src)
	test.equal(stdout, "table\t5000\t-5000\ttable\t5001\ttrue\t25010000")
end)

test.it("leaves a pair alone when one of the two tables escapes", function()
	local src = [[
local function escape(n)
	local out = {}
	for i = 1, n do
		local a = { x = i }
		local b = { y = i }
		out[i] = b
		a.x = a.x + 1
	end
	return out
end
local o = escape(2000)
print(#o, o[1].y, o[2000].y)
]]
	local stdout, stderr = out(src, { LJ_SINKDEBUG = "1" })
	test.equal(stdout, "2000\t1\t2000")
	test.falsy(stderr:find("sink:", 1, true))
end)

test.it("materializes both tables before bailing out of the middle of their ranges", function()
	-- `x == y` on two tables hands the comparison back to the interpreter (the
	-- __eq protocol), a bail between both NEWTABs and their last GETFIELDs.
	-- The exit block must rebuild both virtual tables with the fields written
	-- so far while the resume pc survives the runtime calls.
	local src = [[
local function both(n)
	local s = 0
	local x, y = {}, {}
	for i = 1, n do
		local t = { v = i }
		local u = {}
		u.v = -i
		local eq = (x == y)
		s = s + t.v + u.v
		if eq then s = s + 1000000 end
	end
	return s
end
print(both(20000))
]]
	test.equal(out(src), "0")
	test.equal(out(src, { LJ_NOSINKMULTI = "1" }), "0")
end)
