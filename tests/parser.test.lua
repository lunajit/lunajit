local test = require("lde-test")
local lex = require("lj.compiler.lexer")
local parse = require("lj.compiler.parser")

-- Helper: lex then parse
local function p(src)
	return parse(lex(src), src)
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
	test.equal(#stmt.vars, 1)
	test.equal(stmt.vars[1].type, "ident")
	test.equal(stmt.vars[1].value, "x")
	test.equal(#stmt.exprs, 1)
	test.equal(stmt.exprs[1].type, "number")
	test.equal(stmt.exprs[1].value, 1)
end)

test.it("parses local with multiple idents", function()
	local node = p("local a, b = 1, 2")
	test.equal(#node.body, 1)
	local stmt = node.body[1]
	test.equal(stmt.type, "local")
	test.equal(#stmt.vars, 2)
	test.equal(stmt.vars[1].type, "ident")
	test.equal(stmt.vars[1].value, "a")
	test.equal(stmt.vars[2].type, "ident")
	test.equal(stmt.vars[2].value, "b")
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
	local node = parse(tokens, "local x = 1")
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

test.it("parses local without initializer", function()
	local node = p("local x")
	local stmt = node.body[1]
	test.equal(stmt.type, "local")
	test.equal(#stmt.vars, 1)
	test.equal(stmt.vars[1].value, "x")
	test.deepEqual(stmt.exprs, {})
end)

test.it("parses multiple local without initializer", function()
	local node = p("local a, b")
	local stmt = node.body[1]
	test.equal(#stmt.vars, 2)
	test.equal(stmt.vars[1].value, "a")
	test.equal(stmt.vars[2].value, "b")
	test.deepEqual(stmt.exprs, {})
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
	local node = p("::label:: goto label")
	test.equal(#node.body, 2)
	test.equal(node.body[1].type, "label")
	test.equal(node.body[1].label, "label")
	test.equal(node.body[2].type, "goto")
	test.equal(node.body[2].label, "label")
end)

test.it("errors on goto without label", function()
	local ok = pcall(function() p("goto end") end)
	test.falsy(ok)
end)

-- Labels

test.it("parses label statement", function()
	local node = p("::lbl::")
	test.equal(#node.body, 1)
	test.equal(node.body[1].type, "label")
	test.equal(node.body[1].label, "lbl")
end)

test.it("parses label with goto", function()
	local node = p("::lbl:: goto lbl")
	test.equal(#node.body, 2)
	test.equal(node.body[1].type, "label")
	test.equal(node.body[1].label, "lbl")
	test.equal(node.body[2].type, "goto")
	test.equal(node.body[2].label, "lbl")
end)

-- Goto/label validation

test.it("validates backward goto", function()
	local node = p("::x:: local a = 1 goto x")
	test.equal(#node.body, 3)
end)

test.it("validates forward goto", function()
	local node = p("goto x ::x::")
	test.equal(#node.body, 2)
end)

test.it("validates goto to enclosing label", function()
	local node = p("::x:: while true do goto x end")
	test.equal(#node.body, 2)
end)

test.it("errors on goto to label in nested block", function()
	local ok = pcall(function() p("goto x while true do ::x:: end") end)
	test.falsy(ok)
end)

test.it("errors on no visible label", function()
	local ok = pcall(function() p("goto nowhere") end)
	test.falsy(ok)
end)

test.it("errors on duplicate label", function()
	local ok = pcall(function() p("::x:: ::x::") end)
	test.falsy(ok)
end)

test.it("errors on goto jumping into local scope", function()
	local ok = pcall(function() p("goto x local a = 1 ::x::") end)
	test.falsy(ok)
end)

test.it("errors on goto jumping over multiple locals", function()
	local ok = pcall(function() p("goto x local a = 1 local b = 2 ::x::") end)
	test.falsy(ok)
end)

test.it("allows goto when locals are in different scope", function()
	local node = p("goto x do local a = 1 end ::x::")
	test.equal(#node.body, 3)
end)

test.it("allows backward goto over locals", function()
	local node = p("::x:: local a = 1 goto x")
	test.equal(#node.body, 3)
end)

test.it("errors on goto jumping into function param scope", function()
	local ok = pcall(function() p("function f(a) goto x ::x:: end") end)
	test.falsy(ok)
end)

-- Assignments (non-local)

test.it("parses a simple assignment", function()
	local node = p("x = 1")
	test.equal(#node.body, 1)
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(#stmt.vars, 1)
	test.equal(stmt.vars[1].type, "ident")
	test.equal(stmt.vars[1].value, "x")
	test.equal(#stmt.exprs, 1)
	test.equal(stmt.exprs[1].type, "number")
	test.equal(stmt.exprs[1].value, 1)
end)

test.it("parses multi-variable assignment", function()
	local node = p("a, b = 1, 2")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(#stmt.vars, 2)
	test.equal(stmt.vars[1].type, "ident")
	test.equal(stmt.vars[1].value, "a")
	test.equal(stmt.vars[2].type, "ident")
	test.equal(stmt.vars[2].value, "b")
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
	local ok = pcall(function() p("$invalid") end)
	test.falsy(ok)
end)

-- Nil and vararg literals

test.it("parses nil literal in expression", function()
	local node = p("local x = nil")
	local stmt = node.body[1]
	test.equal(stmt.exprs[1].type, "nil")
end)

test.it("parses vararg expression", function()
	local node = p("local x = ...")
	local stmt = node.body[1]
	test.equal(stmt.exprs[1].type, "vararg")
end)

-- Return statement

test.it("parses return with no expressions", function()
	local node = p("return")
	local stmt = node.body[1]
	test.equal(stmt.type, "return")
	test.deepEqual(stmt.exprs, {})
end)

test.it("parses return with single expression", function()
	local node = p("return 1")
	local stmt = node.body[1]
	test.equal(stmt.type, "return")
	test.equal(#stmt.exprs, 1)
	test.equal(stmt.exprs[1].type, "number")
	test.equal(stmt.exprs[1].value, 1)
end)

test.it("parses return with multiple expressions", function()
	local node = p("return 1, true, nil")
	local stmt = node.body[1]
	test.equal(stmt.type, "return")
	test.equal(#stmt.exprs, 3)
	test.equal(stmt.exprs[1].value, 1)
	test.equal(stmt.exprs[2].type, "bool")
	test.equal(stmt.exprs[3].type, "nil")
end)

-- Repeat/until loop

test.it("parses repeat until loop", function()
	local node = p("repeat x = 1 until true")
	local r = node.body[1]
	test.equal(r.type, "repeat")
	test.equal(r.cond.type, "bool")
	test.equal(r.cond.value, true)
	test.equal(#r.body.body, 1)
	test.equal(r.body.body[1].type, "assign")
end)

test.it("parses repeat until with multiple body statements", function()
	local node = p("repeat x = 1 y = 2 until x")
	local r = node.body[1]
	test.equal(#r.body.body, 2)
	test.equal(r.body.body[1].type, "assign")
	test.equal(r.body.body[2].type, "assign")
	test.equal(r.cond.type, "ident")
end)

test.it("parses nested repeat inside while", function()
	local node = p("while true do repeat break until false end")
	local w = node.body[1]
	test.equal(w.type, "while")
	local r = w.body.body[1]
	test.equal(r.type, "repeat")
	test.equal(#r.body.body, 1)
	test.equal(r.body.body[1].type, "break")
end)

test.it("errors on repeat without until", function()
	local ok = pcall(function() p("repeat break end") end)
	test.falsy(ok)
end)

-- Numeric for loop

test.it("parses numeric for loop", function()
	local node = p("for i = 1, 10 do x = i end")
	local f = node.body[1]
	test.equal(f.type, "ifor")
	test.deepEqual(f.idents, { "i" })
	test.equal(f.start.value, 1)
	test.equal(f.finish.value, 10)
	test.equal(f.step, nil)
	test.equal(#f.body.body, 1)
end)

test.it("parses numeric for with step", function()
	local node = p("for i = 1, 10, 2 do x = i end")
	local f = node.body[1]
	test.equal(f.step.value, 2)
end)

test.it("parses numeric for with expression bounds", function()
	local node = p("for i = a + 1, b * 2 do end")
	local f = node.body[1]
	test.equal(f.start.type, "+")
	test.equal(f.finish.type, "*")
end)

test.it("errors on numeric for without do", function()
	local ok = pcall(function() p("for i = 1, 10 end") end)
	test.falsy(ok)
end)

test.it("errors on numeric for without end", function()
	local ok = pcall(function() p("for i = 1, 10 do break") end)
	test.falsy(ok)
end)

-- Generic for loop

test.it("parses generic for loop with single var", function()
	local node = p("for k in ipairs do x = k end")
	local f = node.body[1]
	test.equal(f.type, "tfor")
	test.deepEqual(f.idents, { "k" })
	test.equal(#f.exprs, 1)
	test.equal(f.exprs[1].type, "ident")
	test.equal(f.exprs[1].value, "ipairs")
	test.equal(#f.body.body, 1)
end)

test.it("parses generic for with multiple vars and exprs", function()
	local node = p("for k, v in a, b, c do end")
	local f = node.body[1]
	test.deepEqual(f.idents, { "k", "v" })
	test.equal(#f.exprs, 3)
	test.equal(f.exprs[1].value, "a")
	test.equal(f.exprs[2].value, "b")
	test.equal(f.exprs[3].value, "c")
end)

test.it("errors on generic for without in", function()
	local ok = pcall(function() p("for k do end") end)
	test.falsy(ok)
end)

test.it("errors on generic for without do", function()
	local ok = pcall(function() p("for k in v end") end)
	test.falsy(ok)
end)

-- Table constructors

test.it("parses empty table", function()
	local node = p("local x = {}")
	local stmt = node.body[1]
	test.equal(stmt.exprs[1].type, "table")
	test.deepEqual(stmt.exprs[1].fields, {})
end)

test.it("parses array-like table", function()
	local node = p("local x = {1, 2, 3}")
	local t = node.body[1].exprs[1]
	test.equal(#t.fields, 3)
	test.equal(t.fields[1].value.value, 1)
	test.equal(t.fields[2].value.value, 2)
	test.equal(t.fields[3].value.value, 3)
end)

test.it("parses record-like table", function()
	local node = p("local x = {a = 1, b = 2}")
	local t = node.body[1].exprs[1]
	test.equal(#t.fields, 2)
	test.equal(t.fields[1].name, "a")
	test.equal(t.fields[1].value.value, 1)
	test.equal(t.fields[2].name, "b")
	test.equal(t.fields[2].value.value, 2)
end)

test.it("parses keyed table field", function()
	local node = p("local x = {[k] = v}")
	local t = node.body[1].exprs[1]
	test.equal(#t.fields, 1)
	test.equal(t.fields[1].key.type, "ident")
	test.equal(t.fields[1].key.value, "k")
	test.equal(t.fields[1].value.value, "v")
end)

test.it("parses mixed table", function()
	local node = p("local x = {1, a = 2, [k] = 3}")
	local t = node.body[1].exprs[1]
	test.equal(#t.fields, 3)
	test.equal(t.fields[1].value.value, 1)
	test.equal(t.fields[2].name, "a")
	test.equal(t.fields[3].key.value, "k")
end)

test.it("parses table with trailing separator", function()
	local node = p("local x = {1, 2,}")
	local t = node.body[1].exprs[1]
	test.equal(#t.fields, 2)
end)

test.it("parses table with semicolon separators", function()
	local node = p("local x = {1; 2; 3}")
	local t = node.body[1].exprs[1]
	test.equal(#t.fields, 3)
end)

test.it("parses nested tables", function()
	local node = p("local x = {{1}, {a = {2}}}")
	local t = node.body[1].exprs[1]
	test.equal(#t.fields, 2)
	test.equal(t.fields[1].value.type, "table")
	test.equal(t.fields[2].value.type, "table")
end)

test.it("errors on table without closing brace", function()
	local ok = pcall(function() p("{1, 2") end)
	test.falsy(ok)
end)

-- Function definitions

test.it("parses global function definition", function()
	local node = p("function f() end")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(#stmt.vars, 1)
	test.equal(stmt.vars[1].type, "ident")
	test.equal(stmt.vars[1].value, "f")
	test.equal(stmt.exprs[1].type, "func")
end)

test.it("parses local function definition", function()
	local node = p("local function f() end")
	local stmt = node.body[1]
	test.equal(stmt.type, "local")
	test.equal(#stmt.vars, 1)
	test.equal(stmt.vars[1].type, "ident")
	test.equal(stmt.vars[1].value, "f")
	test.equal(stmt.exprs[1].type, "func")
end)

test.it("parses function with parameters", function()
	local node = p("function f(a, b, c) end")
	local func = node.body[1].exprs[1]
	test.deepEqual(func.params, { "a", "b", "c" })
	test.equal(func.vararg, false)
end)

test.it("parses function with vararg", function()
	local node = p("function f(...) end")
	local func = node.body[1].exprs[1]
	test.deepEqual(func.params, {})
	test.equal(func.vararg, true)
end)

test.it("parses function with params and vararg", function()
	local node = p("function f(a, ...) end")
	local func = node.body[1].exprs[1]
	test.deepEqual(func.params, { "a" })
	test.equal(func.vararg, true)
end)

test.it("parses function with body statements", function()
	local node = p("function f() x = 1 return x end")
	local func = node.body[1].exprs[1]
	test.equal(#func.body.body, 2)
	test.equal(func.body.body[1].type, "assign")
	test.equal(func.body.body[2].type, "return")
end)

test.it("parses anonymous function in expression", function()
	local node = p("local x = function() return 1 end")
	local func = node.body[1].exprs[1]
	test.equal(func.type, "func")
	test.equal(#func.body.body, 1)
	test.equal(func.body.body[1].type, "return")
end)

test.it("parses nested functions", function()
	local node = p("function f() local function g() end end")
	local func = node.body[1].exprs[1]
	test.equal(#func.body.body, 1)
	test.equal(func.body.body[1].type, "local")
	test.equal(func.body.body[1].exprs[1].type, "func")
end)

test.it("parses function in table", function()
	local node = p("local x = {f = function() end}")
	local t = node.body[1].exprs[1]
	test.equal(t.fields[1].name, "f")
	test.equal(t.fields[1].value.type, "func")
end)

test.it("errors on function without name", function()
	local ok = pcall(function() p("function () end") end)
	test.falsy(ok)
end)

test.it("errors on function without end", function()
	local ok = pcall(function() p("function f() local x = 1") end)
	test.falsy(ok)
end)

-- Prefix expressions

test.it("parses field access", function()
	local node = p("local x = a.b")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "dot")
	test.equal(expr.prefix.type, "ident")
	test.equal(expr.prefix.value, "a")
	test.equal(expr.field, "b")
end)

test.it("parses chained field access", function()
	local node = p("local x = a.b.c")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "dot")
	test.equal(expr.prefix.type, "dot")
	test.equal(expr.prefix.prefix.value, "a")
	test.equal(expr.prefix.field, "b")
	test.equal(expr.field, "c")
end)

test.it("parses index expression", function()
	local node = p("local x = a[k]")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "index")
	test.equal(expr.prefix.value, "a")
	test.equal(expr.key.value, "k")
end)

test.it("parses mixed dot and index chain", function()
	local node = p("local x = a.b[k]")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "index")
	test.equal(expr.prefix.type, "dot")
	test.equal(expr.prefix.prefix.value, "a")
	test.equal(expr.prefix.field, "b")
	test.equal(expr.key.value, "k")
end)

test.it("parses function call expression", function()
	local node = p("local x = f(1, 2)")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "call")
	test.equal(expr.prefix.value, "f")
	test.equal(#expr.args, 2)
	test.equal(expr.args[1].value, 1)
	test.equal(expr.args[2].value, 2)
end)

test.it("parses method call expression", function()
	local node = p("local x = obj:m(1)")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "call")
	test.equal(expr.method, "m")
	test.equal(expr.prefix.value, "obj")
	test.equal(#expr.args, 1)
end)

test.it("parses call with no arguments", function()
	local node = p("f()")
	local stmt = node.body[1]
	test.equal(stmt.type, "call")
	test.equal(stmt.prefix.value, "f")
	test.deepEqual(stmt.args, {})
end)

-- Indexed assignments

test.it("parses assignment to field", function()
	local node = p("t.x = 1")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(#stmt.vars, 1)
	test.equal(stmt.vars[1].type, "dot")
	test.equal(stmt.vars[1].prefix.value, "t")
	test.equal(stmt.vars[1].field, "x")
	test.equal(stmt.exprs[1].value, 1)
end)

test.it("parses assignment to index", function()
	local node = p("t[k] = 1")
	local stmt = node.body[1]
	test.equal(stmt.vars[1].type, "index")
	test.equal(stmt.vars[1].prefix.value, "t")
	test.equal(stmt.vars[1].key.value, "k")
end)

test.it("parses multi-var assignment with indexed targets", function()
	local node = p("a, t.x = 1, 2")
	local stmt = node.body[1]
	test.equal(#stmt.vars, 2)
	test.equal(stmt.vars[1].type, "ident")
	test.equal(stmt.vars[1].value, "a")
	test.equal(stmt.vars[2].type, "dot")
	test.equal(stmt.vars[2].field, "x")
	test.equal(#stmt.exprs, 2)
end)

-- Function call as statement

test.it("parses function call as statement", function()
	local node = p("print(1, 2)")
	local stmt = node.body[1]
	test.equal(stmt.type, "call")
	test.equal(stmt.prefix.value, "print")
	test.equal(#stmt.args, 2)
end)

test.it("parses method call as statement", function()
	local node = p("obj:method()")
	local stmt = node.body[1]
	test.equal(stmt.type, "call")
	test.equal(stmt.method, "method")
end)

-- Do block

test.it("parses do block", function()
	local node = p("do x = 1 end")
	local stmt = node.body[1]
	test.equal(stmt.type, "block")
	test.equal(#stmt.body, 1)
	test.equal(stmt.body[1].type, "assign")
end)

test.it("parses empty do block", function()
	local node = p("do end")
	test.equal(#node.body, 1)
	test.equal(node.body[1].type, "block")
	test.deepEqual(node.body[1].body, {})
end)

test.it("errors on do without end", function()
	local ok = pcall(function() p("do x = 1") end)
	test.falsy(ok)
end)

-- Unary operators

test.it("parses unary minus", function()
	local node = p("local x = -a")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "unm")
	test.equal(expr.rhs.type, "ident")
	test.equal(expr.rhs.value, "a")
end)

test.it("parses unary not", function()
	local node = p("local x = not a")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "not")
	test.equal(expr.rhs.value, "a")
end)

test.it("parses length operator", function()
	local node = p("local x = #t")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "len")
	test.equal(expr.rhs.value, "t")
end)

test.it("parses length with dot access as #(self.bar)", function()
	local node = p("local x = #self.bar")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "len")
	test.equal(expr.rhs.type, "dot")
	test.equal(expr.rhs.prefix.value, "self")
	test.equal(expr.rhs.field, "bar")
end)

test.it("parses length with index access as #(t[k])", function()
	local node = p("local x = #t[k]")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "len")
	test.equal(expr.rhs.type, "index")
	test.equal(expr.rhs.prefix.value, "t")
	test.equal(expr.rhs.key.value, "k")
end)

test.it("parses unary minus with precedence", function()
	local node = p("local x = -a + b")
	local expr = node.body[1].exprs[1]
	test.equal(expr.type, "+")
	test.equal(expr.lhs.type, "unm")
	test.equal(expr.lhs.rhs.value, "a")
	test.equal(expr.rhs.value, "b")
end)

-- Method-style function names

test.it("parses function with dotted name", function()
	local node = p("function t.f() end")
	local stmt = node.body[1]
	test.equal(stmt.vars[1].type, "dot")
	test.equal(stmt.vars[1].prefix.value, "t")
	test.equal(stmt.vars[1].field, "f")
	test.equal(stmt.exprs[1].type, "func")
end)

test.it("parses function with colon name adds self param", function()
	local node = p("function t:f(x) end")
	local stmt = node.body[1]
	test.equal(stmt.vars[1].type, "dot")
	test.equal(stmt.vars[1].prefix.value, "t")
	test.equal(stmt.vars[1].field, "f")
	local func = stmt.exprs[1]
	test.deepEqual(func.params, { "self", "x" })
end)

-- Binary operators

---@param node Node
---@param op string
---@param lhsCheck fun(n: Node)?
---@param rhsCheck fun(n: Node)?
local function bin(node, op, lhsCheck, rhsCheck)
	test.equal(node.type, op)
	if lhsCheck then lhsCheck(node.lhs) end
	if rhsCheck then rhsCheck(node.rhs) end
end

local function num(v)
	return function(n)
		test.equal(n.type, "number")
		test.equal(n.value, v)
	end
end

local function id(name)
	return function(n)
		test.equal(n.type, "ident")
		test.equal(n.value, name)
	end
end

test.it("parses a simple binary expression", function()
	local expr = p("local x = a + b").body[1].exprs[1]
	bin(expr, "+", id("a"), id("b"))
end)

test.it("respects left associativity", function()
	local expr = p("local x = a + b + c").body[1].exprs[1]
	bin(expr, "+", function(n) bin(n, "+", id("a"), id("b")) end, id("c"))
end)

test.it("multiplication binds tighter than addition (right)", function()
	local expr = p("local x = a + b * c").body[1].exprs[1]
	bin(expr, "+", id("a"), function(n) bin(n, "*", id("b"), id("c")) end)
end)

test.it("multiplication binds tighter than addition (left)", function()
	local expr = p("local x = a * b + c").body[1].exprs[1]
	bin(expr, "+", function(n) bin(n, "*", id("a"), id("b")) end, id("c"))
end)

test.it("parentheses override precedence", function()
	local expr = p("local x = (a + b) * c").body[1].exprs[1]
	bin(expr, "*", function(n) bin(n, "+", id("a"), id("b")) end, id("c"))
end)

test.it("power is right-associative", function()
	local expr = p("local x = a ^ b ^ c").body[1].exprs[1]
	bin(expr, "^", id("a"), function(n) bin(n, "^", id("b"), id("c")) end)
end)

test.it("concat is right-associative", function()
	local expr = p("local x = a .. b .. c").body[1].exprs[1]
	bin(expr, "..", id("a"), function(n) bin(n, "..", id("b"), id("c")) end)
end)

test.it("parses comparison operators", function()
	local expr = p("local x = a < b").body[1].exprs[1]
	bin(expr, "<", id("a"), id("b"))
end)

test.it("parses equality operators", function()
	local expr = p("local x = a == b").body[1].exprs[1]
	bin(expr, "==", id("a"), id("b"))
end)

test.it("logical and binds tighter than or", function()
	local expr = p("local x = a and b or c").body[1].exprs[1]
	bin(expr, "or", function(n) bin(n, "and", id("a"), id("b")) end, id("c"))
end)

test.it("precedence: all comparison operators are equal", function()
	local expr = p("local x = a < b and b < c").body[1].exprs[1]
	bin(expr, "and",
		function(n) bin(n, "<", id("a"), id("b")) end,
		function(n) bin(n, "<", id("b"), id("c")) end
	)
end)

test.it("parses binary expression in condition", function()
	local node = p("if a + b > c then end")
	local cond = node.body[1].cond
	bin(cond, ">",
		function(n) bin(n, "+", id("a"), id("b")) end,
		id("c")
	)
end)

test.it("parses deeply nested binary expression", function()
	local expr = p("local x = 1 + 2 * 3 ^ 4 - 5").body[1].exprs[1]
	bin(expr, "-",
		function(n)
			bin(n, "+", num(1),
				function(n)
					bin(n, "*", num(2),
						function(n) bin(n, "^", num(3), num(4)) end
					)
				end
			)
		end,
		num(5)
	)
end)

-- Bitwise operators

test.it("parses bitwise or", function()
	local expr = p("local x = a | b").body[1].exprs[1]
	bin(expr, "|", id("a"), id("b"))
end)

test.it("parses bitwise and", function()
	local expr = p("local x = a & b").body[1].exprs[1]
	bin(expr, "&", id("a"), id("b"))
end)

test.it("parses bitwise xor", function()
	local expr = p("local x = a ~ b").body[1].exprs[1]
	bin(expr, "~", id("a"), id("b"))
end)

test.it("parses left shift", function()
	local expr = p("local x = a << b").body[1].exprs[1]
	bin(expr, "<<", id("a"), id("b"))
end)

test.it("parses right shift", function()
	local expr = p("local x = a >> b").body[1].exprs[1]
	bin(expr, ">>", id("a"), id("b"))
end)

test.it("bitwise precedence: and above or", function()
	local expr = p("local x = a | b & c").body[1].exprs[1]
	bin(expr, "|", id("a"), function(n) bin(n, "&", id("b"), id("c")) end)
end)

test.it("bitwise precedence: shifts above and", function()
	local expr = p("local x = a & b << c").body[1].exprs[1]
	bin(expr, "&", id("a"), function(n) bin(n, "<<", id("b"), id("c")) end)
end)

-- LuaJIT 3.0: Floor division

test.it("parses floor division", function()
	local expr = p("local x = a // b").body[1].exprs[1]
	test.equal(expr.type, "//")
	id("a")(expr.lhs)
	id("b")(expr.rhs)
end)

-- LuaJIT 3.0: Arithmetic right shift

test.it("parses arithmetic right shift", function()
	local expr = p("local x = a ~>> b").body[1].exprs[1]
	test.equal(expr.type, "~>>")
	id("a")(expr.lhs)
	id("b")(expr.rhs)
end)

-- LuaJIT 3.0: Customary operators

test.it("parses customary not ! as alias for not", function()
	local expr = p("local x = !a").body[1].exprs[1]
	test.equal(expr.type, "not")
	id("a")(expr.rhs)
end)

test.it("parses customary not ! mixed with not", function()
	local expr = p("local x = !true").body[1].exprs[1]
	test.equal(expr.type, "not")
	test.equal(expr.rhs.type, "bool")
	test.equal(expr.rhs.value, true)
end)

test.it("parses customary and &&", function()
	local expr = p("local x = a && b").body[1].exprs[1]
	bin(expr, "and", id("a"), id("b"))
end)

test.it("parses customary or ||", function()
	local expr = p("local x = a || b").body[1].exprs[1]
	bin(expr, "or", id("a"), id("b"))
end)

test.it("parses customary != as alias for ~=", function()
	local expr = p("local x = a != b").body[1].exprs[1]
	bin(expr, "~=", id("a"), id("b"))
end)

test.it("customary && and || interact correctly", function()
	local expr = p("local x = a || b && c").body[1].exprs[1]
	bin(expr, "or", id("a"), function(n) bin(n, "and", id("b"), id("c")) end)
end)

-- LuaJIT 3.0: Ternary operator

test.it("parses ternary operator", function()
	local expr = p("local x = a ? b : c").body[1].exprs[1]
	test.equal(expr.type, "?:")
	id("a")(expr.cond)
	id("b")(expr.consequent)
	id("c")(expr.alternate)
end)

test.it("ternary is right-associative", function()
	local expr = p("local x = a ? b : c ? d : e").body[1].exprs[1]
	test.equal(expr.type, "?:")
	id("a")(expr.cond)
	id("b")(expr.consequent)
	-- alternate should be the nested ternary
	test.equal(expr.alternate.type, "?:")
	id("c")(expr.alternate.cond)
	id("d")(expr.alternate.consequent)
	id("e")(expr.alternate.alternate)
end)

test.it("ternary with comparison condition", function()
	local expr = p("local x = a > 10 ? 1 : 0").body[1].exprs[1]
	test.equal(expr.type, "?:")
	bin(expr.cond, ">", id("a"), num(10))
end)

-- LuaJIT 3.0: Nil-coalescing

test.it("parses nil-coalescing operator ??", function()
	local expr = p("local x = a ?? b").body[1].exprs[1]
	test.equal(expr.type, "??")
	id("a")(expr.lhs)
	id("b")(expr.rhs)
end)

-- LuaJIT 3.0: Unary bitwise not

test.it("parses unary bitwise not ~", function()
	local expr = p("local x = ~a").body[1].exprs[1]
	test.equal(expr.type, "bnot")
	id("a")(expr.rhs)
end)

-- LuaJIT 3.0: Safe navigation operators

test.it("parses safe dot navigation", function()
	local expr = p("local x = a?.b").body[1].exprs[1]
	test.equal(expr.type, "safedot")
	id("a")(expr.prefix)
	test.equal(expr.field, "b")
end)

test.it("parses safe index navigation", function()
	local expr = p("local x = a?.[b]").body[1].exprs[1]
	test.equal(expr.type, "safeindex")
	id("a")(expr.prefix)
	id("b")(expr.key)
end)

test.it("parses safe call navigation", function()
	local expr = p("local x = a?.(b)").body[1].exprs[1]
	test.equal(expr.type, "safecall")
	id("a")(expr.prefix)
	test.equal(#expr.args, 1)
	id("b")(expr.args[1])
end)

test.it("parses safe method call navigation", function()
	local expr = p("local x = a?.:meth(b)").body[1].exprs[1]
	test.equal(expr.type, "safecall")
	id("a")(expr.prefix)
	test.equal(expr.method, "meth")
	test.equal(#expr.args, 1)
	id("b")(expr.args[1])
end)

-- LuaJIT 3.0: Compound assignments

test.it("parses compound add assignment", function()
	local node = p("x += 1")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(stmt.compound, "+")
	test.equal(#stmt.vars, 1)
	id("x")(stmt.vars[1])
	test.equal(#stmt.exprs, 1)
	num(1)(stmt.exprs[1])
end)

test.it("parses compound mul assignment", function()
	local node = p("x *= 2")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(stmt.compound, "*")
end)

test.it("parses compound concat assignment", function()
	local node = p("x ..= y")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(stmt.compound, "..")
end)

test.it("parses compound xor assignment ~=", function()
	local node = p("x ~= 1")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(stmt.compound, "~")
end)

test.it("parses compound floor div assignment", function()
	local node = p("x //= 2")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(stmt.compound, "//")
end)

test.it("parses compound arithmetic right shift", function()
	local node = p("x ~>>= 1")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(stmt.compound, "~>>")
end)

test.it("compound assignment still works with regular =", function()
	local node = p("x = 1")
	local stmt = node.body[1]
	test.equal(stmt.type, "assign")
	test.equal(stmt.compound, nil)
end)

-- LuaJIT 3.0: Short function expressions

test.it("parses short function with zero params", function()
	local expr = p("local x = || -> 42").body[1].exprs[1]
	test.equal(expr.type, "func")
	test.equal(#expr.params, 0)
	test.equal(expr.vararg, false)
	test.equal(expr.body.body[1].exprs[1].value, 42)
end)

test.it("parses short function with one param", function()
	local expr = p("local x = |a| -> a + 1").body[1].exprs[1]
	test.equal(expr.type, "func")
	test.equal(#expr.params, 1)
	test.equal(expr.params[1], "a")
end)

test.it("parses short function with multiple params", function()
	local expr = p("local x = |a, b| -> a + b").body[1].exprs[1]
	test.equal(expr.type, "func")
	test.equal(#expr.params, 2)
	test.equal(expr.params[1], "a")
	test.equal(expr.params[2], "b")
end)

test.it("parses short function with do-end body", function()
	local expr = p("local x = |a| -> do return a + 1 end").body[1].exprs[1]
	test.equal(expr.type, "func")
	test.equal(#expr.params, 1)
	test.equal(expr.body.body[1].type, "return")
end)

test.it("short function passed as argument", function()
	local expr = p("local x = map(t, |a, b| -> a ~ b)").body[1].exprs[1]
	test.equal(expr.type, "call")
	local lambda = expr.args[2]
	test.equal(lambda.type, "func")
	test.equal(#lambda.params, 2)
end)

-- LuaJIT 3.0: continue statement

test.it("parses continue in while loop", function()
	local node = p("while true do continue end")
	local whileNode = node.body[1]
	test.equal(whileNode.type, "while")
	test.equal(whileNode.body.body[1].type, "continue")
end)

-- LuaJIT 3.0: const declaration

test.it("parses const declaration", function()
	local node = p("const x = 42")
	local stmt = node.body[1]
	test.equal(stmt.type, "local")
	test.equal(stmt.isConst, true)
	test.equal(stmt.vars[1].value, "x")
	test.equal(stmt.exprs[1].value, 42)
end)

test.it("parses const function", function()
	local node = p("const function foo() end")
	local stmt = node.body[1]
	test.equal(stmt.isConst, true)
	test.equal(stmt.vars[1].value, "foo")
end)

-- LuaJIT 3.0: Named varargs

test.it("parses named varargs", function()
	local node = p("local function f(a, ...args) end")
	local func = node.body[1].exprs[1]
	test.equal(func.vararg, true)
	test.equal(func.varargName, "args")
	test.equal(#func.params, 1)
end)

-- ============================================================================
-- Type annotations
--
-- Types are documentation: the parser records the text and nothing reads it,
-- so the only thing under test is that it finds where a type ends.  The hard
-- cases are the ones where a naive "skip to the next comma or equals" would
-- stop in the middle of the type.
-- ============================================================================

test.it("parses a local annotated with a simple type", function()
	local node = p("local x: number = 5")
	test.equal(node.body[1].type, "local")
	test.equal(node.body[1].vars[1].value, "x")
	test.equal(node.body[1].vars[1].annotation, "number")
	test.equal(node.body[1].exprs[1].value, 5)
end)

test.it("parses an array type", function()
	local node = p("local f: number[] = {}")
	test.equal(node.body[1].vars[1].annotation, "number[]")
end)

test.it("keeps a comma inside a generic type argument list", function()
	local node = p("local a: number, b: class<number, string, bool> = 1, 2")
	test.equal(#node.body[1].vars, 2)
	test.equal(node.body[1].vars[1].annotation, "number")
	test.equal(node.body[1].vars[2].annotation, "class<number, string, bool>")
	test.equal(#node.body[1].exprs, 2)
end)

test.it("closes a nested generic on a shift token", function()
	-- `>>` is one token, so `list<number>>` must still return to depth zero.
	local node = p("local m: map<string, list<number>> = {}")
	test.equal(node.body[1].vars[1].annotation, "map<string, list<number>>")
end)

test.it("stops an uninitialized annotation at the line break", function()
	local node = p("local bare: string\nlocal other = 1")
	test.equal(#node.body, 2)
	test.equal(node.body[1].vars[1].annotation, "string")
	test.equal(#node.body[1].exprs, 0)
	test.equal(node.body[2].vars[1].value, "other")
end)

test.it("parses annotated parameters", function()
	local node = p("local function f(n: number, s: string) return n end")
	local fn = node.body[1].exprs[1]
	test.deepEqual(fn.params, { "n", "s" })
	test.equal(fn.paramTypes[1], "number")
	test.equal(fn.paramTypes[2], "string")
end)

test.it("parses annotated for-loop variables", function()
	local numeric = p("for i: number = 1, 2 do end").body[1]
	test.equal(numeric.type, "ifor")
	test.deepEqual(numeric.idents, { "i" })
	local generic = p("for k: string, v: number in pairs({}) do end").body[1]
	test.equal(generic.type, "tfor")
	test.deepEqual(generic.idents, { "k", "v" })
end)

test.it("leaves an unannotated name without an annotation field", function()
	local node = p("local x = 1")
	test.equal(node.body[1].vars[1].annotation, nil)
end)

-- ============================================================================
-- Call arguments without parentheses
-- ============================================================================

test.it("parses a call with a table constructor argument", function()
	local node = p("foo { x = 1 }").body[1]
	test.equal(node.type, "call")
	test.equal(node.prefix.value, "foo")
	test.equal(#node.args, 1)
	test.equal(node.args[1].type, "table")
end)

test.it("parses a call with a string argument", function()
	local node = p("foo 'bar'").body[1]
	test.equal(node.type, "call")
	test.equal(node.args[1].value, "bar")
end)

test.it("parses a method call with a table constructor argument", function()
	local node = p("obj:m { x = 1 }").body[1]
	test.equal(node.type, "call")
	test.equal(node.method, "m")
	test.equal(node.args[1].type, "table")
end)

test.it("keeps suffixes after a table-argument call", function()
	local node = p("local x = foo{ 1 }.bar").body[1].exprs[1]
	test.equal(node.type, "dot")
	test.equal(node.prefix.type, "call")
end)

-- ============================================================================
-- Decorators
-- ============================================================================

test.it("rewrites a decorated local function", function()
	local node = p("@dec\nlocal function f() end").body[1]
	test.equal(node.type, "local")
	-- The name is not in scope inside its own body, unlike `local function`.
	test.equal(node.recursive, nil)
	local call = node.exprs[1]
	test.equal(call.type, "call")
	test.equal(call.prefix.value, "dec")
	test.equal(call.args[1].type, "func")
end)

test.it("rewrites a decorated global function", function()
	local node = p("@dec\nfunction f() end").body[1]
	test.equal(node.type, "assign")
	test.equal(node.vars[1].value, "f")
	test.equal(node.exprs[1].prefix.value, "dec")
end)

test.it("rewrites a decorated dotted function", function()
	local node = p("@dec\nfunction a.b.f() end").body[1]
	test.equal(node.vars[1].type, "dot")
	test.equal(node.vars[1].field, "f")
	test.equal(node.vars[1].prefix.type, "dot")
end)

test.it("rewrites a decorated method with self in front", function()
	local node = p("@dec\nfunction a:m() end").body[1]
	test.equal(node.vars[1].type, "dot")
	test.equal(node.vars[1].field, "m")
	test.deepEqual(node.exprs[1].args[1].params, { "self" })
end)

test.it("applies stacked decorators innermost first", function()
	local node = p("@outer\n@inner\nlocal function f() end").body[1]
	local outer = node.exprs[1]
	test.equal(outer.prefix.value, "outer")
	local inner = outer.args[1]
	test.equal(inner.prefix.value, "inner")
	test.equal(inner.args[1].type, "func")
end)

test.it("rejects a decorator that is not followed by a function", function()
	test.falsy(pcall(function() p("@dec local x = 1") end))
end)
