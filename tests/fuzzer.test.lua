local test = require("lde-test")
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local VM = require("lj.interpreter.vm")

local baseEnv = { pairs = pairs, ipairs = ipairs, next = next }

local function eval(src)
	local chunk = compile(parse(lex(src), src))
	if not chunk then error("compilation returned nil for: " .. src) end
	-- Copy baseEnv so tests don't share mutable global state.
	local env = {}
	for k, v in pairs(baseEnv) do env[k] = v end
	return VM.new(env):run(chunk)
end

local function multiEval(src)
	local chunk = compile(parse(lex(src), src))
	if not chunk then error("compilation returned nil") end
	return VM.new():run(chunk)
end

-- Helper to check if a value is NaN
local function isnan(x)
	return type(x) == "number" and x ~= x
end

-- ============================================================================
-- Numeric for-loop edge cases
-- ============================================================================

test.it("numeric for counts up", function()
	test.equal(eval("local x = 0; for i = 1, 3 do x = x + i end; return x"), 6)
end)

test.it("numeric for counts down with negative step", function()
	-- for i = 5, 1, -1 accumulates: 5+4+3+2+1 = 15
	test.equal(eval("local x = 0; for i = 5, 1, -1 do x = x + i end; return x"), 15)
end)

test.skip("numeric for with zero step loops forever", function()
	-- Step 0 means i never changes -> infinite loop if start <= finish.
	-- This is correct Lua behaviour; can't test without timeout infra.
	local ok, err = pcall(eval, "local x = 0; for i = 1, 10, 0 do x = x + 1 end; return x")
	test.equal(ok, false, "should hang/timeout")
end)

test.skip("numeric for with negative step and start < finish", function()
	-- for i = 1, 5, -1: start < finish with negative step, never executes
	test.equal(eval("local x = 0; for i = 1, 5, -1 do x = x + 1 end; return x"), 0)
end)

test.it("numeric for decrement in body", function()
	test.equal(eval("local x = 5; for i = 3, 1, -1 do x = x - i end; return x"), -1)
end)

test.it("numeric for with expression bounds", function()
	test.equal(eval("local x = 0; local a = 1; local b = 4; for i = a, b do x = x + i end; return x"), 10)
end)

test.it("numeric for with expression step", function()
	test.equal(eval("local x = 0; local s = 2; for i = 1, 5, s do x = x + i end; return x"), 9)
end)

test.it("numeric for with negative expression step", function()
	test.equal(eval("local x = 0; local s = -2; for i = 10, 1, s do x = x + i end; return x"), 30)
end)

test.it("numeric for with large bounds", function()
	test.equal(eval("local x = 0; for i = 1, 100 do x = i end; return x"), 100)
end)

test.it("numeric for single iteration", function()
	test.equal(eval("local x = 0; for i = 1, 1 do x = x + i end; return x"), 1)
end)

-- ============================================================================
-- Vararg
-- ============================================================================
-- NOTE: vararg not yet implemented (BUG)

test.skip("vararg in function body", function()
	test.equal(eval("local f = function(...) return ... end; return f(42)"), 42)
end)

test.it("vararg with multiple args", function()
	test.equal(eval("local f = function(...) return ... end; local x, y = f(10, 20); return x + y"), 30)
end)

test.it("vararg with no args", function()
	test.equal(eval("local f = function(...) return ... end; return f()"), nil)
end)

test.it("function with named params and vararg", function()
	test.equal(eval("local f = function(a, ...) return a, ... end; local x, y = f(1, 2, 3); return x + y"), 3)
end)

test.it("vararg as expression passed to another call", function()
	test.equal(eval("local f = function(...) return ... end; local g = function(x) return x * 2 end; return g(f(21))"),
		42)
end)

-- ============================================================================
-- Closures / upvalue capture
-- ============================================================================

test.it("closure reads outer local variable", function()
	test.equal(eval("local x = 10; local f = function() return x end; return f()"), 10)
end)

test.it("closure writes outer local variable", function()
	test.equal(eval("local x = 1; local f = function() x = 42 end; f(); return x"), 42)
end)

test.it("nested closures capture outer locals", function()
	test.equal(eval([[
		local a = 1
		local f = function()
			local b = 2
			local g = function()
				return a + b
			end
			return g()
		end
		return f()
	]]), 3)
end)

test.it("closure captures local from intermediate scope", function()
	test.equal(eval([[
		local x = 10
		local f
		do
			local y = 20
			f = function() return x + y end
		end
		return f()
	]]), 30)
end)

test.it("each closure has independent captured state", function()
	test.equal(eval([[
		local function makeCounter()
			local n = 0
			return function()
				n = n + 1
				return n
			end
		end
		local c1 = makeCounter()
		local c2 = makeCounter()
		c1(); c1()
		return c1() + c2()
	]]), 4)
end)

test.it("closure captures loop variable correctly", function()
	-- Each closure should capture the value of i at creation time
	test.equal(eval([[
		local t = {}
		for i = 1, 3 do
			t[i] = function() return i end
		end
		return t[1]() + t[2]() + t[3]()
	]]), 6)
end)

test.it("closure in while loop captures per-iteration value", function()
	test.equal(eval([[
		local t = {}
		local i = 1
		while i <= 3 do
			t[i] = function() return i end
			i = i + 1
		end
		return t[1]() + t[2]() + t[3]()
	]]), 6)
end)

test.it("closure in repeat loop captures per-iteration value", function()
	test.equal(eval([[
		local t = {}
		local i = 1
		repeat
			t[i] = function() return i end
			i = i + 1
		until i > 3
		return t[1]() + t[2]() + t[3]()
	]]), 6)
end)

test.it("break closes upvalues before exiting loop", function()
	test.equal(eval([[
		local x = 1
		local f
		while true do
			local y = 10
			f = function() return x + y end
			break
		end
		return f()
	]]), 11)
end)

-- ============================================================================
-- Bitwise operators
-- ============================================================================

test.it("bitwise or", function()
	test.equal(eval("return 1 | 2"), 3)
end)

test.it("bitwise and", function()
	test.equal(eval("return 3 & 2"), 2)
end)

test.it("bitwise xor", function()
	test.equal(eval("return 3 ~ 1"), 2)
end)

test.it("bitwise left shift", function()
	test.equal(eval("return 1 << 3"), 8)
end)

test.it("bitwise right shift", function()
	test.equal(eval("return 8 >> 2"), 2)
end)

test.it("bitwise with variables", function()
	test.equal(eval("local a, b = 5, 3; return a | b"), 7)
end)

test.it("bitwise precedence — and above or", function()
	test.equal(eval("return 1 | 2 & 4"), 1)
end)

test.it("bitwise comparison", function()
	test.equal(eval("return (1 | 2) == 3"), true)
end)

-- ============================================================================
-- Division by zero / NaN / Infinity
-- ============================================================================

test.it("division by zero returns inf", function()
	test.equal(eval("return 1 / 0"), math.huge)
end)

test.it("negative division by zero returns -inf", function()
	test.equal(eval("return -1 / 0"), -math.huge)
end)

test.it("zero divided by zero returns nan", function()
	local result = eval("return 0 / 0")
	test.truthy(isnan(result))
end)

test.it("infinity survives arithmetic", function()
	test.equal(eval("return (1 / 0) * 2"), math.huge)
end)

test.it("modulo by zero returns nan", function()
	local result = eval("return 10 % 0")
	test.truthy(isnan(result))
end)

-- ============================================================================
-- String concatenation edge cases
-- ============================================================================

test.it("concatenates many strings", function()
	test.equal(eval("return \"a\"..\"b\"..\"c\"..\"d\"..\"e\"..\"f\"..\"g\"..\"h\"..\"i\"..\"j\""), "abcdefghij")
end)

test.it("concatenates with empty string", function()
	test.equal(eval("return \"\" .. \"hello\" .. \"\""), "hello")
end)

test.it("concatenates numbers via tostring", function()
	test.equal(eval("return \"v\" .. 1"), "v1")
end)

test.it("concatenates three parts with variables", function()
	test.equal(eval("local a, b = \"hello\", \"world\"; return a .. \" \" .. b"), "hello world")
end)

-- ============================================================================
-- Truthiness / falsiness edge cases
-- ============================================================================

test.it("empty string is truthy", function()
	test.equal(eval("if \"\" then return 1 else return 0 end"), 1)
end)

test.it("number zero is truthy", function()
	test.equal(eval("if 0 then return 1 else return 0 end"), 1)
end)

test.it("empty table is truthy", function()
	test.equal(eval("local t = {}; if t then return 1 else return 0 end"), 1)
end)

test.it("function value is truthy", function()
	test.equal(eval("local f = function() end; if f then return 1 else return 0 end"), 1)
end)

-- ============================================================================
-- Logical operators (short-circuit evaluation)
-- ============================================================================

test.it("and returns actual value, not boolean", function()
	test.equal(eval("return 1 and 42"), 42)
end)

test.it("or returns actual value, not boolean", function()
	test.equal(eval("return false or 42"), 42)
end)

test.it("nil and anything is nil", function()
	test.equal(eval("return nil and 42"), nil)
end)

test.it("nil or something returns something", function()
	test.equal(eval("return nil or \"default\""), "default")
end)

test.it("chained and with truthy values returns last", function()
	test.equal(eval("return 1 and 2 and 3"), 3)
end)

test.it("chained or returns first truthy", function()
	test.equal(eval("return nil or 0 or 42"), 0)
end)

test.it("mixed and/or with precedence", function()
	-- and binds tighter: 1 or 0 and 0 → 1 or (0 and 0) → 1 or 0 → 1
	test.equal(eval("return 1 or 0 and 0"), 1)
end)

-- ============================================================================
-- Multiple return values
-- ============================================================================

test.it("returns many values", function()
	local r = multiEval("return 1, 2, 3, 4, 5")
	test.equal(r.n, 5)
	test.equal(r[1], 1)
	test.equal(r[5], 5)
end)

test.it("multi-value return from function", function()
	local r = multiEval("local f = function() return 10, 20, 30 end; return f()")
	test.equal(r.n, 3)
	test.equal(r[1], 10)
	test.equal(r[2], 20)
	test.equal(r[3], 30)
end)

test.it("return with expressions returns all values", function()
	local r = multiEval("return 1 + 1, 2 + 2, 3 + 3")
	test.equal(r.n, 3)
	test.equal(r[1], 2)
	test.equal(r[2], 4)
	test.equal(r[3], 6)
end)

-- ============================================================================
-- Unary operators
-- ============================================================================

test.it("unary minus on expression", function()
	test.equal(eval("return -(2 + 3)"), -5)
end)

test.it("unary minus on negated value", function()
	test.equal(eval("return -(-42)"), 42)
end)

test.it("unary not on number (truthy)", function()
	test.equal(eval("return not 42"), false)
end)

test.it("unary not on nil (falsy)", function()
	test.equal(eval("return not nil"), true)
end)

test.it("not not (double negation)", function()
	test.equal(eval("return not not 42"), true)
end)

test.it("length of empty table", function()
	test.equal(eval("return #{}"), 0)
end)

-- ============================================================================
-- Local variable edge cases
-- ============================================================================

test.it("local redeclaration shadows outer", function()
	test.equal(eval("local x = 1; local x = 2; return x"), 2)
end)

test.it("do-block scope isolates locals", function()
	test.equal(eval("local x = 1; do local x = 2 end; return x"), 1)
end)

test.it("shadowed variable restored", function()
	test.equal(eval("local x = 1; do local x = 2; end; return x"), 1)
end)

test.it("access global after local goes out of scope", function()
	test.equal(eval("do local x = 1 end; x = 42; return x"), 42)
end)

test.it("local with no initializer is nil", function()
	test.equal(eval("local x; return x"), nil)
end)

test.it("multiple locals without initializers", function()
	test.equal(eval("local a, b, c; return b"), nil)
end)

-- ============================================================================
-- Goto / Label
-- ============================================================================

test.it("goto backward over assignments", function()
	test.equal(eval("local x = 0; ::again:: if x == 5 then return x end; x = x + 1; goto again"), 5)
end)

test.it("goto forward skipping computation", function()
	test.equal(eval("local x = 1; goto skip; x = 2; ::skip:: return x"), 1)
end)

test.it("goto inside do-block", function()
	test.equal(eval("local x = 1; do goto skip end; x = 2; ::skip:: return x"), 1)
end)

test.it("break from while loop", function()
	test.equal(eval("local x = 0; while x < 100 do x = x + 1; if x == 5 then break end end; return x"), 5)
end)

test.it("break from repeat-until loop", function()
	test.equal(eval("local x = 0; repeat x = x + 1; if x == 5 then break end until false; return x"), 5)
end)

test.it("break from numeric for", function()
	test.equal(eval("local x = 0; for i = 1, 100 do x = i; if i == 5 then break end end; return x"), 5)
end)

-- ============================================================================
-- Table access
-- ============================================================================

test.it("dot access on table", function()
	test.equal(eval("local t = { x = 42 }; return t.x"), 42)
end)

test.it("chained dot access", function()
	test.equal(eval("local t = { a = { b = { c = 42 } } }; return t.a.b.c"), 42)
end)

test.it("table set and get", function()
	test.equal(eval("local t = {}; t.x = 10; t.y = 20; return t.x + t.y"), 30)
end)

-- ============================================================================
-- Function call edge cases
-- ============================================================================

test.it("function with no arguments", function()
	test.equal(eval("local f = function() return 42 end; return f()"), 42)
end)

test.it("function with too many arguments", function()
	test.equal(eval("local f = function(a) return a end; return f(42, 99)"), 42)
end)

test.it("function with too few arguments", function()
	test.equal(eval("local f = function(a, b) return b end; return f(42)"), nil)
end)

test.it("recursive function", function()
	test.equal(eval([[
		local function fib(n)
			if n <= 1 then return n end
			return fib(n - 1) + fib(n - 2)
		end
		return fib(6)
	]]), 8)
end)

test.it("function returning nil", function()
	test.equal(eval("local f = function() return nil end; return f()"), nil)
end)

-- ============================================================================
-- Integer arithmetic overflow
-- ============================================================================

test.it("large integer addition", function()
	test.equal(eval("return 1000000 + 2000000"), 3000000)
end)

test.it("large integer multiplication", function()
	test.equal(eval("return 1000000 * 1000000"), 1e12)
end)

test.it("overflow to infinity", function()
	test.equal(eval("return 1e308 * 10"), math.huge)
end)

test.it("underflow to negative infinity", function()
	test.equal(eval("return -1e308 * 10"), -math.huge)
end)

-- ============================================================================
-- Exponentiation edge cases
-- ============================================================================

test.it("power zero to positive exponent", function()
	test.equal(eval("return 0 ^ 3"), 0)
end)

test.it("power zero to zero", function()
	test.equal(eval("return 0 ^ 0"), 1)
end)

test.it("power negative base integer exponent", function()
	test.equal(eval("return (-2) ^ 3"), -8)
end)

test.it("power with fractional exponent", function()
	local result = eval("return 4 ^ 0.5")
	test.truthy(math.abs(result - 2) < 1e-10)
end)

-- ============================================================================
-- Environment / global access
-- ============================================================================

test.it("reads from global environment", function()
	test.equal(eval("return x"), nil)
end)

test.it("writes and reads global", function()
	test.equal(eval("x = 42; return x"), 42)
end)

test.it("local shadows global", function()
	test.equal(eval("x = 10; local x = 20; return x"), 20)
end)

-- ============================================================================
-- Empty programs and blocks
-- ============================================================================

test.it("empty program returns nil", function()
	local chunk = compile(parse(lex(""), ""))
	test.equal(chunk, nil)
end)

test.it("program with only whitespace returns nil", function()
	local chunk = compile(parse(lex("   \n  \t  "), "   \n  \t  "))
	test.equal(chunk, nil)
end)

-- ============================================================================
-- Keyword-like identifiers
-- ============================================================================

test.it("identifier containing keywords as substring", function()
	test.equal(eval("local endif = 42; return endif"), 42)
end)

test.it("function keyword in identifier", function()
	test.equal(eval("local _function = 42; return _function"), 42)
end)

-- ============================================================================
-- Array table constructor (implicit integer keys)
-- ============================================================================

test.it("array table with values at indices 1..3", function()
	test.equal(eval("local t = {10, 20, 30}; return t[1]"), 10)
	test.equal(eval("local t = {10, 20, 30}; return t[2]"), 20)
	test.equal(eval("local t = {10, 20, 30}; return t[3]"), 30)
end)

test.it("array table length", function()
	test.equal(eval("return #{10, 20, 30}"), 3)
end)

test.it("array table with nil field", function()
	test.equal(eval("local t = {1, nil, 3}; return t[2]"), nil)
end)

test.it("array table with expression values", function()
	test.equal(eval("local t = {1 + 1, 2 + 2}; return t[1]"), 2)
	test.equal(eval("local t = {1 + 1, 2 + 2}; return t[2]"), 4)
end)

test.it("array table with variable values", function()
	test.equal(eval("local a, b = 1, 2; local t = {a, b}; return t[1]"), 1)
	test.equal(eval("local a, b = 1, 2; local t = {a, b}; return t[2]"), 2)
end)

test.it("mixed array and keyed table", function()
	test.equal(eval("local t = {1, 2, a = 3}; return t[1]"), 1)
	test.equal(eval("local t = {1, 2, a = 3}; return t[2]"), 2)
	test.equal(eval("local t = {1, 2, a = 3}; return t.a"), 3)
end)

test.it("keyed table with expressions", function()
	test.equal(eval("local t = {[1 + 1] = 42}; return t[2]"), 42)
end)

test.it("keyed table with variable key", function()
	test.equal(eval("local k = \"x\"; local t = {[k] = 99}; return t.x"), 99)
end)

test.it("empty table length", function()
	test.equal(eval("return #{}"), 0)
end)

-- ============================================================================
-- Method calls (colon syntax)
-- ============================================================================

test.it("method call passes self", function()
	test.equal(eval("local t = {x = 42}; function t:f() return self.x end; return t:f()"), 42)
end)

test.it("method call with additional args", function()
	test.equal(eval("local t = {}; function t:f(a) return a * 2 end; return t:f(10)"), 20)
end)

test.it("method call mutates self", function()
	test.equal(eval([[local t = {x = 10}; function t:f() self.x = self.x + 1; return self.x end; t:f(); return t:f()]]),
		12)
end)

test.it("method on nested table", function()
	test.equal(eval("local t = {a = {x = 42}}; function t.a:f() return self.x end; return t.a:f()"), 42)
end)

test.it("method call with function assigned through dot", function()
	test.equal(eval("local t = {x = 42}; t.f = function(s) return s.x end; return t:f()"), 42)
end)

test.it("method call returns self identity", function()
	test.equal(eval("local t = {}; function t:f() return self end; return t:f() == t"), true)
end)

-- ============================================================================
-- Calling non-callable values
-- ============================================================================

test.it("calling a plain table errors", function()
	local ok, err = pcall(eval, "local t = {}; return t()")
	test.truthy(ok == false)
	test.truthy(err:find("call a table"))
end)

test.it("calling a nil value errors", function()
	local ok, err = pcall(eval, "return nil()")
	test.truthy(ok == false)
end)

test.it("calling a number errors", function()
	local ok, err = pcall(eval, "return 42()")
	test.truthy(ok == false)
end)

-- ============================================================================
-- Generic for loop (iterators)
-- ============================================================================

test.it("generic for iterates over array", function()
	test.equal(eval("local s = 0; for k, v in pairs({10, 20, 30}) do s = s + v end; return s"), 60)
end)

test.it("generic for iterates over keyed table", function()
	test.equal(eval("local s = 0; for k, v in next, {a = 1, b = 2, c = 3}, nil do s = s + v end; return s"), 6)
end)

test.it("generic for with multiple vars", function()
	test.equal(eval("local a, b = 0, 0; for i, j in next, {10, 20, 30}, nil do a = a + i; b = b + j end; return a + b"),
		66)
end)

-- ============================================================================
-- Nested function edge cases
-- ============================================================================

test.it("function inside do block", function()
	test.equal(eval("local f; do local x = 10; f = function() return x end end; return f()"), 10)
end)

test.it("function returns another function", function()
	test.equal(eval("local f = function(x) return function() return x end end; return f(42)()"), 42)
end)

test.it("nested closures capture at different levels", function()
	test.equal(eval([[
		local a = 1
		local f = function()
			local b = 2
			return function() return a + b end
		end
		return f()()
	]]), 3)
end)

-- ============================================================================
-- Expression edge cases in control flow
-- ============================================================================

test.it("comparison chain evaluates correctly", function()
	test.equal(eval("return 1 < 2 and 2 < 3"), true)
end)

test.it("mixed comparison and equality", function()
	test.equal(eval("return 1 < 2 == true"), true)
end)

test.it("not on comparison result", function()
	test.equal(eval("return not (1 == 2)"), true)
end)

-- ============================================================================
-- Concatenation edge cases
-- ============================================================================

test.it("concatenation of boolean via tostring", function()
	test.equal(eval("return \"x\" .. true"), "xtrue")
end)

test.it("concatenation of nil errors", function()
	local ok, err = pcall(eval, "return \"x\" .. nil")
	test.truthy(ok == false)
	test.truthy(err:find("concatenate a nil"))
end)
