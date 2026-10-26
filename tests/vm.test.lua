-- End-to-end tests: source -> lexer -> parser -> codegen -> ljbc -> C VM.
-- The binary is built by `just build`; `just test` does both.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

---@param src string
---@return number code, string stdout, string stderr
local function run(src)
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src) })
	if not code then error("failed to spawn " .. VM .. ": " .. tostring(stderr)) end
	return code, stdout or "", stderr or ""
end

--- Everything the program wrote to stdout, minus the trailing newline.
---@param src string
---@return string
local function out(src)
	local code, stdout, stderr = run(src)
	if code ~= 0 then error(stderr) end
	return (stdout:gsub("\n$", ""))
end

--- The program's first return value, coerced back into a Lua value. Strings
--- that look like numbers or literals come back as those; use out() when the
--- distinction matters.
---@param src string
---@return any
local function eval(src)
	local s = out(src)
	if s == "" or s == "nil" then return nil end
	if s == "true" then return true end
	if s == "false" then return false end
	return tonumber(s) or s
end

--- stderr of a program that is expected to fail at runtime.
---@param src string
---@return string
local function runtimeError(src)
	local code, _, stderr = run(src)
	if code == 0 then error("expected a runtime error, but the program succeeded") end
	return stderr
end

--- The message of a program that is expected to fail at compile time.
---@param src string
---@return string
local function compileError(src)
	local ok, err = pcall(bytecode, src)
	if ok then error("expected a compile error, but compilation succeeded") end
	return tostring(err)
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

test.it("evaluates a hex literal", function()
	test.equal(eval("return 0xFF"), 255)
end)

test.it("evaluates a string literal", function()
	test.equal(out("return 'hello'"), "hello")
end)

test.it("evaluates an escaped string literal", function()
	test.equal(out([[return "a\tb"]]), "a\tb")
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

test.it("a chunk with no return statement prints nothing", function()
	test.equal(out("local x = 1"), "")
end)

test.it("a bare return yields no values", function()
	test.equal(out("return"), "")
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

test.it("division produces a float", function()
	test.equal(eval("return 10 / 4"), 2.5)
end)

test.it("computes modulo", function()
	test.equal(eval("return 10 % 3"), 1)
end)

test.it("modulo follows the sign of the divisor", function()
	test.equal(eval("return -7 % 3"), 2)
end)

test.it("computes exponentiation", function()
	test.equal(eval("return 2 ^ 3"), 8)
end)

test.it("computes fractional exponentiation", function()
	test.equal(eval("return 4 ^ 0.5"), 2)
end)

test.it("floor divides", function()
	test.equal(eval("return 7 // 2"), 3)
end)

test.it("floor division rounds towards negative infinity", function()
	test.equal(eval("return -7 // 2"), -4)
end)

test.it("divides by zero to infinity", function()
	test.equal(out("return 1 / 0"), "inf")
end)

test.it("coerces numeric strings in arithmetic", function()
	test.equal(eval("return '10' + 5"), 15)
end)

test.it("respects operator precedence -- multiplication before addition", function()
	test.equal(eval("return 1 + 2 * 3"), 7)
end)

test.it("respects operator precedence -- division before subtraction", function()
	test.equal(eval("return 10 - 4 / 2"), 8)
end)

test.it("respects parentheses overriding precedence", function()
	test.equal(eval("return (1 + 2) * 3"), 9)
end)

test.it("chains many operators in one expression", function()
	test.equal(eval("return 1 + 2 * 3 - 4 / 2 + 2 ^ 3"), 13)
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

test.it("double negation", function()
	test.equal(eval("return - -5"), 5)
end)

test.it("logically negates true", function()
	test.equal(eval("return not true"), false)
end)

test.it("logically negates false", function()
	test.equal(eval("return not false"), true)
end)

test.it("logically negates nil", function()
	test.equal(eval("return not nil"), true)
end)

test.it("logically negates a number -- zero is truthy", function()
	test.equal(eval("return not 0"), false)
end)

test.it("computes length of a string", function()
	test.equal(eval("return #'abc'"), 3)
end)

test.it("computes length of a table", function()
	test.equal(eval("return #{10, 20, 30}"), 3)
end)

test.it("computes length of an empty table", function()
	test.equal(eval("return #{}"), 0)
end)

-- ============================================================================
-- Comparisons
-- ============================================================================

test.it("equal -- true", function()
	test.equal(eval("return 1 == 1"), true)
end)

test.it("equal -- false", function()
	test.equal(eval("return 1 == 2"), false)
end)

test.it("equal -- strings are interned so equal contents compare equal", function()
	test.equal(eval("local a = 'ab' local b = 'a' .. 'b' return a == b"), true)
end)

test.it("equal -- different types are never equal", function()
	test.equal(eval("return 1 == '1'"), false)
end)

test.it("not equal", function()
	test.equal(eval("return 1 ~= 2"), true)
end)

test.it("less than -- true", function()
	test.equal(eval("return 1 < 2"), true)
end)

test.it("less than -- false", function()
	test.equal(eval("return 2 < 1"), false)
end)

test.it("greater than", function()
	test.equal(eval("return 2 > 1"), true)
end)

test.it("less than or equal -- equal case", function()
	test.equal(eval("return 2 <= 2"), true)
end)

test.it("greater than or equal -- equal case", function()
	test.equal(eval("return 2 >= 2"), true)
end)

test.it("compares strings lexicographically", function()
	test.equal(eval("return 'abc' < 'abd'"), true)
end)

test.it("compares strings by prefix length", function()
	test.equal(eval("return 'ab' < 'abc'"), true)
end)

-- ============================================================================
-- String concatenation
-- ============================================================================

test.it("concatenates two strings", function()
	test.equal(out("return 'a' .. 'b'"), "ab")
end)

test.it("concatenates three strings", function()
	test.equal(out("return 'a' .. 'b' .. 'c'"), "abc")
end)

test.it("concatenates a number onto a string", function()
	test.equal(out("return 'n=' .. 42"), "n=42")
end)

test.it("concatenates two numbers into a string", function()
	test.equal(out("return 1 .. 2"), "12")
end)

test.it("concatenates in a loop", function()
	test.equal(out("local s = '' for i = 1, 4 do s = s .. i end return s"), "1234")
end)

test.it("concatenating a boolean is an error", function()
	test.includes(runtimeError("return 'a' .. true"), "concatenate")
end)

-- ============================================================================
-- Short-circuit logic
-- ============================================================================

test.it("and -- both true returns second value", function()
	test.equal(eval("return true and 42"), 42)
end)

test.it("and -- first false short-circuits", function()
	test.equal(eval("return false and 42"), false)
end)

test.it("and -- nil short-circuits", function()
	test.equal(eval("return nil and 42"), nil)
end)

test.it("or -- first true short-circuits", function()
	test.equal(eval("return true or 99"), true)
end)

test.it("or -- first false returns second", function()
	test.equal(eval("return false or 42"), 42)
end)

test.it("or -- nil returns second", function()
	test.equal(eval("return nil or 'fallback'"), "fallback")
end)

test.it("and does not evaluate its right side when short-circuiting", function()
	test.equal(out("local n = 0 local function bump() n = n + 1 return true end local _ = false and bump() return n"), "0")
end)

test.it("or does not evaluate its right side when short-circuiting", function()
	test.equal(out("local n = 0 local function bump() n = n + 1 return true end local _ = true or bump() return n"), "0")
end)

-- ============================================================================
-- Local variable declarations
-- ============================================================================

test.it("declares a local with value", function()
	test.equal(eval("local x = 42 return x"), 42)
end)

test.it("declares a local without initializer (nil)", function()
	test.equal(eval("local x return x"), nil)
end)

test.it("declares multiple locals", function()
	test.equal(eval("local a, b = 1, 2 return a + b"), 3)
end)

test.it("declares multiple locals -- more vars than exprs", function()
	test.equal(eval("local a, b = 1 return b"), nil)
end)

test.it("declares multiple locals -- more exprs than vars still evaluates them", function()
	test.equal(eval("local n = 0 local function bump() n = n + 1 return 0 end local a = 1, bump() return n"), 1)
end)

test.it("local expression uses previously declared local", function()
	test.equal(eval("local x = 1 local y = x + 2 return y"), 3)
end)

test.it("a local initializer sees the outer variable of the same name", function()
	test.equal(eval("local x = 5 local x = x + 1 return x"), 6)
end)

test.it("locals in a nested block do not leak out", function()
	test.equal(eval("local x = 1 do local x = 2 end return x"), 1)
end)

test.it("shadowing inside a block restores the outer value", function()
	test.equal(eval("local x = 'outer' do local x = 'inner' end return x"), "outer")
end)

-- ============================================================================
-- Assignments
-- ============================================================================

test.it("assigns a new value to a local", function()
	test.equal(eval("local x = 1 x = 42 return x"), 42)
end)

test.it("assigns expression to a local", function()
	test.equal(eval("local x = 1 x = x + 1 return x"), 2)
end)

test.it("multi-variable swap assignment", function()
	test.equal(eval("local a, b = 1, 2 a, b = b, a return a"), 2)
end)

test.it("multi-variable swap assignment -- second var", function()
	test.equal(eval("local a, b = 1, 2 a, b = b, a return b"), 1)
end)

test.it("assigns to a global", function()
	test.equal(eval("x = 7 return x"), 7)
end)

test.it("reads an undefined global as nil", function()
	test.equal(eval("return undefinedGlobal"), nil)
end)

test.it("assigns to a table field", function()
	test.equal(eval("local t = {} t.a = 3 return t.a"), 3)
end)

test.it("assigns to a computed table key", function()
	test.equal(eval("local t = {} t['k'] = 9 return t.k"), 9)
end)

test.it("assigns multiple targets of different kinds", function()
	test.equal(eval("local t = {} local x t.a, x = 1, 2 return t.a + x"), 3)
end)

-- ============================================================================
-- If statements
-- ============================================================================

test.it("if with true condition executes body", function()
	test.equal(eval("local x = 0 if true then x = 1 end return x"), 1)
end)

test.it("if with false condition skips body", function()
	test.equal(eval("local x = 0 if false then x = 1 end return x"), 0)
end)

test.it("if-else -- true takes then branch", function()
	test.equal(eval("local x = 0 if true then x = 1 else x = 2 end return x"), 1)
end)

test.it("if-else -- false takes else branch", function()
	test.equal(eval("local x = 0 if false then x = 1 else x = 2 end return x"), 2)
end)

test.it("if-elseif -- second condition true", function()
	test.equal(eval("local x = 0 if false then x = 1 elseif true then x = 3 else x = 2 end return x"), 3)
end)

test.it("if-elseif-else -- all conditions false", function()
	test.equal(eval("local x = 0 if false then x = 1 elseif false then x = 3 else x = 2 end return x"), 2)
end)

test.it("if with several elseif arms picks the matching one", function()
	local src = "local x = %d local r = 0 if x == 1 then r = 10 elseif x == 2 then r = 20 elseif x == 3 then r = 30 else r = 40 end return r"
	test.equal(eval(src:format(1)), 10)
	test.equal(eval(src:format(2)), 20)
	test.equal(eval(src:format(3)), 30)
	test.equal(eval(src:format(9)), 40)
end)

test.it("nested if", function()
	test.equal(eval("local x = 0 if true then if true then x = 42 end end return x"), 42)
end)

test.it("nested if-else", function()
	test.equal(eval("local x = 0 if true then if false then x = 1 else x = 2 end end return x"), 2)
end)

test.it("if returns from inside a function", function()
	test.equal(eval("local function f(n) if n > 0 then return 'pos' end return 'neg' end return f(1)"), "pos")
end)

-- ============================================================================
-- While loops
-- ============================================================================

test.it("while loop counts up", function()
	test.equal(eval("local x = 0 while x < 5 do x = x + 1 end return x"), 5)
end)

test.it("while loop with false condition does not execute", function()
	test.equal(eval("local x = 0 while false do x = 1 end return x"), 0)
end)

test.it("while loop with counter decrement", function()
	test.equal(eval("local x = 5 while x > 0 do x = x - 1 end return x"), 0)
end)

test.it("while loop with break", function()
	test.equal(eval("local i = 0 while true do i = i + 1 if i > 4 then break end end return i"), 5)
end)

test.it("while loop with continue", function()
	test.equal(eval("local i, n = 0, 0 while i < 6 do i = i + 1 if i % 2 == 0 then continue end n = n + i end return n"), 9)
end)

test.it("nested while loops", function()
	test.equal(eval("local n = 0 local i = 0 while i < 3 do local j = 0 while j < 4 do j = j + 1 n = n + 1 end i = i + 1 end return n"), 12)
end)

-- ============================================================================
-- Repeat / Until loops
-- ============================================================================

test.it("repeat-until counts up", function()
	test.equal(eval("local x = 0 repeat x = x + 1 until x == 3 return x"), 3)
end)

test.it("repeat-until always executes at least once", function()
	test.equal(eval("local x = 0 repeat x = x + 1 until true return x"), 1)
end)

test.it("repeat-until condition sees the body's locals", function()
	test.equal(eval("local n = 0 repeat local done = true n = n + 1 until done return n"), 1)
end)

test.it("repeat-until condition reads a local written in the body", function()
	test.equal(eval("local i = 0 repeat local x = i + 1 i = x until x >= 3 return i"), 3)
end)

test.it("repeat-until rebinds body locals each iteration", function()
	local src = [[
		local t, i = {}, 0
		repeat
			i = i + 1
			local v = i
			t[i] = function() return v end
		until i == 3
		return t[1]()
	]]
	test.equal(eval(src), 1)
end)

test.it("repeat-until with continue", function()
	test.equal(eval("local i, n = 0, 0 repeat i = i + 1 if i % 2 == 0 then continue end n = n + i until i >= 5 return n"), 9)
end)

test.it("repeat-until with break", function()
	test.equal(eval("local x = 0 repeat x = x + 1 if x == 2 then break end until false return x"), 2)
end)

-- ============================================================================
-- Numeric for loops
-- ============================================================================

test.it("numeric for counts up", function()
	test.equal(eval("local x = 0 for i = 1, 3 do x = x + i end return x"), 6)
end)

test.it("numeric for with step", function()
	test.equal(eval("local x = 0 for i = 1, 5, 2 do x = x + i end return x"), 9)
end)

test.it("numeric for with negative step", function()
	test.equal(eval("local x = 0 for i = 5, 1, -1 do x = x + i end return x"), 15)
end)

test.it("numeric for with a negative step that never runs", function()
	test.equal(eval("local x = 0 for i = 1, 5, -1 do x = 1 end return x"), 0)
end)

test.it("numeric for that never executes body", function()
	test.equal(eval("local x = 0 for i = 1, 0 do x = 1 end return x"), 0)
end)

test.it("numeric for runs exactly once when start equals finish", function()
	test.equal(eval("local n = 0 for i = 3, 3 do n = n + 1 end return n"), 1)
end)

test.it("numeric for -- loop variable holds the last value inside the body", function()
	test.equal(eval("local x = 0 for i = 1, 3 do x = i end return x"), 3)
end)

test.it("numeric for -- loop variable does not escape the loop", function()
	test.equal(eval("for i = 1, 3 do end return i"), nil)
end)

test.it("numeric for with a fractional step", function()
	test.equal(eval("local n = 0 for i = 1, 2, 0.5 do n = n + 1 end return n"), 3)
end)

test.it("numeric for with break", function()
	test.equal(eval("local s = 0 for i = 1, 10 do if i > 5 then break end s = s + i end return s"), 15)
end)

test.it("numeric for with continue still increments", function()
	test.equal(eval("local s = 0 for i = 1, 10 do if i % 2 == 0 then continue end s = s + i end return s"), 25)
end)

test.it("nested numeric for loops", function()
	test.equal(eval("local n = 0 for i = 1, 3 do for j = 1, 3 do n = n + 1 end end return n"), 9)
end)

test.it("break only exits the innermost loop", function()
	test.equal(eval("local n = 0 for i = 1, 3 do for j = 1, 3 do if j == 2 then break end n = n + 1 end end return n"), 3)
end)

test.it("the loop bounds are evaluated once", function()
	test.equal(eval("local n = 0 local function fin() n = n + 1 return 3 end for i = 1, fin() do end return n"), 1)
end)

-- ============================================================================
-- Generic for loops
-- ============================================================================

local ITER = "local function iter(t, i) i = i + 1 if t[i] ~= nil then return i, t[i] end end "

test.it("generic for walks a sequence", function()
	test.equal(eval(ITER .. "local s = 0 for i, v in iter, {10, 20, 30}, 0 do s = s + v end return s"), 60)
end)

test.it("generic for binds the key variable", function()
	test.equal(eval(ITER .. "local s = 0 for i, v in iter, {10, 20, 30}, 0 do s = s + i end return s"), 6)
end)

test.it("generic for over an empty sequence never runs", function()
	test.equal(eval(ITER .. "local n = 0 for i, v in iter, {}, 0 do n = n + 1 end return n"), 0)
end)

test.it("generic for with a single loop variable", function()
	test.equal(eval(ITER .. "local n = 0 for i in iter, {'a', 'b'}, 0 do n = n + i end return n"), 3)
end)

test.it("generic for with break", function()
	test.equal(eval(ITER .. "local s = 0 for i, v in iter, {1, 2, 3, 4}, 0 do if v == 3 then break end s = s + v end return s"), 3)
end)

test.it("generic for with continue", function()
	test.equal(eval(ITER .. "local s = 0 for i, v in iter, {1, 2, 3, 4}, 0 do if v == 2 then continue end s = s + v end return s"), 8)
end)

test.it("generic for over a closure iterator", function()
	local src = [[
		local function count(n)
			local i = 0
			return function() i = i + 1 if i <= n then return i end end
		end
		local s = 0
		for v in count(4) do s = s + v end
		return s
	]]
	test.equal(eval(src), 10)
end)

test.it("nested generic for loops", function()
	test.equal(eval(ITER .. "local n = 0 for _, a in iter, {1, 2}, 0 do for _, b in iter, {1, 2, 3}, 0 do n = n + 1 end end return n"), 6)
end)

-- B3: TFORCALL + JNIL replace the per-iteration MOVE/CALL/nil-test sequence.
-- These pin the semantics that fusion could get wrong: the exit test is
-- "nil", not "falsy", and the control value is the previous call's first
-- result (false included).

test.it("generic for compiles its iteration to TFORCALL + JNIL", function()
	local Op = require("lj.compiler.opcode").Op
	local src = "local t = {} for k, v in pairs(t) do t[k] = v end"
	local proto = assert(compile(parse(lex(src, "<test>"), "<test>")))
	local counts = {}
	for i = 1, proto.opCount do
		local op = proto.ops[i][1]
		counts[op] = (counts[op] or 0) + 1
	end
	test.equal(counts[Op.TFORCALL], 1, "one fused iterator call")
	test.equal(counts[Op.JNIL], 1, "one fused nil exit")
	-- The only loop-metering call left is the iterator; `pairs(t)` itself is a
	-- one-argument fused call (GETFIELD + MOVE + CALL -> CALL1).
	test.equal(counts[Op.CALL] or 0, 0, "no separate iterator CALL")
	test.equal(counts[Op.CALL1], 1, "pairs() uses the fused one-argument call")
end)

test.it("a false first result keeps a generic for going", function()
	-- Only nil ends the loop, so the control value becomes false and the
	-- iterator sees it on the next call.
	local src = [[
		local n = 0
		local function iter(_, prev)
			n = n + 1
			if n == 1 then return false end
			if n == 2 then return prev == false and "ok" or "bad" end
		end
		local got = "none"
		for v in iter, nil, 0 do got = v end
		return got
	]]
	test.equal(eval(src), "ok")
end)

test.it("a generic-for iterator that returns no values ends the loop", function()
	test.equal(eval([[
		local function none() end
		local n = 0
		for a, b in none do n = n + 1 end
		return n
	]]), 0)
end)

test.it("a generic-for over next sees every key exactly once", function()
	test.equal(eval([[
		local t = { 10, 20, 30, x = 1 }
		local n, sum = 0, 0
		for k, v in next, t do
			n = n + 1
			if type(k) == "number" then sum = sum + k * v end
		end
		return n * 1000 + sum
	]]), 4000 + 140)
end)

test.it("a generic-for over a __call object iterates through the metamethod", function()
	test.equal(eval([[
		local self = { i = 0 }
		local obj = setmetatable(self, { __call = function(s)
			s.i = s.i + 1
			if s.i <= 3 then return s.i * 7 end
		end })
		local sum = 0
		for v in obj do sum = sum + v end
		return sum
	]]), 42)
end)

test.it("a generic-for propagates an iterator error with pcall", function()
	test.equal(out([[
		local ok, err = pcall(function()
			for v in function() error("boom") end do print(v) end
		end)
		print(ok, err)
	]]), "false\tboom")
end)

test.it("a generic-for closes each iteration's captured loop variables", function()
	test.equal(out([[
		local fns = {}
		for i, v in ipairs({ "a", "b", "c" }) do
			fns[i] = function() return i .. v end
		end
		print(fns[1](), fns[2](), fns[3]())
	]]), "1a\t2b\t3c")
end)

test.it("a generic-for pads missing results with nil", function()
	test.equal(eval([[
		local function one() return 7 end
		local seen = 0
		for a, b in one do
			if a == 7 and b == nil then seen = 1 end
			break
		end
		return seen
	]]), 1)
end)

-- ============================================================================
-- Goto / labels
-- ============================================================================

test.it("goto jumps forward over statements", function()
	test.equal(eval("local x = 1 goto skip x = 2 ::skip:: return x"), 1)
end)

test.it("goto jumps to a label at the end", function()
	test.equal(eval("local x = 0 goto done x = 99 ::done:: return x"), 0)
end)

-- ============================================================================
-- Functions
-- ============================================================================

test.it("defines and calls a function returning a constant", function()
	test.equal(eval("function f() return 42 end return f()"), 42)
end)

test.it("function with parameters", function()
	test.equal(eval("function add(a, b) return a + b end return add(3, 4)"), 7)
end)

test.it("local function", function()
	test.equal(eval("local function double(n) return n * 2 end return double(21)"), 42)
end)

test.it("local function can recurse", function()
	test.equal(eval("local function fact(n) if n <= 1 then return 1 end return n * fact(n - 1) end return fact(5)"), 120)
end)

test.it("mutual recursion through locals", function()
	local src = [[
		local isOdd
		local function isEven(n) if n == 0 then return true end return isOdd(n - 1) end
		isOdd = function(n) if n == 0 then return false end return isEven(n - 1) end
		return isEven(10)
	]]
	test.equal(eval(src), true)
end)

test.it("deep recursion", function()
	test.equal(eval("local function fib(n) if n < 2 then return n end return fib(n - 1) + fib(n - 2) end return fib(20)"), 6765)
end)

test.it("function expression assigned to a local", function()
	test.equal(eval("local f = function(x) return x + 1 end return f(1)"), 2)
end)

test.it("immediately invoked function expression", function()
	test.equal(eval("return (function() return 11 end)()"), 11)
end)

test.it("missing arguments arrive as nil", function()
	test.equal(eval("local function f(a, b) return b end return f(1)"), nil)
end)

test.it("surplus arguments are discarded", function()
	test.equal(eval("local function f(a) return a end return f(1, 2, 3)"), 1)
end)

test.it("a function with no return statement returns nothing", function()
	test.equal(out("local function f() end return f()"), "")
end)

test.it("functions are values", function()
	test.equal(eval("local function apply(f, x) return f(x) end return apply(function(n) return n * 3 end, 5)"), 15)
end)

test.it("higher-order function returning a function", function()
	test.equal(eval("local function adder(n) return function(x) return x + n end end return adder(10)(5)"), 15)
end)

test.it("a call is an expression usable as an argument", function()
	test.equal(eval("local function id(x) return x end return id(id(id(7)))"), 7)
end)

test.it("calling a non-function is a runtime error", function()
	test.includes(runtimeError("local x = 5 return x()"), "call")
end)

-- ============================================================================
-- Multiple return values
-- ============================================================================

test.it("returns two values into two locals", function()
	test.equal(eval("local function f() return 1, 2 end local a, b = f() return b"), 2)
end)

test.it("returns three values into three locals", function()
	test.equal(eval("local function f() return 1, 2, 3 end local a, b, c = f() return a + b + c"), 6)
end)

test.it("extra targets beyond the returned values are nil", function()
	test.equal(eval("local function f() return 1 end local a, b = f() return b"), nil)
end)

test.it("parentheses truncate a call to one value", function()
	test.equal(eval("local function f() return 1, 2 end local a, b = (f()) return b"), nil)
end)

test.it("parentheses truncate varargs to one value", function()
	test.equal(eval("local function f(...) local a, b = (...) return b end return f(1, 2)"), nil)
end)

test.it("parentheses truncate a call used as an argument", function()
	test.equal(eval("local function two() return 3, 4 end local function count(...) return #{...} end return count((two()))"), 1)
end)

test.it("a call in the middle of a list is truncated to one value", function()
	test.equal(eval("local function f() return 1, 2 end local a, b = f(), 9 return b"), 9)
end)

test.it("a call forwards all of its results as arguments", function()
	test.equal(eval("local function two() return 3, 4 end local function add(a, b) return a + b end return add(two())"), 7)
end)

test.it("multiple returns propagate through a tail call", function()
	test.equal(eval("local function f() return 1, 2 end local function g() return f() end local a, b = g() return b"), 2)
end)

test.it("multiple assignment from a call", function()
	test.equal(eval("local function f() return 1, 2 end local a, b a, b = f() return a + b"), 3)
end)

test.it("print receives every returned value", function()
	test.equal(out("local function f() return 1, 2, 3 end print(f())"), "1\t2\t3")
end)

-- ============================================================================
-- Varargs
-- ============================================================================

test.it("forwards varargs", function()
	test.equal(eval("local function f(...) return ... end return f(9)"), 9)
end)

test.it("unpacks varargs into locals", function()
	test.equal(eval("local function f(...) local a, b = ... return b end return f(4, 5)"), 5)
end)

test.it("varargs exclude the named parameters", function()
	test.equal(eval("local function f(a, ...) local b = ... return b end return f(1, 2)"), 2)
end)

test.it("varargs are empty when none are passed", function()
	test.equal(eval("local function f(...) local a = ... return a end return f()"), nil)
end)

test.it("passes varargs on to another call", function()
	test.equal(eval("local function sum3(a, b, c) return a + b + c end local function f(...) return sum3(...) end return f(1, 2, 3)"), 6)
end)

test.it("prints all varargs", function()
	test.equal(out("local function f(...) print(...) end f('a', 'b', 'c')"), "a\tb\tc")
end)

test.it("a table constructor collects all varargs", function()
	test.equal(eval("local function f(...) return #{...} end return f(1, 2, 3)"), 3)
end)

test.it("a table constructor of varargs is indexable", function()
	test.equal(eval("local function f(...) local t = {...} return t[2] end return f('a', 'b', 'c')"), "b")
end)

test.it("a table constructor of no varargs is empty", function()
	test.equal(eval("local function f(...) return #{...} end return f()"), 0)
end)

test.it("a table constructor collects all results of a trailing call", function()
	test.equal(eval("local function two() return 7, 8 end local t = {two()} return t[2]"), 8)
end)

test.it("a table constructor appends a trailing call after fixed items", function()
	test.equal(eval("local function two() return 7, 8 end local t = {1, 2, two()} return #t * 100 + t[4]"), 408)
end)

test.it("a call that is not last in a constructor gives one value", function()
	test.equal(eval("local function two() return 7, 8 end local t = {two(), 9} return #t"), 2)
end)

test.it("named varargs arrive as a table", function()
	test.equal(eval("local function f(...xs) return #xs end return f(1, 2, 3)"), 3)
end)

test.it("named varargs are indexable", function()
	test.equal(eval("local function f(...xs) return xs[2] end return f(7, 8, 9)"), 8)
end)

test.it("named varargs after a fixed parameter", function()
	test.equal(eval("local function f(a, ...xs) return a + #xs end return f(10, 1, 2)"), 12)
end)

-- ============================================================================
-- Closures and upvalues
-- ============================================================================

test.it("closure captures a local", function()
	test.equal(eval("local x = 10 local function f() return x end return f()"), 10)
end)

test.it("closure mutates a captured local", function()
	test.equal(eval("local x = 0 local function inc() x = x + 1 end inc() inc() return x"), 2)
end)

test.it("closure sees later writes to the captured local", function()
	test.equal(eval("local x = 1 local function get() return x end x = 2 return get()"), 2)
end)

test.it("two closures share one upvalue", function()
	local src = [[
		local n = 0
		local function inc() n = n + 1 end
		local function get() return n end
		inc() inc() inc()
		return get()
	]]
	test.equal(eval(src), 3)
end)

test.it("counters made by the same factory are independent", function()
	local src = [[
		local function counter()
			local n = 0
			return function() n = n + 1 return n end
		end
		local a, b = counter(), counter()
		a() a() a()
		return a() + b()
	]]
	test.equal(eval(src), 5)
end)

test.it("upvalues survive the enclosing call returning", function()
	test.equal(eval("local function make() local v = 42 return function() return v end end local f = make() return f()"), 42)
end)

test.it("captures through two levels of nesting", function()
	local src = [[
		local x = 7
		local function outer()
			local function inner() return x end
			return inner()
		end
		return outer()
	]]
	test.equal(eval(src), 7)
end)

test.it("writes through a two-level upvalue", function()
	local src = [[
		local x = 1
		local function outer()
			local function inner() x = x + 10 end
			inner()
		end
		outer()
		return x
	]]
	test.equal(eval(src), 11)
end)

test.it("each numeric-for iteration captures its own loop variable", function()
	test.equal(eval("local t = {} for i = 1, 3 do t[i] = function() return i end end return t[2]()"), 2)
end)

test.it("each iteration captures its own block local", function()
	test.equal(eval("local t = {} for i = 1, 3 do local j = i * 10 t[i] = function() return j end end return t[3]()"), 30)
end)

test.it("closures created in a while loop capture per-iteration locals", function()
	local src = [[
		local t, i = {}, 0
		while i < 3 do
			i = i + 1
			local v = i
			t[i] = function() return v end
		end
		return t[1]()
	]]
	test.equal(eval(src), 1)
end)

test.it("a closure captures a function parameter", function()
	test.equal(eval("local function make(n) return function() return n end end return make(5)()"), 5)
end)

-- ============================================================================
-- Tables
-- ============================================================================

test.it("creates an empty table", function()
	test.includes(out("return {}"), "table:")
end)

test.it("table literal with named fields", function()
	test.equal(eval("local t = {a = 42} return t.a"), 42)
end)

test.it("table literal with several named fields", function()
	test.equal(eval("local t = {a = 1, b = 2, c = 3} return t.a + t.b + t.c"), 6)
end)

test.it("table literal with array items", function()
	test.equal(eval("local t = {'x', 'y'} return t[2]"), "y")
end)

test.it("table literal mixing array items and named fields", function()
	test.equal(eval("local t = {1, 2, name = 'z'} return t[2] .. t.name"), "2z")
end)

test.it("set and get a table field", function()
	test.equal(eval("local t = {} t.x = 10 return t.x"), 10)
end)

test.it("reads a missing field as nil", function()
	test.equal(eval("local t = {} return t.missing"), nil)
end)

test.it("table index with a computed key", function()
	test.equal(eval("local t = {[1 + 1] = 'got'} return t[2]"), "got")
end)

test.it("string keys and identifier keys are the same key", function()
	test.equal(eval("local t = {} t.k = 1 return t['k']"), 1)
end)

test.it("overwrites an existing key", function()
	test.equal(eval("local t = {a = 1} t.a = 2 return t.a"), 2)
end)

test.it("deletes a key by assigning nil", function()
	test.equal(eval("local t = {a = 1} t.a = nil return t.a"), nil)
end)

test.it("grows past the initial capacity", function()
	test.equal(eval("local t = {} for i = 1, 100 do t[i] = i * i end return t[100]"), 10000)
end)

test.it("length of a sequence built in a loop", function()
	test.equal(eval("local t = {} for i = 1, 50 do t[#t + 1] = i end return #t"), 50)
end)

test.it("nested tables", function()
	test.equal(eval("local t = {a = {b = {c = 'deep'}}} return t.a.b.c"), "deep")
end)

test.it("table of tables indexed numerically", function()
	test.equal(eval("local t = {{1, 2}, {3, 4}} return t[2][1]"), 3)
end)

test.it("boolean and number keys coexist", function()
	test.equal(eval("local t = {} t[1] = 'a' t[true] = 'b' return t[1] .. t[true]"), "ab")
end)

test.it("indexing a nil value is a runtime error", function()
	test.includes(runtimeError("local t = nil return t.x"), "index")
end)

test.it("using nil as a table key is a runtime error", function()
	test.includes(runtimeError("local t = {} t[nil] = 1"), "nil")
end)

-- ============================================================================
-- Methods
-- ============================================================================

test.it("method call passes self", function()
	test.equal(eval("local t = {x = 3} function t:get() return self.x end return t:get()"), 3)
end)

test.it("method call with arguments", function()
	test.equal(eval("local t = {v = 5} function t:add(n) return self.v + n end return t:add(4)"), 9)
end)

test.it("method defined with a dotted name", function()
	test.equal(eval("local t = {} function t.f(a) return a * 2 end return t.f(4)"), 8)
end)

test.it("methods mutate self", function()
	local src = [[
		local counter = {n = 0}
		function counter:inc() self.n = self.n + 1 return self end
		counter:inc()
		counter:inc()
		return counter.n
	]]
	test.equal(eval(src), 2)
end)

test.it("method call on a nested table", function()
	test.equal(eval("local a = {b = {v = 1}} function a.b:get() return self.v end return a.b:get()"), 1)
end)

-- ============================================================================
-- Bitwise operations
-- ============================================================================

test.it("bit or", function()
	test.equal(eval("return 0x0F | 0xF0"), 255)
end)

test.it("bit and", function()
	test.equal(eval("return 0xFF & 0x0F"), 15)
end)

test.it("bit xor", function()
	test.equal(eval("return 0xFF ~ 0x0F"), 240)
end)

test.it("bit not", function()
	test.equal(eval("return ~0"), -1)
end)

test.it("shift left", function()
	test.equal(eval("return 1 << 4"), 16)
end)

test.it("logical shift right", function()
	test.equal(eval("return 256 >> 3"), 32)
end)

test.it("arithmetic shift right keeps the sign", function()
	test.equal(eval("return -8 ~>> 1"), -4)
end)

test.it("bitwise operators combine", function()
	test.equal(eval("return (1 << 8 | 0xFF) & 0x1FF"), 511)
end)

-- ============================================================================
-- lj extensions
-- ============================================================================

test.it("!= is an alias for ~=", function()
	test.equal(eval("return 1 != 2"), true)
end)

test.it("nil-coalescing returns the right side for nil", function()
	test.equal(eval("return nil ?? 5"), 5)
end)

test.it("nil-coalescing keeps a false left side", function()
	test.equal(eval("return false ?? 5"), false)
end)

test.it("nil-coalescing chains", function()
	test.equal(eval("return nil ?? nil ?? 3"), 3)
end)

test.it("ternary picks the consequent", function()
	test.equal(eval("return true ? 'a' : 'b'"), "a")
end)

test.it("ternary picks the alternate", function()
	test.equal(eval("return false ? 'a' : 'b'"), "b")
end)

test.it("ternary on a comparison", function()
	test.equal(eval("local x = 5 return x > 3 ? 'big' : 'small'"), "big")
end)

test.it("safe navigation on nil yields nil", function()
	test.equal(eval("local t = nil return t?.x"), nil)
end)

test.it("safe navigation on a table reads the field", function()
	test.equal(eval("local t = {x = 4} return t?.x"), 4)
end)

test.it("safe navigation chains", function()
	test.equal(eval("local a = {b = {c = {d = 5}}} return a?.b?.c?.d"), 5)
end)

test.it("safe navigation stops at the first nil", function()
	test.equal(eval("local a = {b = nil} return a?.b?.c"), nil)
end)

test.it("safe index", function()
	test.equal(eval("local t = nil return t?.['k']"), nil)
end)

test.it("safe call on nil yields nil", function()
	test.equal(eval("local t = nil return t?.f?.()"), nil)
end)

test.it("safe call invokes an existing function", function()
	test.equal(eval("local t = {f = function() return 3 end} return t?.f?.()"), 3)
end)

test.it("compound assignment -- add", function()
	test.equal(eval("local x = 1 x += 5 return x"), 6)
end)

test.it("compound assignment -- subtract", function()
	test.equal(eval("local x = 10 x -= 4 return x"), 6)
end)

test.it("compound assignment -- multiply", function()
	test.equal(eval("local x = 3 x *= 4 return x"), 12)
end)

test.it("compound assignment -- concat", function()
	test.equal(out("local s = 'a' s ..= 'b' return s"), "ab")
end)

test.it("compound assignment -- bitwise or", function()
	test.equal(eval("local x = 0x0F x |= 0xF0 return x"), 255)
end)

test.it("compound assignment to an upvalue", function()
	test.equal(eval("local n = 0 local function f() n += 2 end f() f() return n"), 4)
end)

test.it("compound assignment to a global", function()
	test.equal(eval("x = 1 x += 4 return x"), 5)
end)

test.it("compound assignment to a table field", function()
	test.equal(eval("local t = {v = 1} t.v += 9 return t.v"), 10)
end)

test.it("compound assignment to an indexed element", function()
	test.equal(eval("local t = {5} t[1] += 5 return t[1]"), 10)
end)

test.it("short function expression", function()
	test.equal(eval("local f = |a, b| -> a + b return f(2, 3)"), 5)
end)

test.it("short function expression with one parameter", function()
	test.equal(eval("local f = |x| -> x * 2 return f(21)"), 42)
end)

test.it("short function expression with no parameters", function()
	test.equal(eval("local f = || -> 7 return f()"), 7)
end)

test.it("short function expression with a block body", function()
	test.equal(eval("local f = |x| -> do return x + 1 end return f(1)"), 2)
end)

test.it("const declaration reads like a local", function()
	test.equal(eval("const x = 5 return x"), 5)
end)

test.it("assigning to a const is a compile error", function()
	test.includes(compileError("const x = 1 x = 2 return x"), "const")
end)

test.it("shadowing a const is a compile error", function()
	test.includes(compileError("const x = 1 do local x = 2 end return x"), "const")
end)

-- ============================================================================
-- Combined programs
-- ============================================================================

test.it("runs a bubble sort", function()
	local src = [[
		local t = {5, 3, 8, 1, 9, 2}
		local n = #t
		for i = 1, n do
			for j = 1, n - i do
				if t[j] > t[j + 1] then
					t[j], t[j + 1] = t[j + 1], t[j]
				end
			end
		end
		local s = ''
		for i = 1, n do s = s .. t[i] end
		return s
	]]
	test.equal(out(src), "123589")
end)

test.it("builds an object with methods and closures", function()
	local src = [[
		local function Stack()
			local items, n = {}, 0
			local self = {}
			function self.push(v) n = n + 1 items[n] = v end
			function self.pop() local v = items[n] items[n] = nil n = n - 1 return v end
			function self.size() return n end
			return self
		end
		local s = Stack()
		s.push(1) s.push(2) s.push(3)
		s.pop()
		return s.size() * 100 + s.pop()
	]]
	test.equal(eval(src), 202)
end)

test.it("memoizes with a table keyed by number", function()
	local src = [[
		local memo = {}
		local function fib(n)
			if n < 2 then return n end
			if memo[n] then return memo[n] end
			local v = fib(n - 1) + fib(n - 2)
			memo[n] = v
			return v
		end
		return fib(30)
	]]
	test.equal(eval(src), 832040)
end)

test.it("runs a long loop without exhausting registers or the stack", function()
	test.equal(eval("local s = 0 for i = 1, 10000 do s = s + i end return s"), 50005000)
end)

test.it("handles a function body with many statements", function()
	local parts = {}
	for i = 1, 200 do parts[#parts + 1] = ("local a%d = %d + 1"):format(i, i) end
	parts[#parts + 1] = "return a200"
	test.equal(eval(table.concat(parts, "\n")), 201)
end)

test.it("handles a deeply nested expression", function()
	test.equal(eval("return " .. string.rep("(", 40) .. "1" .. string.rep(" + 1)", 40)), 41)
end)

test.it("handles a jump further than a byte can encode", function()
	local body = {}
	for i = 1, 400 do body[#body + 1] = ("x = x + %d"):format(i) end
	local src = "local x = 0 if x == 0 then\n" .. table.concat(body, "\n") .. "\nend return x"
	test.equal(eval(src), 80200)
end)

-- The collector recycles a whole arena block once every object in it is dead,
-- none is on a free list and none owns a malloc'd side buffer.  These cases
-- keep live data of each owning kind across enough churn to force several
-- collections, so a block recycled too early shows up as corrupt data.
test.it("keeps a live array and identity across arena block churn", function()
	local src = [[
		local live = {}
		for i = 1, 4096 do live[i] = i * 3 end
		live.name = "kept"
		local expected = "kept"
		for i = 1, 150000 do
			local t = { i, i + 1 }
			if t[2] - t[1] ~= 1 then return "corrupt" end
		end
		local sum = 0
		for i = 1, #live do sum = sum + live[i] end
		return sum .. ":" .. live.name .. ":" .. #live .. ":" .. expected
	]]
	test.equal(eval(src), "25171968:kept:4096:kept")
end)

test.it("keeps a live grown hash part across arena block churn", function()
	local src = [[
		local t = {}
		for i = 1, 300 do t["k" .. i] = i end
		for i = 1, 150000 do local x = { i } end
		local sum = 0
		for i = 1, 300 do sum = sum + t["k" .. i] end
		return sum
	]]
	test.equal(eval(src), 45150)
end)

test.it("keeps live closures and their upvalues across arena block churn", function()
	local src = [[
		local fns = {}
		for i = 1, 64 do
			local n = i
			fns[i] = function() n = n + 1 return n end
		end
		for i = 1, 150000 do
			local n = 0
			local f = function() n = n + 1 return n end
			if f() + f() ~= 3 then return "corrupt" end
		end
		local sum = 0
		for i = 1, 64 do sum = sum + fns[i]() end
		return sum
	]]
	test.equal(eval(src), 2144)
end)
