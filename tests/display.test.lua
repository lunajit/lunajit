local test = require("lde-test")
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")
local display = require("lj.compiler.display")

-- Helper: lex → parse → display
local function d(src)
	return display(parse(lex(src), src))
end

-- Atoms

test.it("displays a boolean true", function()
	local node = { type = "bool", value = true }
	test.equal(display(node), "true")
end)

test.it("displays a boolean false", function()
	local node = { type = "bool", value = false }
	test.equal(display(node), "false")
end)

test.it("displays an integer number", function()
	local node = { type = "number", value = 42 }
	test.equal(display(node), "42")
end)

test.it("displays a decimal number", function()
	local node = { type = "number", value = 3.14 }
	test.equal(display(node), "3.14")
end)

test.it("displays an identifier", function()
	local node = { type = "ident", value = "foo" }
	test.equal(display(node), "foo")
end)

-- Local declarations

test.it("displays a simple local declaration", function()
	local result = d("local x = 1")
	test.equal(result, "local x = 1")
end)

test.it("displays local with multiple variables", function()
	local result = d("local a, b = 1, 2")
	test.equal(result, "local a, b = 1, 2")
end)

test.it("displays local with boolean value", function()
	local result = d("local x = true")
	test.equal(result, "local x = true")
end)

test.it("displays local with identifier value", function()
	local result = d("local y = x")
	test.equal(result, "local y = x")
end)

-- If statements

test.it("displays a simple if statement", function()
	local result = d("if true then x = 1 end")
	test.equal(result, "if true then\n\tx = 1\nend")
end)

test.it("displays if-else", function()
	local result = d("if true then x = 1 else x = 2 end")
	test.equal(result, "if true then\n\tx = 1\nelse\n\tx = 2\nend")
end)

test.it("displays if-elseif", function()
	local result = d("if a then x = 1 elseif b then x = 2 end")
	test.equal(result, "if a then\n\tx = 1\nelseif b then\n\tx = 2\nend")
end)

test.it("displays if-elseif-else", function()
	local result = d("if a then x = 1 elseif b then x = 2 else x = 3 end")
	test.equal(result, "if a then\n\tx = 1\nelseif b then\n\tx = 2\nelse\n\tx = 3\nend")
end)

test.it("displays if with identifier condition", function()
	local result = d("if x then y = 1 end")
	test.equal(result, "if x then\n\ty = 1\nend")
end)

-- While loops

test.it("displays a simple while loop with break", function()
	local result = d("while true do break end")
	test.equal(result, "while true do\n\tbreak\nend")
end)

test.it("displays while loop with body", function()
	local result = d("while x do y = 1 end")
	test.equal(result, "while x do\n\ty = 1\nend")
end)

-- Multiple statements

test.it("displays multiple statements on separate lines", function()
	local result = d("local x = 1 local y = 2")
	test.equal(result, "local x = 1\nlocal y = 2")
end)

-- Nested constructs

test.it("displays if inside while", function()
	local result = d("while true do if x then y = 1 end end")
	test.equal(result, "while true do\n\tif x then\n\t\ty = 1\n\tend\nend")
end)

test.it("displays while inside if", function()
	local result = d("if true then while x do y = 1 end end")
	test.equal(result, "if true then\n\twhile x do\n\t\ty = 1\n\tend\nend")
end)

test.it("displays deeply nested if-elseif", function()
	local result = d("if a then if b then x = 1 else x = 2 end end")
	test.equal(result, "if a then\n\tif b then\n\t\tx = 1\n\telse\n\t\tx = 2\n\tend\nend")
end)

-- Round-trip: lex → parse → display should be idempotent for well-formed input

test.it("round-trip: local declaration", function()
	local src = "local x = 1"
	test.equal(d(src), src)
end)

test.it("round-trip: empty block", function()
	test.equal(d(""), "")
end)

-- Break and goto

test.it("displays break", function()
	test.equal(display({ type = "break" }), "break")
end)

test.it("displays goto", function()
	test.equal(display({ type = "goto", label = "lbl" }), "goto lbl")
end)

test.it("displays label", function()
	test.equal(display({ type = "label", label = "lbl" }), "::lbl::")
end)

test.it("round-trip: label", function()
	test.equal(d("::lbl::"), "::lbl::")
end)

-- Assignments

test.it("displays a simple assignment", function()
	local result = d("x = 1")
	test.equal(result, "x = 1")
end)

test.it("displays multi-variable assignment", function()
	local result = d("a, b = 1, 2")
	test.equal(result, "a, b = 1, 2")
end)

-- Strings

test.it("displays a string value", function()
	local result = d('local x = "hello"')
	test.equal(result, 'local x = "hello"')
end)

-- Nil and vararg

test.it("displays nil", function()
	test.equal(display({ type = "nil" }), "nil")
end)

test.it("displays vararg", function()
	test.equal(display({ type = "vararg" }), "...")
end)

test.it("displays nil in expression context", function()
	local result = d("local x = nil")
	test.equal(result, "local x = nil")
end)

test.it("displays vararg in expression context", function()
	local result = d("local x = ...")
	test.equal(result, "local x = ...")
end)

-- Return statement

test.it("displays return with no expressions", function()
	test.equal(display({ type = "return", exprs = {} }), "return")
end)

test.it("displays return with single expression", function()
	local node = { type = "return", exprs = { { type = "number", value = 1 } } }
	test.equal(display(node), "return 1")
end)

test.it("displays return with multiple expressions", function()
	local node = { type = "return", exprs = { { type = "number", value = 1 }, { type = "bool", value = true } } }
	test.equal(display(node), "return 1, true")
end)

test.it("round-trip: bare return", function()
	test.equal(d("return"), "return")
end)

test.it("round-trip: return with expression", function()
	test.equal(d("return 1"), "return 1")
end)

-- Repeat/until

test.it("displays repeat until", function()
	local result = d("repeat x = 1 until true")
	test.equal(result, "repeat\n\tx = 1\nuntil true")
end)

test.it("displays repeat until with multiple body statements", function()
	local result = d("repeat x = 1 y = 2 until true")
	test.equal(result, "repeat\n\tx = 1\n\ty = 2\nuntil true")
end)

-- Numeric for

test.it("displays numeric for loop", function()
	local result = d("for i = 1, 10 do x = i end")
	test.equal(result, "for i = 1, 10 do\n\tx = i\nend")
end)

test.it("displays numeric for with step", function()
	local result = d("for i = 1, 10, 2 do x = i end")
	test.equal(result, "for i = 1, 10, 2 do\n\tx = i\nend")
end)

test.it("round-trip: numeric for without body", function()
	test.equal(d("for i = 1, 10 do end"), "for i = 1, 10 do\n\t\nend")
end)

-- Generic for

test.it("displays generic for loop", function()
	local result = d("for k in ipairs do x = k end")
	test.equal(result, "for k in ipairs do\n\tx = k\nend")
end)

test.it("displays generic for with multiple vars and exprs", function()
	local result = d("for k, v in a, b do end")
	test.equal(result, "for k, v in a, b do\n\t\nend")
end)

-- Table constructors

test.it("displays empty table", function()
	test.equal(display({ type = "table", fields = {} }), "{}")
end)

test.it("displays array-like table", function()
	local result = d("local x = {1, 2, 3}")
	test.equal(result, "local x = {1, 2, 3}")
end)

test.it("displays record-like table", function()
	local result = d("local x = {a = 1, b = 2}")
	test.equal(result, "local x = {a = 1, b = 2}")
end)

test.it("displays keyed table field", function()
	local result = d("local x = {[k] = v}")
	test.equal(result, "local x = {[k] = v}")
end)

test.it("displays mixed table", function()
	local result = d("local x = {1, a = 2, [k] = 3}")
	test.equal(result, "local x = {1, a = 2, [k] = 3}")
end)

test.it("round-trip: empty table", function()
	test.equal(d("local x = {}"), "local x = {}")
end)

test.it("round-trip: nested tables", function()
	test.equal(d("local x = {{1}, {2}}"), "local x = {{1}, {2}}")
end)

-- Functions

test.it("displays anonymous function", function()
	local result = d("local x = function() return 1 end")
	test.equal(result, "local x = function()\n\treturn 1\nend")
end)

test.it("displays anonymous function with params", function()
	local result = d("local x = function(a, b) end")
	test.equal(result, "local x = function(a, b)\n\t\nend")
end)

test.it("displays global function definition", function()
	local result = d("function f() end")
	test.equal(result, "function f()\n\t\nend")
end)

test.it("displays global function with body", function()
	local result = d("function f() x = 1 return x end")
	test.equal(result, "function f()\n\tx = 1\n\treturn x\nend")
end)

test.it("displays local function definition", function()
	local result = d("local function f() end")
	test.equal(result, "local f = function()\n\t\nend")
end)

test.it("displays function with params and vararg", function()
	local result = d("function f(a, ...) end")
	test.equal(result, "function f(a, ...)\n\t\nend")
end)

test.it("round-trip: nested functions", function()
	local result = d("function f() local function g() end end")
	test.equal(result, "function f()\n\tlocal g = function()\n\t\t\n\tend\nend")
end)

-- Prefix expressions

test.it("displays field access", function()
	local result = d("local x = a.b")
	test.equal(result, "local x = a.b")
end)

test.it("displays index expression", function()
	local result = d("local x = a[k]")
	test.equal(result, "local x = a[k]")
end)

test.it("displays chained field access", function()
	local result = d("local x = a.b.c")
	test.equal(result, "local x = a.b.c")
end)

test.it("displays function call expression", function()
	local result = d("local x = f(1, 2)")
	test.equal(result, "local x = f(1, 2)")
end)

test.it("displays method call expression", function()
	local result = d("local x = obj:m(1)")
	test.equal(result, "local x = obj:m(1)")
end)

test.it("displays call with no arguments", function()
	local result = d("f()")
	test.equal(result, "f()")
end)

test.it("displays call as statement", function()
	local result = d("print(1)")
	test.equal(result, "print(1)")
end)

-- Indexed assignments

test.it("displays assignment to field", function()
	local result = d("t.x = 1")
	test.equal(result, "t.x = 1")
end)

test.it("displays assignment to index", function()
	local result = d("t[k] = 1")
	test.equal(result, "t[k] = 1")
end)

-- Do block

test.it("displays do block", function()
	local result = d("do x = 1 end")
	test.equal(result, "x = 1")
end)

-- Unary operators

test.it("displays unary minus", function()
	local result = d("local x = -a")
	test.equal(result, "local x = -a")
end)

test.it("displays unary not", function()
	local result = d("local x = not a")
	test.equal(result, "local x = not a")
end)

test.it("displays length operator", function()
	local result = d("local x = #t")
	test.equal(result, "local x = #t")
end)

-- Method-style function names

test.it("displays function with dotted name", function()
	local result = d("function t.f() end")
	test.equal(result, "t.f = function()\n\t\nend")
end)

-- Local without initializer

test.it("displays local without initializer", function()
	local result = d("local x")
	test.equal(result, "local x")
end)

test.it("displays multiple local without initializer", function()
	local result = d("local a, b")
	test.equal(result, "local a, b")
end)

-- Strings with escapes

test.it("round-trip: string with embedded quote", function()
	local result = d('local x = "he said \\"hi\\""')
	test.equal(result, 'local x = "he said \\"hi\\""')
end)

test.it("round-trip: string with backslash", function()
	local result = d('local x = "a\\\\b"')
	test.equal(result, 'local x = "a\\\\b"')
end)

-- Error handling

test.it("errors on unknown node type", function()
	local ok = pcall(function()
		display({ type = "nonexistent" })
	end)
	test.falsy(ok)
end)

-- Binary operators

test.it("displays addition", function()
	test.equal(d("local x = a + b"), "local x = a + b")
end)

test.it("displays subtraction", function()
	test.equal(d("local x = a - b"), "local x = a - b")
end)

test.it("displays multiplication", function()
	test.equal(d("local x = a * b"), "local x = a * b")
end)

test.it("displays division", function()
	test.equal(d("local x = a / b"), "local x = a / b")
end)

test.it("displays modulo", function()
	test.equal(d("local x = a % b"), "local x = a % b")
end)

test.it("displays exponentiation", function()
	test.equal(d("local x = a ^ b"), "local x = a ^ b")
end)

test.it("displays concatenation", function()
	test.equal(d("local x = a .. b"), "local x = a .. b")
end)

test.it("displays equality", function()
	test.equal(d("local x = a == b"), "local x = a == b")
end)

test.it("displays less than", function()
	test.equal(d("local x = a < b"), "local x = a < b")
end)

test.it("displays logical and", function()
	test.equal(d("local x = a and b"), "local x = a and b")
end)

test.it("displays logical or", function()
	test.equal(d("local x = a or b"), "local x = a or b")
end)

-- Bitwise operators

test.it("displays bitwise or", function()
	test.equal(d("local x = a | b"), "local x = a | b")
end)

test.it("displays bitwise and", function()
	test.equal(d("local x = a & b"), "local x = a & b")
end)

test.it("displays bitwise xor", function()
	test.equal(d("local x = a ~ b"), "local x = a ~ b")
end)

test.it("displays left shift", function()
	test.equal(d("local x = a << b"), "local x = a << b")
end)

test.it("displays right shift", function()
	test.equal(d("local x = a >> b"), "local x = a >> b")
end)
