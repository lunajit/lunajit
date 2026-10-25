-- Numeric equality is IEEE, not raw NaN-boxed Value equality: -0.0 equals
-- 0.0 and NaN is unequal.  `==`, `rawequal` and the JIT's EQ must all agree,
-- while interned strings, objects, cdata coercion, `__eq` and table-key
-- normalization keep their existing behavior.  FIXES.md F2.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- Runs a chunk on the lj VM.  With `jitOn` unset the interpreter is pinned
--- by LJ_NOJIT=1; with it set the JIT runs and the hot threshold is lowered
--- so the comparison functions are compiled on their first call.
---@param src string
---@param env? table<string, string>
---@param jitOn? boolean
---@return string  stdout minus the trailing newline
local function run(src, env, jitOn)
	local e = {}
	if not jitOn then e.LJ_NOJIT = "1" end
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src), env = e })
	if code ~= 0 then error("vm failed: " .. tostring(stderr)) end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Runs the chunk in the interpreter and under the JIT, checks both against
--- the expected text, and therefore checks they agree with each other.
---@param src string
---@param want string  interpreter stdout
---@param jitWant? string  JIT stdout; defaults to `want`
local function both(src, want, jitWant)
	test.equal(run(src), want)
	test.equal(run(src, { LJ_JIT_HOT = "1" }, true), jitWant or want)
end

-- ============================================================================
-- The repro: raw Value equality used to get signed zero and NaN backwards
-- ============================================================================

test.it("the F2 repro is IEEE in the interpreter and the JIT", function()
	both([[
		print(-0.0 == 0.0, 0/0 == 0/0, rawequal(-0.0, 0.0), rawequal(0/0, 0/0))
	]], "true\tfalse\ttrue\tfalse")
end)

test.it("NaN is unequal in every operand position and for every NaN bit pattern", function()
	both([[
		local nan, other = 0/0, 0/0
		local function eq(a, b) return a == b end
		local r
		for i = 1, 60 do
			r = {}
			r[1] = eq(nan, nan)
			r[2] = eq(nan, other)
			r[3] = eq(nan, 1)
			r[4] = eq(1, nan)
			r[5] = eq(-nan, nan)
			r[6] = nan ~= nan
			r[7] = rawequal(nan, nan)
			r[8] = rawequal(nan, other)
		end
		print(r[1], r[2], r[3], r[4], r[5], r[6], r[7], r[8])
	]], "false\tfalse\tfalse\tfalse\tfalse\ttrue\tfalse\tfalse")
end)

test.it("signed zero equals positive zero everywhere", function()
	both([[
		print(-0.0 == 0.0, 0.0 == -0.0, -0.0 ~= 0.0,
			rawequal(-0.0, 0.0), rawequal(0.0, -0.0), rawequal(-0.0, -0.0))
		local z = -0.0
		print(z == 0, 0 == z, z == -0.0, z ~= 0.0, -0.0 < 0.0, -0.0 >= 0.0)
	]], "true\ttrue\tfalse\ttrue\ttrue\ttrue\ntrue\ttrue\ttrue\tfalse\tfalse\ttrue")
end)

test.it("rawequal applies the same number rule", function()
	both([[
		print(rawequal(1, 1), rawequal(1, 1.0), rawequal(1, 2),
			rawequal(0/0, 0/0), rawequal(-0.0, 0.0))
	]], "true\ttrue\tfalse\tfalse\ttrue")
end)

-- ============================================================================
-- Non-numbers keep raw equality
-- ============================================================================

test.it("strings, closures, tables, booleans and nil compare as before", function()
	both([[
		local s1, s2 = "abc", "ab" .. "c"
		print(s1 == s2, rawequal(s1, s2), s1 == "abd", rawequal(s1, "abd"))
		local f, g = function() end, function() end
		print(f == f, f == g, rawequal(f, f), rawequal(f, g))
		local a, b = {}, {}
		print(a == a, a == b, rawequal(a, a), rawequal(a, b))
		print(true == true, true == false, rawequal(true, true), rawequal(true, false))
		print(nil == nil, nil == false, rawequal(nil, nil), rawequal(nil, false))
	]], "true\ttrue\tfalse\tfalse\ntrue\tfalse\ttrue\tfalse\n"
		.. "true\tfalse\ttrue\tfalse\ntrue\tfalse\ttrue\tfalse\n"
		.. "true\tfalse\ttrue\tfalse")
end)

test.it("two tables still go through __eq; rawequal does not", function()
	both([[
		local mt = { __eq = function() return true end }
		local c, d = setmetatable({}, mt), setmetatable({}, mt)
		print(c == d, rawequal(c, d), c == c, rawequal(c, c))
	]], "true\tfalse\ttrue\ttrue")
end)

-- ============================================================================
-- Table keys: -0.0 and 0.0 are one key; NaN is not a valid key
-- ============================================================================

test.it("table keys normalize signed zero but reject NaN", function()
	both([[
		local t = {}
		t[-0.0] = "neg"
		t[0.0] = "pos"
		local n = 0
		for _ in pairs(t) do n = n + 1 end
		print(n, t[0], t[-0.0], t[0.0], next(t))
		rawset(t, -0.0, "raw")
		print(rawget(t, 0.0))
		local ok, err = pcall(function() t[0/0] = 1 end)
		print(ok, err)
		print(t[0/0])
	]], "1\tpos\tpos\tpos\t0\tpos\nraw\nfalse\ttable index is NaN\nnil")
end)

-- ============================================================================
-- Numeric cdata: `==` coerces by value, rawequal keeps identity
-- ============================================================================

test.it("numeric cdata coerces by value and rawequal stays raw", function()
	both([[
		local ffi = require("ffi")
		local a, b = ffi.f64(1.5), ffi.f64(1.5)
		local z1, z2 = ffi.f64(-0.0), ffi.f64(0.0)
		local nan, nan2 = ffi.f64(0/0), ffi.f64(0/0)
		print(a == b, a == 1.5, 1.5 == a, rawequal(a, a), rawequal(a, b))
		print(z1 == z2, z1 == 0, 0 == z1)
		print(nan == nan, nan == nan2, nan == 0/0, rawequal(nan, nan), rawequal(nan, nan2))
	]], "true\ttrue\ttrue\ttrue\tfalse\ntrue\ttrue\ttrue\n"
		.. "true\tfalse\tfalse\ttrue\tfalse")
end)

-- ============================================================================
-- Interpreter/JIT differential on hot numeric comparisons
-- ============================================================================

test.it("a hot compiled loop agrees with the interpreter", function()
	both([[
		local function check(n)
			local hits = 0
			for i = 1, n do
				local nan = 0/0
				if -0.0 == 0.0 then hits = hits + 1 end
				if nan == nan then hits = hits + 100 end
				if nan ~= nan then hits = hits + 1000 end
				if i == i + 1 then hits = hits + 10000 end
			end
			return hits
		end
		local n = check(200)
		print(n, jit.iscompiled(check))
	]], "200200\tfalse", "200200\ttrue")
end)

test.it("the JIT compiles and runs the comparison function", function()
	local src = [[
		local function eq(a, b) return a == b end
		local r
		for i = 1, 100 do r = eq(i, i) end
		print(r, jit.iscompiled(eq))
	]]
	test.equal(run(src, { LJ_JIT_HOT = "1" }, true), "true\ttrue")
end)
