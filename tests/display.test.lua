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

-- Error handling

test.it("errors on unknown node type", function()
	local ok = pcall(function()
		display({ type = "nonexistent" })
	end)
	test.falsy(ok)
end)
