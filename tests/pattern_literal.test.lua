-- The literal fast path for string.find/string.match: a pattern with no magic
-- byte is searched with memmem instead of being compiled into items, while
-- anchored, escaped and set patterns stay on the pattern engine.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string
local function out(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Runs `expr` through print() so multiple results are visible.
---@param expr string
---@param prelude? string
---@return string
local function p(expr, prelude)
	return out((prelude or "") .. " print(" .. expr .. ")")
end

-- ============================================================================
-- Literal patterns: no magic byte, so memmem can search them directly
-- ============================================================================

test.it("literal find matches the pattern engine", function()
	test.equal(p("string.find('hello world', 'wor')"), "7\t9")
	test.equal(p("string.find('hello world', 'hello')"), "1\t5")
	test.equal(p("string.find('abcabc', 'bc')"), "2\t3")
	test.equal(p("string.find('abcabc', 'bc', 3)"), "5\t6")
	test.equal(p("string.find('hello', 'zz')"), "nil")
	test.equal(p("string.match('hello world', 'wor')"), "wor")
	test.equal(p("string.match('abcabc', 'cab')"), "cab")
	test.equal(p("string.match('hello', 'zz')"), "nil")
end)

test.it("literal find handles NUL bytes", function()
	test.equal(p("string.find('a\\0b\\0c', '\\0b')"), "2\t3")
	test.equal(p("string.find('a\\0b\\0c', 'b\\0c')"), "3\t5")
	test.equal(p("string.find('a\\0b\\0c', '\\0')"), "2\t2")
	test.equal(p("string.find('a\\0b\\0c', '\\0c')"), "4\t5")
	test.equal(p("string.find('a\\0b\\0c', '\\0z')"), "nil")
	-- The match is the literal's own bytes, NUL included.
	test.equal(p("string.match('a\\0b\\0c', 'b\\0c')"), "b\0c")
	test.equal(p("#string.match('a\\0b\\0c', 'b\\0c')"), "3")
end)

test.it("the empty pattern still behaves like the engine", function()
	test.equal(p("string.find('abc', '')"), "1\t0")
	test.equal(p("string.find('abc', '', 0)"), "1\t0")
	test.equal(p("string.find('abc', '', 4)"), "4\t3")
	-- Past the end the engine reports a match the plain memmem search does not,
	-- so that call stays on the engine and keeps its result.
	test.equal(p("string.find('abc', '', 5)"), "5\t4")
	test.equal(p("string.find('abc', '', 100)"), "100\t99")
	test.equal(p("string.match('abc', '')"), "")
	test.equal(p("string.match('abc', '', 100)"), "")
	test.equal(p("string.find('abc', '', 5, true)"), "nil")
end)

test.it("literal find reuses normalizeInit", function()
	-- Negative init counts from the end: -3 on a 6-byte subject is position 4.
	test.equal(p("string.find('abcabc', 'bc', -3)"), "5\t6")
	test.equal(p("string.find('abcabc', 'abc', -100)"), "1\t3")
	test.equal(p("string.find('abc', 'c', 0)"), "3\t3")
	test.equal(p("string.find('abcabc', 'abc', 7)"), "nil")
	test.equal(p("string.find('abcabc', 'abc', 100)"), "nil")
	test.equal(p("string.find('abcabc', 'abc', 6)"), "nil")
	test.equal(p("string.match('abcabc', 'bc', -3)"), "bc")
	test.equal(p("string.match('abcabc', 'abc', -100)"), "abc")
	test.equal(p("string.match('abc', 'a', 5)"), "nil")
	test.equal(p("string.find('abc', 'b', 1, false)"), "2\t2")
	-- A fractional init is not a byte position, so these calls keep the engine's
	-- result instead of reaching the pointer search.
	test.equal(p("string.find('abcabc', 'bc', 2.5)"), "nil")
	test.equal(p("string.match('abcabc', 'bc', 2.5)"), "nil")
end)

-- ============================================================================
-- Every magic byte keeps the pattern engine
-- ============================================================================

test.it("caret and dollar stay anchored", function()
	test.equal(p("string.find('abc', '^a')"), "1\t1")
	test.equal(p("string.find('abc', '^b')"), "nil")
	test.equal(p("string.match('abc', '^a')"), "a")
	test.equal(p("string.match('abc', 'a$')"), "nil")
	test.equal(p("string.match('abc', 'c$')"), "c")
	test.equal(p("string.find('a$b', '$')"), "4\t3")
	test.equal(p("string.match('a$b', '$')"), "")
end)

test.it("parentheses and escaped bytes stay on the slow path", function()
	test.equal(p("string.find('xay', '(a)')"), "2\t2\ta")
	test.equal(p("string.match('xay', '(a)')"), "a")
	test.equal(p("string.find('key=value', '(%w+)=(%w+)')"), "1\t9\tkey\tvalue")
	test.equal(p("string.match('key=value', '(%w+)=(%w+)')"), "key\tvalue")
	test.equal(p("string.match('50%', '%%')"), "%")
	test.equal(p("string.find('50%', '%%')"), "3\t3")
	test.equal(p("string.match('a.b', '%.')"), ".")
	test.equal(p("string.find('a.b', '%.')"), "2\t2")
	test.equal(p("string.match('a(b', '%(')"), "(")
	test.equal(p("string.match('ab12', '%a+')"), "ab")
end)

test.it("dot, sets and quantifiers stay on the slow path", function()
	test.equal(p("string.find('abc', '.')"), "1\t1")
	test.equal(p("string.match('axc', 'a.c')"), "axc")
	test.equal(p("string.find('cab', '[ab]')"), "2\t2")
	test.equal(p("string.match('cab', '[ab]+')"), "ab")
	test.equal(p("string.find('a]b', ']')"), "2\t2")
	test.equal(p("string.match('aaab', 'a*b')"), "aaab")
	test.equal(p("string.match('baaab', 'a+')"), "aaa")
	test.equal(p("string.match('color', 'colou?r')"), "color")
	test.equal(p("string.match('<a><b>', '<.->')"), "<a>")
	test.equal(p("string.find('a*b', '*')"), "2\t2")
	test.equal(p("string.find('a+b', '+')"), "2\t2")
	test.equal(p("string.find('a-b', '-')"), "2\t2")
	test.equal(p("string.find('a?b', '?')"), "2\t2")
end)

-- ============================================================================
-- Non-string subject behavior is unchanged
-- ============================================================================

test.it("non-string subjects keep their old behavior", function()
	test.equal(p("pcall(string.find, 123, '2')"),
		"false\tattempt to get length of a non-string/table value")
	test.equal(p("pcall(string.match, 123, '2')"),
		"false\tattempt to get length of a non-string/table value")
	test.equal(p("pcall(string.find, {}, 'a')"), "true\tnil")
	test.equal(p("pcall(string.match, {}, 'a')"), "true\tnil")
	test.equal(p("pcall(string.match, 'abc', 2)"),
		"false\tattempt to get length of a non-string/table value")
end)

-- ============================================================================
-- Differential: literal calls against the same bytes forced through the engine
-- ============================================================================

-- `setForm` rewrites a literal as one single-byte set per byte ("abc" ->
-- "[a][b][c]").  A literal contains no magic byte, so every byte is safe inside
-- a set, and the rewrite is semantically identical while being non-literal: it
-- always takes the pattern engine.  Comparing the two routes over a corpus of
-- subjects, literals and inits checks that the fast path never diverges.
test.it("literal results match the pattern engine over a corpus", function()
	local differential = out([==[
local function setForm(literal)
	local parts = {}
	for index = 1, #literal do parts[index] = "[" .. string.sub(literal, index, index) .. "]" end
	return table.concat(parts)
end

local subjects = {
	"", "a", "abc", "abcabc", "hello world", "a\0b\0c", "\0\0", "aaa",
	"\255x\255", "xxabcxx", "  spaced  ",
}
local literals = {
	"", "a", "abc", "b", "zz", "\0", "\0b", " ", "\255", "abcabc",
	"hello world", "xx", "c\0", "b\0c",
}
local inits = { false, -20, -3, -1, 0, 1, 2, 4, 6, 7, 100 }

local checks, mismatches = 0, 0
for subjectIndex = 1, #subjects do
	local subject = subjects[subjectIndex]
	for literalIndex = 1, #literals do
		local literal = literals[literalIndex]
		local slow = setForm(literal)
		for initIndex = 1, #inits do
			local init = inits[initIndex] or nil

			local fastFrom, fastTo = string.find(subject, literal, init)
			local slowFrom, slowTo = string.find(subject, slow, init)
			checks = checks + 1
			if fastFrom ~= slowFrom or fastTo ~= slowTo then mismatches = mismatches + 1 end

			local fastMatch = string.match(subject, literal, init)
			local slowMatch = string.match(subject, slow, init)
			checks = checks + 1
			if fastMatch ~= slowMatch then mismatches = mismatches + 1 end
		end
	end
end
print(mismatches, checks)
]==])
	test.equal(differential, "0\t3388")
end)
