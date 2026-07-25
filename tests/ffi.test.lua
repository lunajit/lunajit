-- The ffi library (vm.c): ffi.lib() / lib:bind() and calls into libc/libm
-- through the raw SysV AMD64 trampoline.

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

local LIBC = "local ffi = require('ffi') local libc = ffi.lib('c', {" ..
	"strlen = { {'string'}, 'ulong' }," ..
	"abs = { {'int'}, 'int' }," ..
	"toupper = { {'int'}, 'int' }," ..
	"strcmp = { {'string', 'string'}, 'int' }," ..
	"strncmp = { {'string', 'string', 'ulong'}, 'int' }," ..
	"cos = { {'double'}, 'double' }," ..
	"pow = { {'double', 'double'}, 'double' }," ..
	"})"

-- ============================================================================
-- Namespace and binding
-- ============================================================================

test.it("ffi is a namespaced table, not global state", function()
	test.equal(p("type(ffi), type(ffi.lib), require('ffi') == ffi"), "table\tfunction\ttrue")
end)

test.it("ffi.lib returns a table of bound functions", function()
	test.equal(p("type(libc), type(libc.strlen), type(libc.bind)", LIBC), "table\tfunction\tfunction")
end)

test.it("lib:bind binds a single function and returns it", function()
	test.equal(p("type(strlen), strlen('hello')",
		"local strlen = require('ffi').lib('c'):bind('strlen', {'string'}, 'ulong')"), "function\t5")
end)

test.it("ffi.lib() with no name opens the process namespace", function()
	test.equal(p("type(ffi.lib())"), "table")
end)

-- ============================================================================
-- Calls
-- ============================================================================

test.it("integer arguments and returns", function()
	test.equal(p("libc.abs(-42), libc.abs(7), libc.toupper(97)", LIBC), "42\t7\t65")
end)

test.it("string arguments", function()
	test.equal(p("libc.strlen('hello'), libc.strlen('')", LIBC), "5\t0")
end)

test.it("double arguments and returns", function()
	test.equal(p("libc.cos(0), libc.pow(2, 10)", LIBC), "1\t1024")
end)

test.it("mixed string and integer arguments", function()
	test.equal(p("libc.strncmp('abc', 'abd', 2), libc.strcmp('abc', 'abd') < 0", LIBC), "0\ttrue")
end)

test.it("negative int returns keep their sign", function()
	test.equal(p("libc.strcmp('a', 'b') < 0, libc.strcmp('b', 'a') > 0", LIBC), "true\ttrue")
end)

test.it("string returns become lj strings", function()
	test.equal(p("type(getenv('PATH')), #getenv('PATH') > 0",
		"local getenv = require('ffi').lib('c'):bind('getenv', {'string'}, 'string')"), "string\ttrue")
end)

test.it("a null string return becomes nil", function()
	test.equal(p("getenv('LJ_DEFINITELY_NOT_SET_12345')",
		"local getenv = require('ffi').lib('c'):bind('getenv', {'string'}, 'string')"), "nil")
end)

test.it("void returns produce no values", function()
	test.equal(out("local puts = require('ffi').lib('c'):bind('puts', {'string'}) " ..
		"print(select('#', puts('from ffi')))"), "from ffi\n0")
end)

test.it("bool returns become lj booleans", function()
	test.equal(p("type(isatty(0)), isatty(0) == true or isatty(0) == false",
		"local isatty = require('ffi').lib('c'):bind('isatty', {'int'}, 'bool')"), "boolean\ttrue")
end)

test.it("pointer returns come back as numbers until cdata exists", function()
	test.equal(p("type(malloc(8)), malloc(8) ~= 0",
		"local malloc = require('ffi').lib('c'):bind('malloc', {'ulong'}, 'pointer')"), "number\ttrue")
end)

test.it("bound functions are reusable objects", function()
	test.equal(out(LIBC .. [[
		local fns = { libc.abs, libc.toupper }
		print(fns[1](-5), fns[2](98))
		local total = 0
		for i = 1, 100 do total += libc.abs(-i) end
		print(total)
	]]), "5\t66\n5050")
end)

test.it("bound functions can be passed around and pcall'd", function()
	test.equal(p("pcall(libc.strlen, 'abc')", LIBC), "true\t3")
end)

test.it("variadic C functions work with double args in al", function()
	-- snprintf is variadic; al must hold the number of vector registers.
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c')
		local snprintf = libc:bind('snprintf', {'pointer', 'ulong', 'string', 'double'}, 'int')
		local malloc = libc:bind('malloc', {'ulong'}, 'pointer')
		local buf = malloc(64)
		snprintf(buf, 64, '%.2f', 3.5)
		print(buf ~= 0)
	]]), "true")
end)

-- ============================================================================
-- Errors
-- ============================================================================

test.it("binding an unknown symbol errors with its name", function()
	test.equal(p("select(2, pcall(function() libc:bind('lj_no_such_symbol', {}, 'void') end))", LIBC)
		:gsub("lj_no_such_symbol", "<sym>"), "ffi: symbol '<sym>' not found")
end)

test.it("an unknown type errors at bind time, not call time", function()
	test.equal(p("select(2, pcall(function() libc:bind('strlen', {'widget'}, 'void') end))", LIBC),
		"ffi: unknown type 'widget'")
end)

test.it("opening a missing library errors", function()
	test.equal(p("select(2, pcall(function() ffi.lib('lj-no-such-library') end))",
		"local ffi = require('ffi')"), "ffi: cannot open library 'lj-no-such-library'")
end)

test.it("calling with the wrong number of arguments errors", function()
	test.equal(p("select(2, pcall(libc.strlen))", LIBC), "ffi: wrong number of arguments")
	test.equal(p("select(2, pcall(libc.strlen, 'a', 'b'))", LIBC), "ffi: wrong number of arguments")
end)

test.it("calling with a wrong-typed argument errors", function()
	test.equal(p("select(2, pcall(libc.abs, 'nope'))", LIBC), "ffi: a number argument expected")
end)
