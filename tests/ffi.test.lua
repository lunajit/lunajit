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
	"strlen = { {'str'}, 'u64' }," ..
	"abs = { {'i32'}, 'i32' }," ..
	"toupper = { {'i32'}, 'i32' }," ..
	"strcmp = { {'str', 'str'}, 'i32' }," ..
	"strncmp = { {'str', 'str', 'u64'}, 'i32' }," ..
	"cos = { {'f64'}, 'f64' }," ..
	"pow = { {'f64', 'f64'}, 'f64' }," ..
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
		"local strlen = require('ffi').lib('c'):bind('strlen', {'str'}, 'u64')"), "function\t5")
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
		"local getenv = require('ffi').lib('c'):bind('getenv', {'str'}, 'str')"), "string\ttrue")
end)

test.it("a null string return becomes nil", function()
	test.equal(p("getenv('LJ_DEFINITELY_NOT_SET_12345')",
		"local getenv = require('ffi').lib('c'):bind('getenv', {'str'}, 'str')"), "nil")
end)

test.it("void returns produce no values", function()
	test.equal(p("select('#', free(malloc(8)))",
		"local libc = require('ffi').lib('c') local malloc = libc:bind('malloc', {'u64'}, 'ptr') local free = libc:bind('free', {'ptr'}, 'void')"), "0")
end)

test.it("bool returns become lj booleans", function()
	test.equal(p("type(isatty(0)), isatty(0) == true or isatty(0) == false",
		"local isatty = require('ffi').lib('c'):bind('isatty', {'i32'}, 'bool')"), "boolean\ttrue")
end)

test.it("pointer returns come back as ptr cdata", function()
	test.equal(p("type(malloc(8)), malloc(8) ~= 0",
		"local malloc = require('ffi').lib('c'):bind('malloc', {'u64'}, 'ptr')"), "cdata\ttrue")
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
		local snprintf = libc:bind('snprintf', {'ptr', 'u64', 'str', 'f64'}, 'i32')
		local malloc = libc:bind('malloc', {'u64'}, 'ptr')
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

-- ============================================================================
-- cdata and ctypes
-- ============================================================================

test.it("ffi.type returns the interned ctype", function()
	test.equal(p("ffi.type('f64') == ffi.type('f64'), type(ffi.type('f64'))"), "true\tcdata")
end)

test.it("ffi.type rejects unknown names", function()
	test.equal(p("select(2, pcall(ffi.type, 'int'))"), "ffi: unknown type 'int'")
end)

test.it("calling a ctype constructs cdata", function()
	test.equal(p("type(ffi.type('f64')(1.5))"), "cdata")
end)

test.it("numeric cdata works in arithmetic via coercion", function()
	test.equal(p("ffi.type('f64')(1.5) + 1, ffi.type('i32')(40) + 2"), "2.5\t42")
end)

test.it("casts truncate like C", function()
	test.equal(p("ffi.cast('u8', 300) + 0, ffi.cast('i8', 200) + 0, ffi.cast('u16', 70000) + 0"), "44\t-56\t4464")
end)

test.it("i32 wraps around", function()
	test.equal(p("ffi.cast('i32', 4294967299) + 0"), "3")
end)

test.it("f32 rounds to single precision", function()
	test.equal(p("ffi.cast('f32', 0.1) == 0.1, ffi.cast('f64', 0.1) == 0.1"), "false\ttrue")
end)

test.it("cdata converts between numeric types", function()
	test.equal(p("ffi.cast('u8', ffi.cast('f64', 42.9)) + 0"), "42")
end)

test.it("ptr cdata from strings, numbers and nil", function()
	test.equal(p("type(ffi.cast('ptr', 'hello')), type(ffi.cast('ptr', 0)), ffi.cast('ptr', nil) ~= nil"), "cdata\tcdata\ttrue")
end)

test.it("ptr cdata supports pointer arithmetic", function()
	test.equal(p("ffi.string(p + 1, 3)", "local p = ffi.cast('ptr', 'hello')"), "ell")
end)

test.it("ffi.cast accepts an already-resolved ctype", function()
	test.equal(p("ffi.cast(ffi.type('i32'), 7) + 0"), "7")
end)

test.it("tostring shows ctype and cdata types", function()
	test.equal(p("tostring(ffi.type('f64'))"), "ctype<f64>")
	test.includes(out("print(tostring(ffi.cast('ptr', 'x')))"), "cdata<ptr>:")
end)

test.it("numeric cdata prints as its number, like a Lua number", function()
	test.equal(p("tostring(ffi.cast('u64', 42)), tostring(ffi.cast('f64', 1.5))"), "42\t1.5")
	test.equal(p("ffi.cast('i32', 7) .. ''"), "7")
end)

-- ============================================================================
-- structs
-- ============================================================================

test.it("struct from {name, type} pairs", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', 'i32' }, { 'y', 'f64' } })
		local p = P({ x = 1, y = 2.5 })
		print(ffi.sizeof(P), p.x, p.y)
	]]), "16\t1\t2.5")
end)

test.it("struct from 'name: type' strings", function()
	test.equal(out([[
		local ffi = require('ffi')
		local Q = ffi.struct({ 'a: i8', 'b: i64' })
		local q = Q()
		q.a = -5 q.b = 99
		print(ffi.sizeof(Q), q.a, q.b)
	]]), "16\t-5\t99")
end)

test.it("struct from one long string", function()
	test.equal(out([==[
		local ffi = require('ffi')
		local R = ffi.struct([[ pos: ptr, len: u32 ]])
		print(ffi.sizeof(R), ffi.sizeof(R()))
	]==]), "16\t16")
end)

test.it("fields read and write with C layout", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', 'i32' }, { 'y', 'f64' } })
		local p = P()
		p.x = 41
		p.y = p.x + 1
		print(p.x, p.y)
	]]), "41\t42")
end)

test.it("nested structs and struct assignment", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', 'i32' }, { 'y', 'f64' } })
		local S = ffi.struct({ { 'p', P }, { 'tag', 'u8' } })
		local s = S()
		s.p = P({ x = 1, y = 2 })
		s.tag = 7
		print(ffi.sizeof(S), s.p.x, s.p.y, s.tag)
	]]), "24\t1\t2\t7")
end)

test.it("ptr fields round-trip strings", function()
	test.equal(out([[
		local ffi = require('ffi')
		local R = ffi.struct({ { 'pos', 'ptr' }, { 'len', 'u64' } })
		local libc = ffi.lib('c')
		local strlen = libc:bind('strlen', {'str'}, 'u64')
		local r = R()
		r.pos = 'hello world'
		r.len = strlen(r.pos)
		print(r.len)
	]]), "11")
end)

test.it("struct constructors copy cdata of the same type", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', 'i32' } })
		local a = P({ x = 5 })
		local b = P(a)
		b.x = 9
		print(a.x, b.x)
	]]), "5\t9")
end)

test.it("struct cdata decays to its address for ptr parameters", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c')
		local memset = libc:bind('memset', {'ptr', 'i32', 'u64'}, 'ptr')
		local P = ffi.struct({ { 'x', 'i32' }, { 'y', 'i32' } })
		local p = P({ x = 1, y = 2 })
		memset(p, 0, ffi.sizeof(P))
		print(p.x, p.y)
	]]), "0\t0")
end)

test.it("unknown fields error on read and write", function()
	test.equal(p("select(2, pcall(function() return P().nope end))",
		"local P = require('ffi').struct({ { 'x', 'i32' } })"), "cdata has no such field")
	test.equal(p("select(2, pcall(function() P().nope = 1 end))",
		"local P = require('ffi').struct({ { 'x', 'i32' } })"), "cdata has no such field")
end)

test.it("ffi.sizeof works on scalars, structs and cdata", function()
	test.equal(p("ffi.sizeof(ffi.type('u16')), ffi.sizeof(ffi.cast('f64', 1))",
		"local ffi = require('ffi')"), "2\t8")
end)
