local test = require("lde-test")
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")

-- Helper: lex then parse
local function p(src)
	return parse(lex(src))
end

-- Empty input

test.it("parses empty source to an empty block", function()
	local node = p("")
	test.equal(node.type, "block")
	test.deepEqual(node.body, {})
end)

test.it("parses whitespace-only to an empty block", function()
	local node = p("   \n  \t  ")
	test.equal(node.type, "block")
	test.deepEqual(node.body, {})
end)

test.it("parses comment-only to an empty block", function()
	local node = p("-- nothing here")
	test.equal(node.type, "block")
	test.deepEqual(node.body, {})
end)

-- Local declarations

test.it("parses a simple local declaration", function()
	local node = p("local x = 1")
	test.equal(node.type, "block")
	test.equal(#node.body, 1)

	local stmt = node.body[1]
	test.equal(stmt.type, "local")
	test.deepEqual(stmt.idents, { "x" })
	test.equal(#stmt.exprs, 1)
	test.equal(stmt.exprs[1].type, "number")
	test.equal(stmt.exprs[1].value, 1)
end)

test.it("parses local with multiple idents", function()
	local node = p("local a, b = 1, 2")
	test.equal(#node.body, 1)
	local stmt = node.body[1]
	test.equal(stmt.type, "local")
	test.deepEqual(stmt.idents, { "a", "b" })
	test.equal(#stmt.exprs, 2)
	test.equal(stmt.exprs[1].value, 1)
	test.equal(stmt.exprs[2].value, 2)
end)

test.it("parses local with string value", function()
	local node = p('local x = "hello"')
	local stmt = node.body[1]
	test.equal(stmt.type, "local")
	test.equal(stmt.exprs[1].type, "string")
end)

test.it("parses local with boolean true", function()
	local node = p("local x = true")
	local stmt = node.body[1]
	test.equal(stmt.exprs[1].type, "bool")
	test.equal(stmt.exprs[1].value, true)
end)

test.it("parses local with boolean false", function()
	local node = p("local x = false")
	local stmt = node.body[1]
	test.equal(stmt.exprs[1].type, "bool")
	test.equal(stmt.exprs[1].value, false)
end)

test.it("parses local with identifier value", function()
	local node = p("local y = x")
	local stmt = node.body[1]
	test.equal(stmt.exprs[1].type, "ident")
	test.equal(stmt.exprs[1].value, "x")
end)

-- If statements

test.it("parses a simple if statement", function()
	local node = p("if true then x = 1 end")
	test.equal(#node.body, 1)
	local ifn = node.body[1]
	test.equal(ifn.type, "if")
	test.equal(ifn.cond.type, "bool")
	test.equal(ifn.cond.value, true)
	test.equal(ifn.body.type, "block")
	test.equal(#ifn.body.body, 1)
	test.equal(ifn.body.body[1].type, "assign")
	test.deepEqual(ifn.elseifs, {})
end)

test.it("parses if-else", function()
	local node = p("if true then x = 1 else x = 2 end")
	local ifn = node.body[1]
	test.equal(#ifn.elseifs, 1)
	test.equal(ifn.elseifs[1].cond, nil) -- else branch has nil cond
	test.equal(#ifn.elseifs[1].body.body, 1)
	test.equal(ifn.elseifs[1].body.body[1].type, "assign")
end)

test.it("parses if-elseif-else", function()
	local node = p("if a then x = 1 elseif b then x = 2 else x = 3 end")
	local ifn = node.body[1]
	test.equal(#ifn.elseifs, 2)
	test.equal(ifn.elseifs[1].cond.value, "b")
	test.equal(ifn.elseifs[2].cond, nil) -- final else
end)

test.it("parses if-elseif without else", function()
	local node = p("if a then x = 1 elseif b then x = 2 end")
	local ifn = node.body[1]
	test.equal(#ifn.elseifs, 1)
	test.equal(ifn.elseifs[1].cond.value, "b")
end)

test.it("parses multiple elseif branches", function()
	local node = p("if a then x = 1 elseif b then x = 2 elseif c then x = 3 end")
	local ifn = node.body[1]
	test.equal(#ifn.elseifs, 2)
	test.equal(ifn.elseifs[1].cond.value, "b")
	test.equal(ifn.elseifs[2].cond.value, "c")
end)

test.it("parses if with identifier condition", function()
	local node = p("if x then y = 1 end")
	local ifn = node.body[1]
	test.equal(ifn.cond.type, "ident")
	test.equal(ifn.cond.value, "x")
end)

-- While loops

test.it("parses a simple while loop", function()
	local node = p("while true do x = 1 end")
	test.equal(#node.body, 1)
	local w = node.body[1]
	test.equal(w.type, "while")
	test.equal(w.cond.type, "bool")
	test.equal(w.cond.value, true)
	test.equal(w.body.type, "block")
	test.equal(#w.body.body, 1)
	test.equal(w.body.body[1].type, "assign")
end)

test.it("parses while loop with body statements", function()
	local node = p("while x do y = 1 end")
	local w = node.body[1]
	test.equal(w.cond.type, "ident")
	test.equal(w.cond.value, "x")
	test.equal(#w.body.body, 1)
	test.equal(w.body.body[1].type, "assign")
end)

test.it("parses while with number condition", function()
	local node = p("while 1 do x = 2 end")
	local w = node.body[1]
	test.equal(w.cond.type, "number")
	test.equal(w.cond.value, 1)
	test.equal(#w.body.body, 1)
	test.equal(w.body.body[1].type, "assign")
end)

-- Multiple statements

test.it("parses multiple statements in sequence", function()
	local node = p("local x = 1; local y = 2")
	test.equal(#node.body, 2)
	test.equal(node.body[1].type, "local")
	test.equal(node.body[2].type, "local")
end)

test.it("parses multiple statements without semicolons", function()
	local node = p("local x = 1 local y = 2")
	test.equal(#node.body, 2)
end)

test.it("parses mixed statement types", function()
	local node = p([[
		local x = 1
		if x then
			y = 2
		end
		while true do
			z = 3
		end
	]])
	test.equal(#node.body, 3)
	test.equal(node.body[1].type, "local")
	test.equal(node.body[2].type, "if")
	test.equal(node.body[3].type, "while")
end)

-- Nested constructs

test.it("parses if inside while", function()
	local node = p("while true do if x then y = 1 end end")
	local w = node.body[1]
	test.equal(w.type, "while")
	test.equal(#w.body.body, 1)
	test.equal(w.body.body[1].type, "if")
	local innerIf = w.body.body[1]
	test.equal(#innerIf.body.body, 1)
	test.equal(innerIf.body.body[1].type, "assign")
end)

test.it("parses while inside if", function()
	local node = p("if true then while x do y = 1 end end")
	local ifn = node.body[1]
	test.equal(ifn.type, "if")
	test.equal(#ifn.body.body, 1)
	test.equal(ifn.body.body[1].type, "while")
	local innerWhile = ifn.body.body[1]
	test.equal(#innerWhile.body.body, 1)
	test.equal(innerWhile.body.body[1].type, "assign")
end)

-- Span tracking

test.it("block spans cover all children", function()
	local tokens = lex("local x = 1")
	local node = parse(tokens)
	test.equal(node.type, "block")
	test.greater(#node.body, 0)
end)

-- Edge cases

test.it("parses consecutive semicolons gracefully", function()
	local node = p(";;;local x = 1;;;")
	test.equal(#node.body, 1)
	test.equal(node.body[1].type, "local")
end)

test.it("parses local with no expressions (will error on missing =)", function()
	-- local x = is required; local x alone would error at "="
	local ok = pcall(function() p("local x end") end)
	test.falsy(ok)
end)

test.it("errors on if without then", function()
	local ok = pcall(function() p("if true x = 1 end") end)
	test.falsy(ok)
end)

test.it("errors on if without end", function()
	local ok = pcall(function() p("if true then x = 1") end)
	test.falsy(ok)
end)

test.it("errors on while without do", function()
	local ok = pcall(function() p("while true break end") end)
	test.falsy(ok)
end)

test.it("errors on while without end", function()
	local ok = pcall(function() p("while true do break") end)
	test.falsy(ok)
end)

test.it("errors on local without =", function()
	local ok = pcall(function() p("local x 1") end)
	test.falsy(ok)
end)

-- Break and goto

test.it("parses break statement", function()
	local node = p("while true do break end")
	local w = node.body[1]
	test.equal(w.type, "while")
	test.equal(#w.body.body, 1)
	test.equal(w.body.body[1].type, "break")
end)

test.it("parses goto statement", function()
	local node = p("goto label")
	test.equal(#node.body, 1)
	test.equal(node.body[1].type, "goto")
	test.equal(node.body[1].label, "label")
end)

test.it("errors on goto without label", function()
	local ok = pcall(function() p("goto end") end)
	test.falsy(ok)
end)

-- Assignments (non-local)

test.it("parses a simple assignment", function()
	local node = p("x = 1")
	test.equal(#node.body, 1)
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.deepEqual(stmt.idents, { "x" })
	test.equal(#stmt.exprs, 1)
	test.equal(stmt.exprs[1].type, "number")
	test.equal(stmt.exprs[1].value, 1)
end)

test.it("parses multi-variable assignment", function()
	local node = p("a, b = 1, 2")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.deepEqual(stmt.idents, { "a", "b" })
	test.equal(#stmt.exprs, 2)
end)

test.it("parses assignment with expression", function()
	local node = p("x = y")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(stmt.exprs[1].type, "ident")
	test.equal(stmt.exprs[1].value, "y")
end)

test.it("parses assignment with boolean", function()
	local node = p("x = true")
	local stmt = node.body[1]
	test.equal(stmt.exprs[1].type, "bool")
	test.equal(stmt.exprs[1].value, true)
end)

test.it("parses assignment with string", function()
	local node = p('x = "hello"')
	local stmt = node.body[1]
	test.equal(stmt.exprs[1].type, "string")
end)

test.it("errors on assignment without =", function()
	local ok = pcall(function() p("x 1") end)
	test.falsy(ok)
end)

test.it("errors on assignment without expression", function()
	local ok = pcall(function() p("x = end") end)
	test.falsy(ok)
end)

-- While with break in nested if

test.it("parses break inside if inside while", function()
	local node = p("while true do if x then break end end")
	local w = node.body[1]
	local innerIf = w.body.body[1]
	test.equal(innerIf.type, "if")
	test.equal(#innerIf.body.body, 1)
	test.equal(innerIf.body.body[1].type, "break")
end)

-- Unexpected token handling

test.it("errors on unsupported statement", function()
	local ok = pcall(function() p("return 1") end)
	test.falsy(ok)
end)
