-- U31: the pattern engine reported several malformed constructs through
-- internal comparison/arithmetic errors, printed "nil" for a missing gsub
-- capture, and returned an unfinished capture as a successful match.  These
-- tests pin Lua 5.1's error text and keep valid neighbouring patterns on the
-- fast path.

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

local MALFORMED_END = "false\tmalformed pattern (ends with '%')"

test.it("a trailing % in a pattern is a malformed pattern", function()
	test.equal(p("pcall(string.find, 'abc', 'abc%')"), MALFORMED_END)
	test.equal(p("pcall(string.match, 'abc', '%')"), MALFORMED_END)
	test.equal(p("pcall(string.gsub, 'abc', 'abc%', 'x')"), MALFORMED_END)
	-- gmatch compiles the pattern when it is called, not on first iteration.
	test.equal(p("pcall(string.gmatch, 'abc', 'abc%')"), MALFORMED_END)
end)

test.it("valid %% patterns still match after the change", function()
	test.equal(p("string.find('%', '%%')"), "1\t1")
	test.equal(p("string.match('a%b', 'a%%b')"), "a%b")
	test.equal(p("string.find('abc%', 'abc%%')"), "1\t4")
	-- The plain path never compiles a pattern, so a literal % is not magic.
	test.equal(p("string.find('abc%', 'abc%', 1, true)"), "1\t4")
end)

test.it("an escape at the end of a set leaves the set unclosed", function()
	test.equal(p("pcall(string.find, 'abc', '[%')"),
		"false\tmalformed pattern (missing ']')")
	test.equal(p("pcall(string.find, 'abc', '[a%]')"),
		"false\tmalformed pattern (missing ']')")
	test.equal(p("pcall(string.find, 'abc', '[a')"),
		"false\tmalformed pattern (missing ']')")
	-- An escaped ']' is a set member, then the set closes normally.
	test.equal(p("string.find('a]b', '[%]]')"), "2\t2")
	test.equal(p("string.match('a]b', 'a[%]]b')"), "a]b")
end)

test.it("a back-reference to a missing capture is invalid", function()
	test.equal(p("pcall(string.find, 'abc', '%1')"),
		"false\tinvalid capture index")
	test.equal(p("pcall(string.find, 'abc', '(a)%2')"),
		"false\tinvalid capture index")
	-- A capture still open when %1 is reached has no length to compare.
	test.equal(p("pcall(string.match, 'abc', '(a%1)')"),
		"false\tinvalid capture index")
	test.equal(p("pcall(string.gsub, 'abc', '(a)', '%2')"),
		"false\tinvalid capture index")
end)

test.it("a finished back-reference still matches", function()
	test.equal(p("string.find('abcabc', '(abc)%1')"), "1\t6\tabc")
	test.equal(p("string.match('abcabc', '(abc)%1')"), "abc")
	test.equal(p("string.find('abc', '%a')"), "1\t1")
end)

test.it("an unfinished capture is an error when the captures are read", function()
	test.equal(p("pcall(string.find, 'abc', '(abc')"),
		"false\tunfinished capture")
	test.equal(p("pcall(string.match, 'abc', '(a')"),
		"false\tunfinished capture")
	test.equal(p("pcall(string.find, 'abc', '((a)')"),
		"false\tunfinished capture")
	test.equal(p("pcall(function() for _ in string.gmatch('abc', '(abc') do end end)"),
		"false\tunfinished capture")
	test.equal(p("pcall(string.gsub, 'abc', '(abc', function() return 'x' end)"),
		"false\tunfinished capture")
	test.equal(p("pcall(string.gsub, 'abc', '(abc', {abc = 'x'})"),
		"false\tunfinished capture")
	-- A %n replacement reads the capture, so it raises too.
	test.equal(p("pcall(string.gsub, 'abc', '(a', '%1')"),
		"false\tunfinished capture")
end)

test.it("an unfinished capture that is never read still matches like Lua", function()
	test.equal(p("string.gsub('abc', '(abc', 'x')"), "x\t1")
	test.equal(p("string.gsub('abc', '(abc', '%0')"), "abc\t1")
	test.equal(p("string.gsub('abc', '(abc', '%%')"), "%\t1")
	-- No match means the unfinished capture is never materialized.
	test.equal(p("pcall(string.find, 'abc', 'z(abc')"), "true\tnil")
end)

test.it("gsub rejects unknown replacement directives", function()
	test.equal(p("pcall(string.gsub, 'abc', '(%a+)', '[%x]')"),
		"false\tinvalid use of '%'")
	test.equal(p("pcall(string.gsub, 'abc', 'b', 'a%')"),
		"false\tinvalid use of '%'")
	-- Valid neighbours keep working.
	test.equal(p("string.gsub('abc', '(b)', '[%1]')"), "a[b]c\t1")
	test.equal(p("string.gsub('abc', 'b', '%%%0')"), "a%bc\t1")
	test.equal(p("string.gsub('abc', 'b', '%0%0')"), "abbc\t1")
	-- An empty capture appends nothing for %1.
	test.equal(p("string.gsub('ab', '()', 'X%1')"), "XaXbX\t3")
end)

test.it("gsub rejects a missing capture instead of printing nil", function()
	test.equal(p("pcall(string.gsub, 'abc', '(%a+)', '[%2]')"),
		"false\tinvalid capture index")
	test.equal(p("pcall(string.gsub, 'abc', 'b', '[%1]')"),
		"false\tinvalid capture index")
	test.equal(p("pcall(string.gsub, 'abc', '(%a+)', '%9')"),
		"false\tinvalid capture index")
end)
