-- string.format after the S6 linearization: padding is built in one run instead
-- of per character, hex digits fill a reversed buffer, and literal runs between
-- directives are copied in one piece.  These tests pin the observable output,
-- including the odd cases the rewrite must not "fix": zero padding is prepended
-- to the sign, and a non-zero fraction that floors to zero renders as an empty
-- hex string.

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
-- Widths and alignment
-- ============================================================================

test.it("format pads and aligns on both sides", function()
	test.equal(p("string.format('[%5s][%-5s][%8s]', 'ab', 'ab', 'right')"),
		"[   ab][ab   ][   right]")
end)

test.it("format ignores a width shorter than the text", function()
	test.equal(p("string.format('[%2s][%1d][%3s]', 'abc', 12345, '')"),
		"[abc][12345][   ]")
end)

test.it("format left alignment beats the zero flag", function()
	test.equal(p("string.format('[%-05d][%-05s]', 42, 'x')"), "[42   ][x    ]")
end)

test.it("format pads a string precision result", function()
	test.equal(p("string.format('[%6.3s][%-6.3s]', 'abcdef', 'abcdef')"),
		"[   abc][abc   ]")
end)

-- ============================================================================
-- Zero padding
-- ============================================================================

test.it("format zero-pads numbers to the requested width", function()
	test.equal(p("string.format('%05d %08x %07i', 42, 255, 7)"),
		"00042 000000ff 0000007")
end)

test.it("format prepends zero padding to the sign", function()
	-- Baseline behavior: the sign is part of the text, so zeros go before it.
	test.equal(p("string.format('[%05d][%06d][%05.2f]', -42, -7, 3.14159)"),
		"[00-42][0000-7][03.14]")
end)

test.it("format zero-pads long widths", function()
	test.equal(p("#string.format('%0100000d', 7)"), "100000")
	test.equal(p("string.format('%0300d', 1) == string.rep('0', 299) .. '1'"), "true")
end)

-- ============================================================================
-- Hexadecimal
-- ============================================================================

test.it("format prints lower and upper case hex", function()
	test.equal(p("string.format('%x %X %x %X', 255, 255, 3735928559, 3735928559)"),
		"ff FF deadbeef DEADBEEF")
end)

test.it("format keeps the old hex corner cases", function()
	-- 0 has a dedicated branch; fractions below 1 and negatives floor to nothing.
	test.equal(p("string.format('[%x][%X][%x][%x][%x]', 0, 0, 0.5, -1, -0.5)"),
		"[0][0][][][]")
end)

test.it("format hex uses every nibble of a wide value", function()
	test.equal(p("string.format('%x', 2^32 - 1)"), "ffffffff")
	test.equal(p("string.format('%X', 2^40)"), "10000000000")
end)

-- ============================================================================
-- Integers and fixed-point numbers
-- ============================================================================

test.it("format truncates integers by flooring", function()
	test.equal(p("string.format('%d %d %i %d', 3.9, -3.9, -0.5, 0)"),
		"3 -4 -1 0")
end)

test.it("format rounds fixed-point values and fills the fraction", function()
	test.equal(p("string.format('%.0f %.0f %.2f %.3f', 2.6, -2.6, 3.14159, 1/3)"),
		"3 -3 3.14 0.333")
	test.equal(p("string.format('%.3f %.1f', 2, 5)"), "2.000 5.0")
end)

test.it("format falls back to tostring for g and e", function()
	test.equal(p("string.format('%g %e', 2.5, 2.5)"), "2.5 2.5")
end)

-- ============================================================================
-- Strings, characters and quoting
-- ============================================================================

test.it("format converts non-strings with tostring", function()
	test.equal(p("string.format('%s %s %s %s', nil, true, 12, 'x')"),
		"nil true 12 x")
end)

test.it("format honours string precision including zero", function()
	test.equal(p("string.format('[%.3s][%.0s][%4.2s]', 'abcdef', 'abc', 'abcdef')"),
		"[abc][][  ab]")
end)

test.it("format quotes strings", function()
	test.equal(p([[string.format('%q', 'a"b\\c')]]), '"a\\"b\\\\c"')
	test.equal(p("string.format('%q %q', 'plain', nil)"), '"plain" "nil"')
end)

test.it("format prints characters", function()
	test.equal(p("string.format('[%c][%c][%3c]', 65, 97, 66)"), "[A][a][  B]")
end)

-- ============================================================================
-- Literal runs
-- ============================================================================

test.it("format copies long literal runs unchanged", function()
	test.equal(p("string.format(string.rep('x', 5000) .. '%d' .. string.rep('y', 5000), 42)"
		.. " == string.rep('x', 5000) .. '42' .. string.rep('y', 5000)"), "true")
	test.equal(p("string.format(string.rep('ab', 4000)) == string.rep('ab', 4000)"), "true")
end)

test.it("format handles runs around escaped percents", function()
	test.equal(p("string.format('a%%b%%c')"), "a%b%c")
	test.equal(p("string.format(string.rep('L', 100) .. '%%' .. string.rep('R', 100) .. '%%')"
		.. " == string.rep('L', 100) .. '%' .. string.rep('R', 100) .. '%'"), "true")
end)

test.it("format handles empty and directive-free formats", function()
	test.equal(p("'[' .. string.format('') .. ']'"), "[]")
	test.equal(p("string.format('plain text with no directives')"),
		"plain text with no directives")
end)

test.it("format keeps argument order across literal runs", function()
	test.equal(p("string.format('%s' .. string.rep(' ', 100) .. '%s' .. string.rep('.', 100) .. '%s', 'a', 'b', 'c')"
		.. " == 'a' .. string.rep(' ', 100) .. 'b' .. string.rep('.', 100) .. 'c'"), "true")
end)

-- ============================================================================
-- Odd directives and errors
-- ============================================================================

test.it("format rejects unknown directives", function()
	test.equal(p("pcall(string.format, '%z')"), "false\tinvalid format option 'z'")
	test.equal(p("pcall(string.format, 'abc%')"), "false\tinvalid format option ''")
end)

test.it("format rejects a trailing percent after a long literal run", function()
	test.equal(p("pcall(string.format, string.rep('x', 5000) .. '%')"),
		"false\tinvalid format option ''")
end)

test.it("format keeps missing-argument behavior", function()
	test.equal(p("pcall(string.format, '%d')"),
		"false\tffi: a number argument expected")
	test.equal(p("string.format('%s')"), "nil")
end)

test.it("format accepts repeated flags", function()
	test.equal(p("string.format('%--5s', 'x')"), "x    ")
	test.equal(p("string.format('%005d', 7)"), "00007")
end)
