-- The ffi library (vm.c): ffi.lib() / lib:bind() and calls into libc/libm
-- through the target's foreign-call trampoline (SysV AMD64 or AAPCS64).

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

-- The one machine-code test below writes x86-64 bytes and calls them, so it is
-- only meaningful on an x86-64 target VM.  Probe the VM (`ffi.arch`), not the
-- build host: LJ_VM may name a cross-run AArch64 binary on an x86 host.
local vmArch = (function()
	local ok, value = pcall(p, "ffi.arch", "local ffi = require('ffi')")
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local vmOs = (function()
	local ok, value = pcall(p, "ffi.os", "local ffi = require('ffi')")
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local x86It = test.skipIf(vmArch ~= "x86_64")
local wasm = vmArch == "wasm32"
local nativeOnly = test.skipIf(wasm)
local envName = wasm and "LJ_WASM_TEST" or "PATH"

local LIBC = "local ffi = require('ffi') local libc = ffi.lib('c', {" ..
	"strlen = ffi.fn({ ffi.str }, ffi.u64)," ..
	"abs = ffi.fn({ ffi.i32 }, ffi.i32)," ..
	"toupper = ffi.fn({ ffi.i32 }, ffi.i32)," ..
	"strcmp = ffi.fn({ ffi.str, ffi.str }, ffi.i32)," ..
	"strncmp = ffi.fn({ ffi.str, ffi.str, ffi.u64 }, ffi.i32)," ..
	"cos = ffi.fn({ ffi.f64 }, ffi.f64)," ..
	"pow = ffi.fn({ ffi.f64, ffi.f64 }, ffi.f64)," ..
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
		"local strlen = require('ffi').lib('c'):bind('strlen', { ffi.str }, ffi.u64)"), "function\t5")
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
	test.equal(p("type(getenv('" .. envName .. "')), #getenv('" .. envName .. "') > 0",
		"local getenv = require('ffi').lib('c'):bind('getenv', { ffi.str }, ffi.str)"), "string\ttrue")
end)

test.it("a null string return becomes nil", function()
	test.equal(p("getenv('LJ_DEFINITELY_NOT_SET_12345')",
		"local getenv = require('ffi').lib('c'):bind('getenv', { ffi.str }, ffi.str)"), "nil")
end)

test.it("void returns produce no values", function()
	test.equal(p("select('#', free(malloc(8)))",
		"local libc = require('ffi').lib('c') local malloc = libc:bind('malloc', { ffi.u64 }, ffi.ptr) local free = libc:bind('free', { ffi.ptr }, ffi.void)"), "0")
end)

test.it("bool returns become lj booleans", function()
	test.equal(p("type(isatty(0)), isatty(0) == true or isatty(0) == false",
		"local isatty = require('ffi').lib('c'):bind('isatty', { ffi.i32 }, ffi.bool)"), "boolean\ttrue")
end)

test.it("pointer returns come back as ptr cdata", function()
	-- free what we malloc: the leak sanitizer may not see leftover pointers.
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', { malloc = ffi.fn({ ffi.u64 }, ffi.ptr), free = ffi.fn({ ffi.ptr }, ffi.void) })
		local p = libc.malloc(8)
		print(type(p), p ~= 0)
		libc.free(p)
	]]), "cdata\ttrue")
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

nativeOnly("variadic C functions work with double args in al", function()
	-- snprintf is variadic; al must hold the number of vector registers.
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c')
		local snprintf = libc:bind('snprintf', { ffi.ptr, ffi.u64, ffi.str, ffi.f64 }, ffi.i32)
		local malloc = libc:bind('malloc', { ffi.u64 }, ffi.ptr)
		local free = libc:bind('free', { ffi.ptr }, ffi.void)
		local buf = malloc(64)
		snprintf(buf, 64, '%.2f', 3.5)
		print(buf ~= 0)
		free(buf)
	]]), "true")
end)

-- ============================================================================
-- Errors
-- ============================================================================

test.it("binding an unknown symbol errors with its name", function()
	local got = p("select(2, pcall(function() libc:bind('lj_no_such_symbol', {}, ffi.void) end))", LIBC)
		:gsub("lj_no_such_symbol", "<sym>")
	if wasm then
		test.truthy(got:find("is not in the wasm import registry", 1, true), got)
	else
		test.equal(got, "ffi: symbol '<sym>' not found")
	end
end)

test.it("an unknown type errors at bind time, not call time", function()
	test.equal(p("select(2, pcall(function() libc:bind('strlen', { 'u64' }, ffi.void) end))", LIBC),
		"ffi: a type must be a ctype (ffi.u64, ffi.ptr, ...)")
end)

test.it("opening a missing library errors", function()
	local got = p("select(2, pcall(function() ffi.lib('lj-no-such-library') end))",
		"local ffi = require('ffi')")
	if wasm then
		test.truthy(got:find("not available on wasm", 1, true), got)
	else
		test.equal(got, "ffi: cannot open library 'lj-no-such-library'")
	end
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

test.it("built-in types are values with identity by equality", function()
	test.equal(p("ffi.f64 == ffi.f64, ffi.f64 == ffi.f32, type(ffi.f64)"), "true\tfalse\tcdata")
end)

test.it("calling a ctype constructs cdata", function()
	test.equal(p("type(ffi.f64(1.5))"), "cdata")
end)

test.it("numeric cdata works in arithmetic via coercion", function()
	test.equal(p("ffi.f64(1.5) + 1, ffi.i32(40) + 2"), "2.5\t42")
end)

test.it("casts truncate like C", function()
	test.equal(p("ffi.cast(ffi.u8, 300) + 0, ffi.cast(ffi.i8, 200) + 0, ffi.cast(ffi.u16, 70000) + 0"), "44\t-56\t4464")
end)

test.it("i32 wraps around", function()
	test.equal(p("ffi.cast(ffi.i32, 4294967299) + 0"), "3")
end)

test.it("f32 rounds to single precision", function()
	test.equal(p("ffi.cast(ffi.f32, 0.1) == 0.1, ffi.cast(ffi.f64, 0.1) == 0.1"), "false\ttrue")
end)

test.it("cdata converts between numeric types", function()
	test.equal(p("ffi.cast(ffi.u8, ffi.cast(ffi.f64, 42.9)) + 0"), "42")
end)

test.it("ptr cdata from strings, numbers and nil", function()
	test.equal(p("type(ffi.cast(ffi.ptr, 'hello')), type(ffi.cast(ffi.ptr, 0)), ffi.cast(ffi.ptr, nil) == nil"), "cdata\tcdata\ttrue")
end)

test.it("ffi type aliases are ctypes", function()
	test.equal(p("type(ffi.u64), type(ffi.f64), type(ffi.ptr), type(ffi.void)"),
		"cdata\tcdata\tcdata\tcdata")
	test.equal(p("ffi.u32(5) + 0"), "5")
	test.equal(p("ffi.u32(4294967295) + 1"), "4294967296") -- promoted to 64-bit
end)

test.it("lib defs must be function types", function()
	test.equal(p("select(2, pcall(function() ffi.lib('c', { strlen = { { ffi.str }, ffi.u64 } }) end))"), "ffi: a def must be a function type (ffi.fn)")
end)

test.it("ffi.fn builds a function type", function()
	test.equal(p("type(ffi.fn({ ffi.u64 }, ffi.i32))"), "cdata")
	-- default return is void
	test.equal(p("type(ffi.fn({}))"), "cdata")
end)

test.it("ffi.fn types bind symbols in lib defs", function()
	test.equal(p("C.strlen('hello')",
		"local C = ffi.lib('c', { strlen = ffi.fn({ ffi.str }, ffi.u64) })"), "5")
end)

test.it("ffi.ptr() is the generic ptr type, ffi.ptr(ty) refines", function()
	test.equal(p("ffi.ptr() == ffi.ptr"), "true")
	test.equal(p("type(ffi.ptr(ffi.u8)), ffi.sizeof(ffi.ptr(ffi.u8))"),
		"cdata\t" .. (wasm and 4 or 8))
	test.equal(p("type(ffi.ptr(ffi.f64))"), "cdata")
end)

test.it("refined pointers index elements like C", function()
	test.equal(p("p[0], p[1], p[2]", "local p = ffi.cast(ffi.ptr(ffi.u8), 'hello')"), "104\t101\t108")
	test.equal(p("type(p[0])", "local p = ffi.cast(ffi.ptr(ffi.u8), 'hello')"), "number")
end)

test.it("refined pointer writes store through the pointer", function()
	test.equal(p("s.x, s.y", table.concat({
		"local S = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })",
		"local s = S()",
		"local p = ffi.cast(ffi.ptr(ffi.i32), s)",
		"p[0] = 11",
		"p[1] = 22",
	}, " ")), "11\t22")
end)

test.it("refined pointer arithmetic indexes", function()
	test.equal(p("p[1], (p + 1)[0]", "local p = ffi.cast(ffi.ptr(ffi.u8), 'hello')"), "101\t101")
end)

test.it("ffi.array allocates zeroed bounds-checked memory", function()
	test.equal(p("a[0], a[15], #a", "local a = ffi.array(ffi.u8, 16)()"), "0\t0\t16")
	test.equal(p("select(2, pcall(function() return a[16] end))", "local a = ffi.array(ffi.u8, 16)()"),
		"ffi: array index out of bounds")
	test.equal(p("select(2, pcall(function() a[-1] = 1 end))", "local a = ffi.array(ffi.u8, 16)()"),
		"ffi: array index out of bounds")
end)

test.it("ffi.array reads and writes through the bounds check", function()
	test.equal(p("a[0] + a[1] + a[2] + a[3]", table.concat({
		"local a = ffi.array(ffi.u32, 4)()",
		"a[0], a[1], a[2], a[3] = 10, 20, 30, 40",
	}, " ")), "100")
end)

test.it("ffi.array initializes elements from a table", function()
	test.equal(p("a[0] + a[1] + a[2] + a[3]", "local a = ffi.array(ffi.i32, 4)({ 1, 2, 3 })"), "6")
end)

test.it("ffi.array called with a pointer views that memory", function()
	test.equal(p("a[0], a[4]", table.concat({
		"local bytes = ffi.array(ffi.u8, 8)()",
		"bytes[0], bytes[4] = 7, 9",
		"local a = ffi.array(ffi.u8, 8)(rawget(bytes, '_ptr'))",
	}, " ")), "7\t9")
end)

x86It("a function type called with a code pointer calls machine code", function()
	-- int64_t f(int64_t x) { return x + 1 }, in the target's x86-64 ABI: SysV
	-- passes x in rdi (mov rax, rdi = 48 89 f8), Win64 in rcx (mov rax, rcx =
	-- 48 89 c8); both continue with inc rax; ret.  The allocator is the
	-- target's too: POSIX mmap/mprotect, or VirtualAlloc with
	-- PAGE_EXECUTE_READWRITE on Windows (x86 has a coherent I-cache, so no
	-- flush is needed).  ffi.copy writes the bytes either way.
	local codes = {
		unix    = "'\\72\\137\\248\\72\\255\\192\\195'",
		windows = "'\\72\\137\\200\\72\\255\\192\\195'",
	}
	local code = vmOs == "windows" and codes.windows or codes.unix
	local prelude
	if vmOs == "windows" then
		prelude = table.concat({
			"local K = ffi.lib('kernel32', { VirtualAlloc = ffi.fn({ ffi.ptr, ffi.u64, ffi.i32, ffi.i32 }, ffi.ptr) })",
			"local code = " .. code,
			"local p = K.VirtualAlloc(nil, 4096, 0x3000, 0x40)",
			"ffi.copy(p, code, #code)",
			"local f = ffi.fn({ ffi.i64 }, ffi.i64)(p)",
		}, " ")
	else
		prelude = table.concat({
			"local C = ffi.lib('c', { mmap = ffi.fn({ ffi.ptr, ffi.u64, ffi.i32, ffi.i32, ffi.i32, ffi.i64 }, ffi.ptr),",
			"mprotect = ffi.fn({ ffi.ptr, ffi.u64, ffi.i32 }, ffi.i32),",
			"memcpy = ffi.fn({ ffi.ptr, ffi.str, ffi.u64 }, ffi.ptr) })",
			"local code = " .. code,
			"local p = C.mmap(nil, 4096, 3, 0x22, -1, 0)",
			"C.memcpy(p, code, #code)",
			"C.mprotect(p, 4096, 5)",
			"local f = ffi.fn({ ffi.i64 }, ffi.i64)(p)",
		}, " ")
	end
	test.equal(p("f(41)", prelude), "42")
end)

test.it("ptr cdata supports pointer arithmetic", function()
	test.equal(p("ffi.string(p + 1, 3)", "local p = ffi.cast(ffi.ptr, 'hello')"), "ell")
end)

test.it("ptr cdata subtraction shifts back exactly", function()
	-- p + 2 - 1 must be p + 1 (the subtraction used to be an addition).
	test.equal(p("ffi.string(p + 2 - 1, 2)", "local p = ffi.cast(ffi.ptr, 'hello')"), "el")
	test.equal(p("ffi.string((p + 5) - 3, 2)", "local p = ffi.cast(ffi.ptr, 'hello')"), "ll")
end)

test.it("ffi.cast accepts an already-resolved ctype", function()
	test.equal(p("ffi.cast(ffi.i32, 7) + 0"), "7")
end)

test.it("tostring shows ctype and cdata types", function()
	test.equal(p("tostring(ffi.f64)"), "ctype<f64>")
	test.includes(out("print(tostring(ffi.cast(ffi.ptr, 'x')))"), "cdata<ptr>:")
end)

test.it("numeric cdata prints as its number, like a Lua number", function()
	test.equal(p("tostring(ffi.cast(ffi.u64, 42)), tostring(ffi.cast(ffi.f64, 1.5))"), "42\t1.5")
	test.equal(p("ffi.cast(ffi.i32, 7) .. ''"), "7")
end)

-- ============================================================================
-- structs
-- ============================================================================

test.it("struct from {name, type} pairs", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.f64 } })
		local p = P({ x = 1, y = 2.5 })
		print(ffi.sizeof(P), p.x, p.y)
	]]), "16\t1\t2.5")
end)

test.it("struct field layout follows C rules", function()
	test.equal(out([[
		local ffi = require('ffi')
		local Q = ffi.struct({ { 'a', ffi.i8 }, { 'b', ffi.i64 } })
		local q = Q()
		q.a = -5 q.b = 99
		print(ffi.sizeof(Q), q.a, q.b)
	]]), "16\t-5\t99")
end)

test.it("struct fields must be ctype values", function()
	test.equal(p("select(2, pcall(ffi.struct, { { 'x', 'i32' } }))"),
		"ffi: a type must be a ctype (ffi.u64, ffi.ptr, ...)")
end)

test.it("fields read and write with C layout", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.f64 } })
		local p = P()
		p.x = 41
		p.y = p.x + 1
		print(p.x, p.y)
	]]), "41\t42")
end)

test.it("nested structs and struct assignment", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.f64 } })
		local S = ffi.struct({ { 'p', P }, { 'tag', ffi.u8 } })
		local s = S()
		s.p = P({ x = 1, y = 2 })
		s.tag = 7
		print(ffi.sizeof(S), s.p.x, s.p.y, s.tag)
	]]), "24\t1\t2\t7")
end)

test.it("ptr fields round-trip strings", function()
	test.equal(out([[
		local ffi = require('ffi')
		local R = ffi.struct({ { 'pos', ffi.ptr }, { 'len', ffi.u64 } })
		local libc = ffi.lib('c')
		local strlen = libc:bind('strlen', { ffi.str }, ffi.u64)
		local r = R()
		r.pos = 'hello world'
		r.len = strlen(r.pos)
		print(r.len)
	]]), "11")
end)

test.it("struct constructors copy cdata of the same type", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 } })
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
		local memset = libc:bind('memset', { ffi.ptr, ffi.i32, ffi.u64 }, ffi.ptr)
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local p = P({ x = 1, y = 2 })
		memset(p, 0, ffi.sizeof(P))
		print(p.x, p.y)
	]]), "0\t0")
end)

test.it("unknown fields error on read and write", function()
	test.equal(p("select(2, pcall(function() return P().nope end))",
		"local P = require('ffi').struct({ { 'x', ffi.i32 } })"), "cdata has no such field")
	test.equal(p("select(2, pcall(function() P().nope = 1 end))",
		"local P = require('ffi').struct({ { 'x', ffi.i32 } })"), "cdata has no such field")
end)

test.it("ffi.sizeof works on scalars, structs and cdata", function()
	test.equal(p("ffi.sizeof(ffi.u16), ffi.sizeof(ffi.cast(ffi.f64, 1))",
		"local ffi = require('ffi')"), "2\t8")
end)

-- ============================================================================
-- ffi.copy / ffi.fill
-- ============================================================================

test.it("ffi.copy writes bytes through a pointer", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', { malloc = ffi.fn({ ffi.u64 }, ffi.ptr), free = ffi.fn({ ffi.ptr }, ffi.void) })
		local p = libc.malloc(16)
		ffi.copy(p, 'hello', 6)
		print(ffi.string(p))
		libc.free(p)
	]]), "hello")
end)

test.it("ffi.copy copies between pointers and returns the destination", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', { malloc = ffi.fn({ ffi.u64 }, ffi.ptr), free = ffi.fn({ ffi.ptr }, ffi.void) })
		local a, b = libc.malloc(8), libc.malloc(8)
		ffi.copy(a, 'abcdefgh', 8)
		local dst = ffi.copy(b, a, 8)
		print(ffi.string(b, 8), dst == b)
		libc.free(a) libc.free(b)
	]]), "abcdefgh\ttrue")
end)

test.it("ffi.fill sets bytes, zero by default", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', { malloc = ffi.fn({ ffi.u64 }, ffi.ptr), free = ffi.fn({ ffi.ptr }, ffi.void) })
		local p = libc.malloc(8)
		ffi.fill(p, 4, 65)
		print(ffi.string(p, 4))
		ffi.fill(p, 4)
		print(ffi.string(p, 4):byte(1, 4))
		libc.free(p)
	]]), "AAAA\n0\t0\t0\t0")
end)

test.it("ffi.copy and ffi.fill reject null pointers", function()
	test.equal(p("select(2, pcall(ffi.copy, nil, 'x', 1))", "local ffi = require('ffi')"),
		"ffi.copy cannot use a null pointer")
	test.equal(p("select(2, pcall(ffi.fill, nil, 1))", "local ffi = require('ffi')"),
		"ffi.fill cannot use a null pointer")
end)

-- ============================================================================
-- ffi.gc with Lua finalizers
-- ============================================================================

test.it("a Lua function finalizer runs when the cdata dies", function()
	-- The drain happens at the latest at process exit; the output must not
	-- be lost and the VM must not crash.
	test.includes(out([[
		local ffi = require('ffi')
		local cd = ffi.struct({ { 'x', ffi.i64 } })()
		ffi.gc(cd, function() print('fin ran') end)
		print('done')
	]]), "done")
	test.includes(out([[
		local ffi = require('ffi')
		local cd = ffi.struct({ { 'x', ffi.i64 } })()
		ffi.gc(cd, function() print('fin ran') end)
	]]), "fin ran")
end)

test.it("a foreign finalizer survives allocation during its callback", function()
	-- The finalizer itself is only reachable from the queue while it runs.
	-- malloc forces a collection, which used to free libc.free before ffiCall
	-- reached it and turn ffi.array construction into a UAF.
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', {
			malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
			free = ffi.fn({ ffi.ptr }, ffi.void),
		})
		local dead = ffi.gc(libc.malloc(1), libc.free)
		for i = 1, 200000 do ffi.u8(i) end
		local a = ffi.array(ffi.u8, 16)()
		print(a[0], a[15], #a)
	]]), "0\t0\t16")
end)

-- ============================================================================
-- ffi.jitbind
-- ============================================================================

nativeOnly("ffi.jitbind validates its arguments", function()
	test.equal(p("select(2, pcall(ffi.jitbind, {}, load('return 1')))", "local ffi = require('ffi')"),
		"ffi.jitbind expects a struct cdata")
	test.equal(p("select(2, pcall(ffi.jitbind, cd, 42))",
		"local ffi = require('ffi') local cd = ffi.struct({ { 'x', ffi.i32 } })()"),
		"ffi.jitbind expects the jit function struct (code, fallback, consts, calls, bails)")
	test.equal(p("select(2, pcall(ffi.jitbind, cd, 42))",
		[==[local ffi = require('ffi') local J = ffi.struct({ { 'a', ffi.ptr }, { 'b', ffi.ptr }, { 'c', ffi.ptr }, { 'd', ffi.i64 }, { 'e', ffi.i64 } }) local cd = J()]==]),
		"ffi.jitbind expects a closure as the fallback")
end)

-- ============================================================================
-- ffi.addr
-- ============================================================================

test.it("ffi.addr returns the address of an object as a pointer cdata", function()
	test.equal(p("type(ffi.addr({})), type(ffi.addr(print)), ffi.addr(t) == ffi.addr(t)",
		"local t = {}"), "cdata\tcdata\ttrue")
	test.equal(p("select(2, pcall(ffi.addr, 5))"), "ffi.addr expects an object")
end)

-- ============================================================================
-- Record literals (NEWREC)
--
-- `X { a = 1 }` builds the record in place: a struct ctype is filled by the
-- opcode itself, so the table the call used to build never exists.  Anything
-- else still receives that table, which is what keeps the optimisation
-- invisible from Lua.
-- ============================================================================

test.it("a struct constructor takes a record literal", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.f64 } })
		local p = P { x = 7, y = 2.5 }
		print(type(p), p.x, p.y)
	]]), "cdata\t7\t2.5")
end)

test.it("a record literal needs no parentheses", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 } })
		print(P{ x = 3 }.x)
	]]), "3")
end)

test.it("a record literal reaches a callee that is not a ctype as a table", function()
	test.equal(out([[
		local function want(t) return type(t), t.x + t.y end
		print(want { x = 4, y = 5 })
		local proxy = setmetatable({}, { __call = function(_, t) return t.x * 2 end })
		print(proxy { x = 21 })
	]]), "table\t9\n42")
end)

test.it("a record literal keeps field evaluation order and duplicate fields", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local log = {}
		local function e(v) log[#log + 1] = v return v end
		local p = P { x = e(1), y = e(2) }
		local q = P { x = e(3), x = e(4) }
		print(p.x, p.y, q.x, table.concat(log, ","))
	]]), "1\t2\t4\t1,2,3,4")
end)

test.it("an unknown field in a record literal is rejected like a table initializer", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 } })
		print(pcall(function() return P { nope = 1 } end))
		print(pcall(function() return P({ nope = 1 }) end))
	]]), "false\tffi: unknown struct field in constructor\nfalse\tffi: unknown struct field in constructor")
end)

test.it("a record literal still copies from a cdata", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local a = P { x = 1, y = 2 }
		local b = P(a)
		print(a.x, b.x, a == b)
	]]), "1\t1\tfalse")
end)


-- ============================================================================
-- wasm-specific surface
-- ============================================================================

test.it("wasm exposes its target identity and 32-bit pointers", function()
	if not wasm then return end
	test.equal(p("ffi.arch, ffi.os, ffi.sizeof(ffi.ptr), ffi.sizeof(ffi.ptr(ffi.u8))"),
		"wasm32\twasi\t4\t4")
end)

test.it("wasm's static registry rejects an unknown namespace and a mismatched signature", function()
	if not wasm then return end
	test.equal(p("select(2, pcall(function() ffi.lib('dl') end))",
		"local ffi = require('ffi')"):find("not available on wasm", 1, true) ~= nil, true)
	test.equal(p("select(2, pcall(function() ffi.lib('c'):bind('strlen', { ffi.i32 }, ffi.u64) end))",
		"local ffi = require('ffi')"):find("declared with a different signature", 1, true) ~= nil, true)
end)

test.it("wasm's eager libc allowlist actually calls", function()
	if not wasm then return end
	test.equal(out([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", {
			strlen = ffi.fn({ ffi.str }, ffi.u64),
			memcpy = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.ptr),
			malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
			free = ffi.fn({ ffi.ptr }, ffi.void),
			cos = ffi.fn({ ffi.f64 }, ffi.f64),
			pow = ffi.fn({ ffi.f64, ffi.f64 }, ffi.f64),
			memmem = ffi.fn({ ffi.ptr, ffi.u64, ffi.ptr, ffi.u64 }, ffi.ptr),
		})
		local p = libc.malloc(32)
		libc.memcpy(p, "abcdef", 7)
		print(libc.strlen(p), libc.cos(0), libc.pow(2, 10),
			ffi.string(libc.memmem(p, 6, "cd", 2), 2))
		libc.free(p)
	]]), "6\t1\t1024\tcd")
end)
