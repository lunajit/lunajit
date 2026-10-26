-- U21: gsub classifies its replacement once and parses %0/%%/%n into a
-- template (S4), and the string byte rewrites reserve a buffer once instead
-- of allocating a one-byte string per byte (S8).
--
-- Everything here is compared as exact output, because the refactor must stay
-- byte-for-byte identical to the old per-match implementation.  U31 later
-- changed the error paths: a missing capture and an unknown replacement
-- directive now raise Lua's messages instead of printing "nil".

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
-- The replacement template
-- ============================================================================

test.it("gsub %0 inserts the whole match", function()
	test.equal(p("string.gsub('abc', 'b', '[%0]')"), "a[b]c\t1")
	test.equal(p("string.gsub('ab', '', '[%0]')"), "[]a[]b[]\t3")
	test.equal(p("string.gsub('[ab]', 'nope', '%0')"), "[ab]\t0")
end)

test.it("gsub %% is a literal percent", function()
	test.equal(p("string.gsub('abc', 'b', '%%')"), "a%c\t1")
	test.equal(p("string.gsub('a-b', '-', '100%%')"), "a100%b\t1")
	test.equal(p("string.gsub('ab', '%a', '%%%0%%')"), "%a%%b%\t2")
end)

test.it("gsub expands %1 through %9", function()
	test.equal(p("string.gsub('abcdefghi', '(a)(b)(c)(d)(e)(f)(g)(h)(i)', '%9%8%7%6%5%4%3%2%1')"),
		"ihgfedcba\t1")
	test.equal(p("string.gsub('ab', '(a)(b)', '%2%1')"), "ba\t1")
	test.equal(p("string.gsub('hello world', '(%w+)', '<%1>')"), "<hello> <world>\t2")
end)

test.it("gsub rejects a missing capture", function()
	-- U31: the old template path indexed past the capture list and printed
	-- "nil"; Lua 5.1 raises "invalid capture index" instead.
	test.equal(p("pcall(string.gsub, 'abc', '(%a+)', '[%2]')"),
		"false\tinvalid capture index")
	-- A capture-free pattern has no capture 1 either.
	test.equal(p("pcall(string.gsub, 'abc', 'b', '[%1]')"),
		"false\tinvalid capture index")
end)

test.it("gsub rejects an unknown replacement directive", function()
	-- U31: %x and a trailing % were turned into "nil" text; they are invalid
	-- replacement directives.
	test.equal(p("pcall(string.gsub, 'abc', '(%a+)', '[%x]')"),
		"false\tinvalid use of '%'")
	test.equal(p("pcall(string.gsub, 'abc', 'b', 'a%')"),
		"false\tinvalid use of '%'")
	-- The template is still only evaluated when a match is replaced, so a
	-- bad directive on an unmatched pattern stays invisible.
	test.equal(p("pcall(string.gsub, 'abc', 'z', 'a%')"), "true\tabc\t0")
	test.equal(p("pcall(string.gsub, 'abc', 'z', '%x')"), "true\tabc\t0")
end)

-- ============================================================================
-- Function and table replacements
-- ============================================================================

test.it("gsub calls a function with the captures", function()
	test.equal(p("string.gsub('a1b2', '%d', function(d) return tonumber(d) + 1 end)"), "a2b3\t2")
	test.equal(p("string.gsub('ababab', '(%a)(%a)', function(a, b) return b .. a end)"), "bababa\t3")
	test.equal(p("string.gsub('ab', '%a', function() return 7 end)"), "77\t2")
end)

test.it("gsub keeps the old nil and false results from a function", function()
	-- The ternary binds tighter than `or` in this language, so the expression
	-- is `(piece == nil) or (piece == false ? whole : tostring(piece))`: a nil
	-- result puts "true", and false keeps the whole match.  Both are the
	-- pre-refactor behavior and are locked here.
	test.equal(p("string.gsub('ab', '%a', function() return nil end)"), "truetrue\t2")
	test.equal(p("string.gsub('ab', '%a', function() return false end)"), "ab\t2")
end)

test.it("gsub runs tostring once per function replacement result", function()
	local src = [[
		local calls = 0
		local mt = { __tostring = function() calls = calls + 1 return 'T' end }
		local first = string.gsub('ab', 'a', function() return setmetatable({}, mt) end)
		local second = select(1, string.gsub('a1b2', '%d', function() return setmetatable({}, mt) end))
		print(first, calls, second)
	]]
	test.equal(out(src), "Tb\t3\taTbT")
end)

test.it("gsub indexes a table by its capture or whole match", function()
	test.equal(p("string.gsub('a=1', '(%a+)=(%d+)', {a = 'X'})"), "X\t1")
	test.equal(p("string.gsub('abc', 'b', {b = 'B'})"), "aBc\t1")
	-- A false table value keeps the whole match; a nil lookup takes the same
	-- `or` path as a nil function result and puts "true".
	test.equal(p("string.gsub('abc', 'b', {b = false})"), "abc\t1")
	test.equal(p("string.gsub('abc', 'b', {})"), "atruec\t1")
end)

test.it("gsub only touches a bad non-string replacement when a match happens", function()
	test.equal(p("pcall(string.gsub, 'abc', 'z', nil)"), "true\tabc\t0")
	test.equal(p("pcall(string.gsub, 'abc', 'b', nil)"),
		"false\tattempt to get length of a non-string/table value")
end)

-- ============================================================================
-- Limits, empty matches, anchors, size
-- ============================================================================

test.it("gsub respects every limit shape", function()
	test.equal(p("string.gsub('aaa', 'a', 'b', 0)"), "aaa\t0")
	test.equal(p("string.gsub('aaa', 'a', 'b', 2)"), "bba\t2")
	test.equal(p("string.gsub('aaa', 'a', 'b')"), "bbb\t3")
	test.equal(p("string.gsub('aaa', 'a', 'b', -1)"), "bbb\t3")
	test.equal(p("string.gsub('aaa', 'a', 'b', 100)"), "bbb\t3")
end)

test.it("gsub handles empty matches", function()
	test.equal(p("string.gsub('abc', '', '-')"), "-a-b-c-\t4")
	test.equal(p("string.gsub('ab', '', '[%0]')"), "[]a[]b[]\t3")
	test.equal(p("string.gsub('', 'x', 'y')"), "\t0")
end)

test.it("gsub keeps its anchored-scan behavior", function()
	-- The matcher stops scanning after a failed attempt, but gsub asks again
	-- from each new scan position, so the anchor is revisited per step.  That
	-- is the pre-existing engine behavior, not Lua's.
	test.equal(p("string.gsub('aaa', '^a', 'b')"), "bbb\t3")
	test.equal(p("string.gsub('abc', '^', 'X')"), "XaXbXcX\t4")
	test.equal(p("string.gsub('aaa', 'a$', 'b')"), "aab\t1")
end)

test.it("gsub handles a large subject and replacement", function()
	local src = [[
		local subject = string.rep('x', 5000) .. 'y' .. string.rep('z', 5000)
		local replacement = string.rep('Q', 3000)
		local out, count = subject:gsub('y', replacement)
		print(#out, count, out:sub(4998, 5004))
	]]
	test.equal(out(src), "13000\t1\txxxQQQQ")

	local many = [[
		local out, count = string.rep('ab', 2000):gsub('a', '[%0]')
		print(#out, count, out:sub(1, 12), out:sub(-12))
	]]
	test.equal(out(many), "8000\t2000\t[a]b[a]b[a]b\t[a]b[a]b[a]b")
end)

test.it("gsub handles NUL and high bytes through the template", function()
	test.equal(p("string.gsub('a\\0b\\0', '\\0', '_')"), "a_b_\t2")
	local src = [[
		local out, count = string.gsub('abc', 'b', '\0')
		print(#out, out:byte(2), count)
	]]
	test.equal(out(src), "3\t0\t1")
	test.equal(p("select(1, string.gsub(string.rep('\\255', 2), '\\255', '<%0>')):len()"), "6")
end)

-- ============================================================================
-- Buffer:putRange
-- ============================================================================

test.it("putRange appends a subject range and grows the buffer", function()
	test.equal(p("string.buffer.new(2):putRange('abcdef', 2, 4):tostring()"), "bcd")
	test.equal(p("string.buffer.new(2):putRange('abcdef', 2, 4):len()"), "3")
	local src = [[
		local buffer = string.buffer.new(1)
		buffer:putRange('hello', 1, 5)
		buffer:putRange(' world', 1, 6)
		print(buffer:tostring(), buffer:len())
	]]
	test.equal(out(src), "hello world\t11")
end)

test.it("putRange rejects an out-of-bounds range", function()
	test.equal(p("pcall(function() local b = string.buffer.new(2) b:putRange('abc', 0, 2) end)"),
		"false\tbuffer: putRange range out of bounds")
	test.equal(p("pcall(function() local b = string.buffer.new(2) b:putRange('abc', 1, 4) end)"),
		"false\tbuffer: putRange range out of bounds")
	-- An empty range appends nothing, which is what string.sub's clamping
	-- callers depend on.
	test.equal(p("string.buffer.new(2):putRange('abc', 2, 1):tostring()"), "")
end)

-- ============================================================================
-- S8: reverse, case shifts and rep through a pointer view
-- ============================================================================

test.it("reverse reverses bytes without per-byte strings", function()
	test.equal(p("string.reverse('abc')"), "cba")
	test.equal(p("string.reverse('')"), "")
	local src = [[
		local out = string.reverse('a\0\255')
		print(#out, out:byte(1), out:byte(2), out:byte(3))
	]]
	test.equal(out(src), "3\t255\t0\t97")
end)

test.it("upper and lower shift only ASCII letters", function()
	test.equal(p("string.upper('aBc'), string.lower('AbC')"), "ABC\tabc")
	local src = [[
		print(string.upper('a\255z'), string.lower('A\200Z'))
	]]
	test.equal(out(src), "A\255Z\ta\200z")
	local bytes = [[
		local up = string.upper('a\255z')
		print(up:byte(1), up:byte(2), up:byte(3))
	]]
	test.equal(out(bytes), "65\t255\t90")
end)

test.it("rep copies through memcpy with and without a separator", function()
	test.equal(p("string.rep('ab', 3, '-')"), "ab-ab-ab")
	test.equal(p("string.rep('ab', 3)"), "ababab")
	test.equal(p("string.rep('x', 0)"), "")
	test.equal(p("string.rep('', 5, '-')"), "----")
	test.equal(p("#string.rep('ab', 5000)"), "10000")
	test.equal(p("string.rep('x', 3, 0)"), "x0x0x")
end)
