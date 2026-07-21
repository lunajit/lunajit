local test = require("lde-test")
local lex = require("lj.compiler.lexer")

-- Helper: extract just type and value from tokens for easier assertions
local function strip(tokens)
	local out = {}
	for i, t in ipairs(tokens) do
		out[i] = { type = t.type, value = t.value }
	end
	return out
end

-- Empty / whitespace / comments

test.it("returns empty for empty source", function()
	local tokens = lex("")
	test.deepEqual(tokens, {})
end)

test.it("skips whitespace", function()
	local tokens = lex("   \t  \n  ")
	test.deepEqual(tokens, {})
end)

test.it("skips comments", function()
	local tokens = lex("-- this is a comment")
	test.deepEqual(tokens, {})
end)

test.it("skips comments with whitespace", function()
	local tokens = lex("-- comment\n-- another comment")
	test.deepEqual(tokens, {})
end)

-- Identifiers

test.it("lexes a simple identifier", function()
	local tokens = lex("hello")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "hello" }
	})
end)

test.it("lexes identifiers with underscores and digits", function()
	local tokens = lex("foo_bar_123")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "foo_bar_123" }
	})
end)

test.it("lexes multiple identifiers separated by whitespace", function()
	local tokens = lex("a b c")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "ident", value = "b" },
		{ type = "ident", value = "c" },
	})
end)

-- Keywords

test.it("lexes keywords as their own type", function()
	local tokens = lex("if then else end")
	test.deepEqual(strip(tokens), {
		{ type = "if" },
		{ type = "then" },
		{ type = "else" },
		{ type = "end" },
	})
end)

test.it("lexes nil and boolean keywords", function()
	local tokens = lex("true false nil")
	test.deepEqual(strip(tokens), {
		{ type = "true" },
		{ type = "false" },
		{ type = "nil" },
	})
end)

test.it("lexes keywords without confusing them with identifiers", function()
	local tokens = lex("local x")
	test.deepEqual(strip(tokens), {
		{ type = "local" },
		{ type = "ident", value = "x" },
	})
end)

-- Numbers

test.it("lexes integer numbers", function()
	local tokens = lex("42")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 42 }
	})
end)

test.it("lexes zero", function()
	local tokens = lex("0")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 0 }
	})
end)

test.it("lexes multi-digit integers", function()
	local tokens = lex("12345")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 12345 }
	})
end)

test.it("lexes decimal numbers", function()
	local tokens = lex("3.14")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 3.14 }
	})
end)

test.it("lexes decimal numbers with leading zero", function()
	local tokens = lex("0.5")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 0.5 }
	})
end)

test.it("distinguishes integers from decimals", function()
	local tokens = lex("42 3.14")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 42 },
		{ type = "number", value = 3.14 },
	})
end)

-- Strings

test.it("lexes double-quoted strings", function()
	local tokens = lex('"hello"')
	local s = strip(tokens)
	test.equal(#s, 1)
	test.equal(s[1].type, "string")
	-- value includes the quotes
	test.includes(s[1].value, "hello")
end)

test.it("lexes empty string", function()
	local tokens = lex('""')
	local s = strip(tokens)
	test.equal(#s, 1)
	test.equal(s[1].type, "string")
end)

test.it("lexes single-quoted strings", function()
	local tokens = lex("'hello'")
	local s = strip(tokens)
	test.equal(#s, 1)
	test.equal(s[1].type, "string")
	test.includes(s[1].value, "hello")
end)

test.it("lexes single-quoted empty string", function()
	local tokens = lex("''")
	local s = strip(tokens)
	test.equal(#s, 1)
	test.equal(s[1].type, "string")
end)

-- Operators and special tokens

test.it("lexes single-character operators", function()
	local tokens = lex("+ - * / = < >")
	test.deepEqual(strip(tokens), {
		{ type = "+" },
		{ type = "-" },
		{ type = "*" },
		{ type = "/" },
		{ type = "=" },
		{ type = "<" },
		{ type = ">" },
	})
end)

test.it("lexes multi-character operators", function()
	local tokens = lex("== >= <= ~= .. ...")
	test.deepEqual(strip(tokens), {
		{ type = "==" },
		{ type = ">=" },
		{ type = "<=" },
		{ type = "~=" },
		{ type = ".." },
		{ type = "..." },
	})
end)

test.it("lexes parentheses and brackets", function()
	local tokens = lex("() [] {}")
	test.deepEqual(strip(tokens), {
		{ type = "(" },
		{ type = ")" },
		{ type = "[" },
		{ type = "]" },
		{ type = "{" },
		{ type = "}" },
	})
end)

test.it("lexes dots and commas", function()
	local tokens = lex(". , ;")
	test.deepEqual(strip(tokens), {
		{ type = "." },
		{ type = "," },
		{ type = ";" },
	})
end)

-- Spans (source positions)

test.it("records correct spans for tokens", function()
	local tokens = lex("local x = 1")
	test.equal(tokens[1].s, 1)
	test.equal(tokens[2].s, 7)
	test.equal(tokens[3].s, 9)
	test.equal(tokens[4].s, 11)
end)

-- Mixed sequences

test.it("lexes a typical local declaration", function()
	local tokens = lex("local x = 42")
	test.deepEqual(strip(tokens), {
		{ type = "local" },
		{ type = "ident",  value = "x" },
		{ type = "=" },
		{ type = "number", value = 42 },
	})
end)

test.it("lexes a complete if statement", function()
	local tokens = lex("if true then x = 1 end")
	test.deepEqual(strip(tokens), {
		{ type = "if" },
		{ type = "true" },
		{ type = "then" },
		{ type = "ident",  value = "x" },
		{ type = "=" },
		{ type = "number", value = 1 },
		{ type = "end" },
	})
end)

test.it("lexes a while loop", function()
	local tokens = lex("while true do break end")
	test.deepEqual(strip(tokens), {
		{ type = "while" },
		{ type = "true" },
		{ type = "do" },
		{ type = "break" },
		{ type = "end" },
	})
end)

test.it("lexes identifiers with comments mixed in", function()
	local tokens = lex("a -- comment\n b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "ident", value = "b" },
	})
end)

test.it("lexes decimal following integer", function()
	local tokens = lex("42 3.14")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 42 },
		{ type = "number", value = 3.14 },
	})
end)

-- Hex numbers

test.it("lexes hex number", function()
	local tokens = lex("0xFF")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 255 },
	})
end)

test.it("lexes hex number with lowercase", function()
	local tokens = lex("0x1a")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 26 },
	})
end)

-- Binary numbers

test.it("lexes binary number", function()
	local tokens = lex("0b1010")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 10 },
	})
end)

test.it("lexes binary with uppercase B", function()
	local tokens = lex("0B1111")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 15 },
	})
end)

test.it("lexes binary single digit", function()
	local tokens = lex("0b1")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 1 },
	})
end)

test.it("lexes hex float", function()
	local tokens = lex("0x1.2p3")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 9 },
	})
end)

test.it("lexes hex float with uppercase", function()
	local tokens = lex("0xA.BP+3")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 85.5 },
	})
end)

test.it("lexes hex float negative exponent", function()
	local tokens = lex("0xFFp-4")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 15.9375 },
	})
end)

-- Underscores in numbers

test.it("lexes integer with underscores", function()
	local tokens = lex("1_000")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 1000 },
	})
end)

test.it("lexes decimal with underscores", function()
	local tokens = lex("1_000.5_5")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 1000.55 },
	})
end)

test.it("lexes hex with underscores", function()
	local tokens = lex("0xFF_EE")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 65518 },
	})
end)

test.it("lexes binary with underscores", function()
	local tokens = lex("0b11_00")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 12 },
	})
end)

-- Scientific notation and leading-dot numbers

test.it("lexes scientific notation", function()
	local tokens = lex("1e10")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 1e10 },
	})
end)

test.it("lexes scientific notation with sign", function()
	local tokens = lex("1.5e-3")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 0.0015 },
	})
end)

test.it("lexes leading-dot decimal", function()
	local tokens = lex(".5")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 0.5 },
	})
end)

test.it("lexes leading-dot with exponent", function()
	local tokens = lex(".5e-3")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 0.0005 },
	})
end)

test.it("lexes decimal ending with dot", function()
	local tokens = lex("1.")
	test.deepEqual(strip(tokens), {
		{ type = "number", value = 1 },
	})
end)

-- String escapes

test.it("lexes string with escape sequences", function()
	local tokens = lex('"hello\\nworld"')
	local s = strip(tokens)
	test.equal(s[1].type, "string")
	test.equal(s[1].value, "hello\nworld")
end)

test.it("lexes string with embedded quote", function()
	local tokens = lex('"he said \\"hi\\""')
	local s = strip(tokens)
	test.equal(s[1].value, 'he said "hi"')
end)

test.it("lexes string with tab and return", function()
	local tokens = lex('"a\\tb\\rc"')
	local s = strip(tokens)
	test.equal(s[1].value, "a\tb\rc")
end)

test.it("lexes string with hex escape", function()
	local tokens = lex('"\\x41"')
	local s = strip(tokens)
	test.equal(s[1].value, "A")
end)

test.it("lexes string with hex escape and uppercase digits", function()
	local tokens = lex('"\\x2B"')
	local s = strip(tokens)
	test.equal(s[1].value, "+")
end)

-- Long strings

test.it("lexes long string", function()
	local tokens = lex("[[hello world]]")
	local s = strip(tokens)
	test.equal(s[1].type, "string")
	test.equal(s[1].value, "hello world")
end)

test.it("lexes long string with newlines", function()
	local tokens = lex("[[hello\nworld]]")
	local s = strip(tokens)
	test.equal(s[1].value, "hello\nworld")
end)

test.it("lexes nested long string", function()
	local tokens = lex("[=[hello [[world]]]=]")
	local s = strip(tokens)
	test.equal(s[1].value, "hello [[world]]")
end)

-- Long comments

test.it("skips long comment", function()
	local tokens = lex("--[[ block comment ]] x")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
	})
end)

test.it("skips nested long comment", function()
	local tokens = lex("--[=[ block --[[nested]] comment ]=] x")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
	})
end)

-- Line continuation

test.it("handles line continuation", function()
	local tokens = lex("local x = 1 \\\n + 2")
	test.deepEqual(strip(tokens), {
		{ type = "local" },
		{ type = "ident",  value = "x" },
		{ type = "=" },
		{ type = "number", value = 1 },
		{ type = "+" },
		{ type = "number", value = 2 },
	})
end)

-- Labels

test.it("lexes label token", function()
	local tokens = lex("::foo::")
	test.deepEqual(strip(tokens), {
		{ type = "label", value = "foo" },
	})
end)

test.it("lexes label with underscores and digits", function()
	local tokens = lex("::my_label_123::")
	test.deepEqual(strip(tokens), {
		{ type = "label", value = "my_label_123" },
	})
end)

-- Bitwise operators

test.it("lexes bitwise or", function()
	local tokens = lex("|")
	test.deepEqual(strip(tokens), { { type = "|" } })
end)

test.it("lexes bitwise and", function()
	local tokens = lex("&")
	test.deepEqual(strip(tokens), { { type = "&" } })
end)

test.it("lexes bitwise xor", function()
	local tokens = lex("~")
	test.deepEqual(strip(tokens), { { type = "~" } })
end)

test.it("lexes left shift", function()
	local tokens = lex("<<")
	test.deepEqual(strip(tokens), { { type = "<<" } })
end)

test.it("lexes right shift", function()
	local tokens = lex(">>")
	test.deepEqual(strip(tokens), { { type = ">>" } })
end)

test.it("lexes bitwise operators in expression", function()
	local tokens = lex("a | b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "|" },
		{ type = "ident", value = "b" },
	})
end)

-- LuaJIT 3.0 custom operators

test.it("lexes customary not operator !", function()
	local tokens = lex("!x")
	test.deepEqual(strip(tokens), {
		{ type = "!" },
		{ type = "ident", value = "x" },
	})
end)

test.it("lexes customary and operator &&", function()
	local tokens = lex("a && b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "&&" },
		{ type = "ident", value = "b" },
	})
end)

test.it("lexes customary or operator ||", function()
	local tokens = lex("a || b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "||" },
		{ type = "ident", value = "b" },
	})
end)

test.it("lexes customary not-equal operator !=", function()
	local tokens = lex("a != b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "!=" },
		{ type = "ident", value = "b" },
	})
end)

test.it("lexes nil-coalescing operator ??", function()
	local tokens = lex("a ?? b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "??" },
		{ type = "ident", value = "b" },
	})
end)

test.it("lexes safe navigation operator ?.", function()
	local tokens = lex("a?.b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "?." },
		{ type = "ident", value = "b" },
	})
end)

test.it("lexes safe index operator ?. [", function()
	local tokens = lex("a?.[b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "?." },
		{ type = "[" },
		{ type = "ident", value = "b" },
	})
end)

test.it("lexes ternary question mark ?", function()
	local tokens = lex("a ? b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "?" },
		{ type = "ident", value = "b" },
	})
end)

test.it("lexes arrow operator ->", function()
	local tokens = lex("->")
	test.deepEqual(strip(tokens), {
		{ type = "->" },
	})
end)

test.it("lexes arithmetic right shift ~>>", function()
	local tokens = lex("a ~>> b")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "a" },
		{ type = "~>>" },
		{ type = "ident", value = "b" },
	})
end)

-- LuaJIT 3.0 compound assignment operators

test.it("lexes compound add +=", function()
	local tokens = lex("x += 1")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "+=" },
		{ type = "number", value = 1 },
	})
end)

test.it("lexes compound sub -=", function()
	local tokens = lex("x -= 1")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "-=" },
		{ type = "number", value = 1 },
	})
end)

test.it("lexes compound mul *=", function()
	local tokens = lex("x *= 2")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "*=" },
		{ type = "number", value = 2 },
	})
end)

test.it("lexes compound div /=", function()
	local tokens = lex("x /= 2")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "/=" },
		{ type = "number", value = 2 },
	})
end)

test.it("lexes compound floor div //=", function()
	local tokens = lex("x //= 2")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "//=" },
		{ type = "number", value = 2 },
	})
end)

test.it("lexes compound mod %=", function()
	local tokens = lex("x %= 2")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "%=" },
		{ type = "number", value = 2 },
	})
end)

test.it("lexes compound and &=", function()
	local tokens = lex("x &= 1")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "&=" },
		{ type = "number", value = 1 },
	})
end)

test.it("lexes compound or |=", function()
	local tokens = lex("x |= 1")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "|=" },
		{ type = "number", value = 1 },
	})
end)

test.it("lexes compound shl <<=", function()
	local tokens = lex("x <<= 1")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "<<=" },
		{ type = "number", value = 1 },
	})
end)

test.it("lexes compound shr >>=", function()
	local tokens = lex("x >>= 1")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = ">>=" },
		{ type = "number", value = 1 },
	})
end)

test.it("lexes compound arithmetic shr ~>>=", function()
	local tokens = lex("x ~>>= 1")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "~>>=" },
		{ type = "number", value = 1 },
	})
end)

test.it("lexes compound concat ..=", function()
	local tokens = lex("x ..= y")
	test.deepEqual(strip(tokens), {
		{ type = "ident", value = "x" },
		{ type = "..=" },
		{ type = "ident", value = "y" },
	})
end)
