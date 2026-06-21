local test = require("lde-test")
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local VM = require("lj.interpreter.vm")

local vm = VM.new({
	pairs = pairs,
	ipairs = ipairs,
	next = next,
})

-- Helper: lex → parse → compile → run
local function eval(src)
	return vm:run(compile(parse(lex(src), src)))
end

-- ============================================================================
-- Literals
-- ============================================================================

test.it("evaluates an integer literal", function()
	test.equal(eval("return 42"), 42)
end)

test.it("evaluates a decimal literal", function()
	test.equal(eval("return 3.14"), 3.14)
end)

test.it("evaluates a string literal", function()
	test.equal(eval("return \"hello\""), "hello")
end)

test.it("evaluates boolean true", function()
	test.equal(eval("return true"), true)
end)

test.it("evaluates boolean false", function()
	test.equal(eval("return false"), false)
end)

test.it("evaluates nil", function()
	test.equal(eval("return nil"), nil)
end)

-- ============================================================================
-- Arithmetic
-- ============================================================================

test.it("adds two numbers", function()
	test.equal(eval("return 1 + 2"), 3)
end)

test.it("subtracts two numbers", function()
	test.equal(eval("return 5 - 3"), 2)
end)

test.it("multiplies two numbers", function()
	test.equal(eval("return 3 * 4"), 12)
end)

test.it("divides two numbers", function()
	test.equal(eval("return 10 / 2"), 5)
end)

test.it("computes modulo", function()
	test.equal(eval("return 10 % 3"), 1)
end)

test.it("computes exponentiation", function()
	test.equal(eval("return 2 ^ 3"), 8)
end)

test.it("respects operator precedence — multiplication before addition", function()
	test.equal(eval("return 1 + 2 * 3"), 7)
end)

test.it("respects operator precedence — division before subtraction", function()
	test.equal(eval("return 10 - 4 / 2"), 8)
end)

test.it("respects parentheses overriding precedence", function()
	test.equal(eval("return (1 + 2) * 3"), 9)
end)

-- ============================================================================
-- Unary operators
-- ============================================================================

test.it("negates a number", function()
	test.equal(eval("return -5"), -5)
end)

test.it("negates an expression", function()
	test.equal(eval("return -(2 + 3)"), -5)
end)

test.it("negates a variable", function()
	test.equal(eval("local x = 7; return -x"), -7)
end)

test.it("logically negates true", function()
	test.equal(eval("return not true"), false)
end)

test.it("logically negates false", function()
	test.equal(eval("return not false"), true)
end)

test.it("logically negates an expression", function()
	test.equal(eval("return not (1 == 1)"), false)
end)

test.it("computes length of a string", function()
	test.equal(eval("return #\"abc\""), 3)
end)

-- ============================================================================
-- Comparisons
-- ============================================================================

test.it("equal — true", function()
	test.equal(eval("return 1 == 1"), true)
end)

test.it("equal — false", function()
	test.equal(eval("return 1 == 2"), false)
end)

test.it("not equal — true", function()
	test.equal(eval("return 1 ~= 2"), true)
end)

test.it("not equal — false", function()
	test.equal(eval("return 1 ~= 1"), false)
end)

test.it("less than — true", function()
	test.equal(eval("return 1 < 2"), true)
end)

test.it("less than — false", function()
	test.equal(eval("return 2 < 1"), false)
end)

test.it("greater than — true", function()
	test.equal(eval("return 2 > 1"), true)
end)

test.it("greater than — false", function()
	test.equal(eval("return 1 > 2"), false)
end)

test.it("less or equal — true (equal)", function()
	test.equal(eval("return 1 <= 1"), true)
end)

test.it("less or equal — true (less)", function()
	test.equal(eval("return 1 <= 2"), true)
end)

test.it("less or equal — false", function()
	test.equal(eval("return 2 <= 1"), false)
end)

test.it("greater or equal — true (equal)", function()
	test.equal(eval("return 2 >= 2"), true)
end)

test.it("greater or equal — true (greater)", function()
	test.equal(eval("return 2 >= 1"), true)
end)

test.it("greater or equal — false", function()
	test.equal(eval("return 1 >= 2"), false)
end)

-- ============================================================================
-- String concatenation
-- ============================================================================

test.it("concatenates two strings", function()
	test.equal(eval("return \"a\" .. \"b\""), "ab")
end)

test.it("concatenates three strings", function()
	test.equal(eval("return \"a\" .. \"b\" .. \"c\""), "abc")
end)

test.it("concatenates string with variable", function()
	test.equal(eval("local x = \"hello\"; return x .. \" world\""), "hello world")
end)

-- ============================================================================
-- Short-circuit logic
-- ============================================================================

test.it("and — both true returns second value", function()
	test.equal(eval("return true and 42"), 42)
end)

test.it("and — first false short-circuits", function()
	test.equal(eval("return false and 42"), false)
end)

test.it("and — first truthy, second falsy", function()
	test.equal(eval("return 1 and false"), false)
end)

test.it("or — first true short-circuits", function()
	test.equal(eval("return true or 99"), true)
end)

test.it("or — first false returns second", function()
	test.equal(eval("return false or 42"), 42)
end)

test.it("or — first falsy, second falsy", function()
	test.equal(eval("return false or false"), false)
end)

test.it("and short-circuits — RHS not evaluated", function()
	test.equal(eval("local x = 0; local y = false and x; return x"), 0)
end)

test.it("or short-circuits — RHS not evaluated", function()
	test.equal(eval("local x = 0; local y = true or x; return x"), 0)
end)

-- ============================================================================
-- Local variable declarations
-- ============================================================================

test.it("declares a local with value", function()
	test.equal(eval("local x = 42; return x"), 42)
end)

test.it("declares a local without initializer (nil)", function()
	test.equal(eval("local x; return x"), nil)
end)

test.it("declares multiple locals", function()
	test.equal(eval("local a, b = 1, 2; return a + b"), 3)
end)

test.it("declares multiple locals — more vars than exprs", function()
	test.equal(eval("local a, b = 1; return b"), nil)
end)

test.it("declares multiple locals — more exprs than vars", function()
	test.equal(eval("local a = 1, 2, 3; return a"), 1)
end)

test.it("local expression uses previously declared local", function()
	test.equal(eval("local x = 1; local y = x + 2; return y"), 3)
end)

-- ============================================================================
-- Assignments
-- ============================================================================

test.it("assigns a new value to a local", function()
	test.equal(eval("local x = 1; x = 42; return x"), 42)
end)

test.it("assigns expression to a local", function()
	test.equal(eval("local x = 1; x = x + 1; return x"), 2)
end)

test.it("multi-variable swappable assignment", function()
	test.equal(eval("local a, b = 1, 2; a, b = b, a; return a"), 2)
end)

test.it("multi-variable swappable assignment — second var", function()
	test.equal(eval("local a, b = 1, 2; a, b = b, a; return b"), 1)
end)

-- ============================================================================
-- If statements
-- ============================================================================

test.it("if with true condition executes body", function()
	test.equal(eval("local x = 0; if true then x = 1 end; return x"), 1)
end)

test.it("if with false condition skips body", function()
	test.equal(eval("local x = 0; if false then x = 1 end; return x"), 0)
end)

test.it("if-else — true takes then branch", function()
	test.equal(eval("local x = 0; if true then x = 1 else x = 2 end; return x"), 1)
end)

test.it("if-else — false takes else branch", function()
	test.equal(eval("local x = 0; if false then x = 1 else x = 2 end; return x"), 2)
end)

test.it("if-elseif — second condition true", function()
	test.equal(eval("local x = 0; if false then x = 1 elseif true then x = 3 else x = 2 end; return x"), 3)
end)

test.it("if-elseif-else — all conditions false", function()
	test.equal(eval("local x = 0; if false then x = 1 elseif false then x = 3 else x = 2 end; return x"), 2)
end)

test.it("nested if", function()
	test.equal(eval("local x = 0; if true then if true then x = 42 end end; return x"), 42)
end)

test.it("nested if-else", function()
	test.equal(eval("local x = 0; if true then if false then x = 1 else x = 2 end end; return x"), 2)
end)

-- ============================================================================
-- While loops
-- ============================================================================

test.it("while loop counts up", function()
	test.equal(eval("local x = 0; while x < 5 do x = x + 1 end; return x"), 5)
end)

test.it("while loop with false condition does not execute", function()
	test.equal(eval("local x = 0; while false do x = 1 end; return x"), 0)
end)

test.it("while loop with counter decrement", function()
	test.equal(eval("local x = 5; while x > 0 do x = x - 1 end; return x"), 0)
end)

test.it("while loop with accumulation", function()
	test.equal(eval("local x = 0; local i = 1; while i <= 5 do x = x + i; i = i + 1 end; return x"), 15)
end)

test.it("nested while loops", function()
	test.equal(
		eval(
			"local x = 0; local i = 0; while i < 3 do local j = 0; while j < 2 do x = x + 1; j = j + 1 end; i = i + 1 end; return x"),
		6)
end)

-- ============================================================================
-- Repeat / Until loops
-- ============================================================================

test.it("repeat-until counts up", function()
	test.equal(eval("local x = 0; repeat x = x + 1 until x == 3; return x"), 3)
end)

test.it("repeat-until always executes at least once", function()
	test.equal(eval("local x = 0; repeat x = x + 1 until true; return x"), 1)
end)

test.it("repeat-until with multiple body statements", function()
	test.equal(eval("local x = 0; local y = 0; repeat x = x + 1; y = y + 2 until x == 3; return y"), 6)
end)

-- ============================================================================
-- Numeric for loops
-- ============================================================================

test.it("numeric for counts up", function()
	test.equal(eval("local x = 0; for i = 1, 3 do x = x + i end; return x"), 6)
end)

test.it("numeric for with step", function()
	test.equal(eval("local x = 0; for i = 1, 5, 2 do x = x + i end; return x"), 9)
end)

test.it("numeric for that never executes body", function()
	test.equal(eval("local x = 0; for i = 1, 0 do x = 1 end; return x"), 0)
end)

test.it("numeric for — loop variable is local to body", function()
	test.equal(eval("local x = 0; for i = 1, 3 do x = i end; return x"), 3)
end)

-- ============================================================================
-- Generic for loops
-- ============================================================================

test.it("generic for iterates over pairs", function()
	test.equal(eval("local s = 0; local t = {10, 20, 30}; for k, v in pairs(t) do s = s + v end; return s"), 60)
end)

test.it("generic for with single variable", function()
	test.equal(eval("local s = 0; for v in pairs({10, 20}) do s = s + v end; return s"), 3)
end)

test.it("generic for over ipairs", function()
	test.equal(eval("local s = 0; for i, v in ipairs({2, 4, 6}) do s = s + v end; return s"), 12)
end)

test.it("generic for over empty table", function()
	test.equal(eval("local s = 0; for k, v in pairs({}) do s = s + 1 end; return s"), 0)
end)

test.it("generic for with three variables", function()
	-- three loop vars, iterator returns only 2 values; extra vars get nil
	test.equal(
		eval("local s = 0; for x, y, z in next, {10, 20, 30}, nil do s = s + x + y + (z or 0) end; return s"),
		66)
end)

test.it("generic for loop variable not visible outside", function()
	test.equal(eval("for k, v in pairs({1, 2}) do end; return k"), nil)
end)

test.it("generic for break", function()
	test.equal(
		eval("local s = 0; for k, v in pairs({1, 2, 3, 4, 5}) do s = s + v; if k == 3 then break end end; return s"), 6)
end)

test.it("generic for with next", function()
	test.equal(eval("local t = {a=1, b=2}; local s = 0; for k, v in next, t do s = s + v end; return s"), 3)
end)

test.it("generic for inside while", function()
	test.equal(
		eval(
			"local x = 0; local i = 0; while i < 2 do for k, v in pairs({10, 20}) do x = x + v end; i = i + 1 end; return x"),
		60)
end)

test.it("generic for nested", function()
	test.equal(
		eval("local s = 0; for a in pairs({1, 2}) do for b in pairs({10, 20}) do s = s + a + b end end; return s"), 12)
end)

-- ============================================================================
-- Return statement
-- ============================================================================

test.it("returns a value", function()
	test.equal(eval("return 42"), 42)
end)

test.it("returns an expression", function()
	test.equal(eval("return 1 + 2"), 3)
end)

test.it("returns a local variable", function()
	test.equal(eval("local x = 7; return x"), 7)
end)

test.it("early return from a function", function()
	test.equal(eval("local x = 1; if true then return x end; return 2"), 1)
end)

-- ============================================================================
-- Goto / Label
-- ============================================================================

test.it("goto jumps forward over code", function()
	test.equal(eval("local x = 0; goto skip; x = 1; ::skip:: return x"), 0)
end)

test.it("goto jumps backward (loop)", function()
	test.equal(eval("local x = 0; ::again:: if x == 3 then return x end; x = x + 1; goto again"), 3)
end)

test.it("break inside if inside while", function()
	local src = "local x = 0; while x < 10 do x = x + 1; if x == 3 then break end end; return x"
	test.equal(eval(src), 3)
end)

test.it("break inside nested if inside while", function()
	local src = "local x = 0; while x < 10 do x = x + 1; if x < 5 then if x == 3 then break end end end; return x"
	test.equal(eval(src), 3)
end)

test.it("break from repeat-until", function()
	local src = "local x = 0; repeat x = x + 1; if x == 3 then break end until false; return x"
	test.equal(eval(src), 3)
end)

test.it("break from numeric for", function()
	local src = "local x = 0; for i = 1, 10 do x = x + 1; if i == 3 then break end end; return x"
	test.equal(eval(src), 3)
end)

-- ============================================================================
-- Multiple return values
-- ============================================================================

test.it("returns multiple values", function()
	local src = "return 1, 2, 3"
	local chunk = compile(parse(lex(src), src))
	local result = vm:run(chunk)
	test.equal(result.n, 3)
	test.equal(result[1], 1)
	test.equal(result[2], 2)
	test.equal(result[3], 3)
end)

test.it("returns two values from locals", function()
	local src = "local a, b = 10, 20; return a, b"
	local chunk = compile(parse(lex(src), src))
	local result = vm:run(chunk)
	test.equal(result.n, 2)
	test.equal(result[1], 10)
	test.equal(result[2], 20)
end)

test.it("returns single value normally", function()
	local src = "return 42"
	local chunk = compile(parse(lex(src), src))
	test.equal(vm:run(chunk), 42)
end)

-- ============================================================================
-- Function definitions and calls
-- ============================================================================

test.it("defines and calls a function", function()
	local src = "function f() return 42 end; return f()"
	test.equal(eval(src), 42)
end)

test.it("function with parameters", function()
	local src = "function add(a, b) return a + b end; return add(3, 4)"
	test.equal(eval(src), 7)
end)

test.it("function with multiple params", function()
	local src = "function sum(a, b, c) return a + b + c end; return sum(1, 2, 3)"
	test.equal(eval(src), 6)
end)

test.it("function returning multiple values", function()
	local src = "function f() return 1, 2 end; return f()"
	local chunk = compile(parse(lex(src), src))
	local result = vm:run(chunk)
	test.equal(result.n, 2)
	test.equal(result[1], 1)
	test.equal(result[2], 2)
end)

test.it("nested function calls", function()
	local src = "function add(a, b) return a + b end; return add(add(1, 2), 3)"
	test.equal(eval(src), 6)
end)

test.it("factorial via recursive-looking call", function()
	local src = "function fact(n) local r = 1; while n > 1 do r = r * n; n = n - 1 end; return r end; return fact(5)"
	test.equal(eval(src), 120)
end)

-- ============================================================================
-- Combined / edge cases
-- ============================================================================

test.it("computes factorial with a while loop", function()
	local src = "local n = 5; local r = 1; while n > 1 do r = r * n; n = n - 1 end; return r"
	test.equal(eval(src), 120)
end)

test.it("local in a nested block does not escape", function()
	test.equal(eval("local x = 1; do local x = 2 end; return x"), 1)
end)

test.it("handles multiple top-level statements", function()
	local src = "local x = 0; x = 5; x = x + 2; return x"
	test.equal(eval(src), 7)
end)

test.it("handles an empty return", function()
	test.equal(eval("return"), nil)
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
