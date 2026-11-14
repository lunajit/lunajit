-- The LuaJIT-shaped FFI front-end, require("ffi.luajit"): cdef/new/typeof/
-- cast/sizeof/alignof/offsetof/istype/load/C, VLA construction, and the native
-- API underneath.  require("ffi") is the native table unless the VM runs with
-- LJ_COMPAT=luajit; tests/ffi_switch.test.lua covers that switch.
--
-- Every case runs a chunk on the VM.  The declarations below are per-run; each
-- snippet is a fresh VM process, so BASE carries the shared cdefs.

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

local it = test.it

local BASE = [=[
local ffi = require('ffi')
local compat = require('ffi.luajit')
compat.cdef[[
	typedef struct { int x; double y; } api_p;
	typedef union { int i; double d; } api_u;
	typedef struct { api_p p; } api_outer;
	typedef int api_i4[4];
	typedef int api_fn(int);
	int abs(int);
]]
]=]

-- ============================================================================
-- Aliases and the runtime marker
-- ============================================================================

it("require(\"ffi.luajit\") exposes the whole LuaJIT surface", function()
	test.equal(out(BASE .. [[
		print(type(compat.cdef), type(compat.new), type(compat.typeof), type(compat.cast),
			type(compat.load), type(compat.C))
		print(type(compat.sizeof), type(compat.alignof), type(compat.offsetof),
			type(compat.istype))
		print(type(compat.lib), type(compat.fn), type(compat.struct), type(compat.union),
			type(compat.array))
		-- Without LJ_COMPAT, require("ffi") is the native table: no cdef.
		print(require('ffi').cdef)
	]]), "function\tfunction\tfunction\tfunction\tfunction\ttable\n"
		.. "function\tfunction\tfunction\tfunction\n"
		.. "function\tfunction\tfunction\tfunction\tfunction\n"
		.. "nil")
end)

it("the lj marker, not ffi.cdef, identifies the lj runtime", function()
	-- LuaJIT has ffi.cdef too, so the capability cannot be the marker; the
	-- host toolchain (LuaJIT) has no lj global.
	local ok, hostFfi = pcall(require, "ffi")
	if ok then test.equal(type(hostFfi.cdef), "function") end
	test.equal(rawget(_G, "lj"), nil)
	test.equal(out(BASE .. [[
		print(type(lj), lj.version, lj.ffi)
	]]), "table\t0.1.0\ttrue")
end)

-- ============================================================================
-- typeof: strings, ctypes, cdata, references and bound functions
-- ============================================================================

it("typeof accepts every FFI value shape and returns canonical ctypes", function()
	test.equal(out(BASE .. [[
		local P = compat.typeof('api_p')
		print(type(P), tostring(P):sub(1, 6))
		print(compat.typeof(P) == P)
		print(compat.typeof('unsigned int') == ffi.u32,
			compat.typeof('size_t') == ffi.u64)

		local p = compat.new('api_p', { x = 3, y = 2.5 })
		print(p.x, p.y, compat.typeof(p) == P)

		-- A cdata is a type template too (its type drives the construction).
		local zero = compat.new(p)
		print(zero.x, compat.typeof(zero) == P)

		local outer = compat.new('api_outer')
		print(compat.typeof(outer.p) == P)

		local a = compat.new('api_i4', { 1, 2, 3, 4 })
		print(compat.typeof(a) == compat.typeof('api_i4'))

		local u = compat.new('api_u', { d = 2.5 })
		print(u.d, compat.typeof(u) == compat.typeof('api_u'))

		local pr = compat.cast('api_p *', p)
		print(compat.typeof(pr) == compat.typeof('api_p *'),
			compat.typeof(pr[0]) == P)

		local f = compat.C.abs
		local ft = compat.typeof(f)
		print(type(f), type(ft), compat.sizeof(ft) == nil)

		local u8p = ffi.ptr(ffi.u8)
		print(compat.typeof(u8p) == u8p)
	]]), "cdata\tctype<\ntrue\ntrue\ttrue\n3\t2.5\ttrue\n0\ttrue\ntrue\ntrue\n"
		.. "2.5\ttrue\ntrue\ttrue\nfunction\tcdata\ttrue\ntrue")
end)

-- ============================================================================
-- cast: strings and low-level refined pointer ctypes
-- ============================================================================

it("cast keeps a low-level refined pointer's base and indexes through", function()
	test.equal(out(BASE .. [[
		local low = compat.new('uint8_t[4]', { 10, 20, 30, 40 })
		local u8p = ffi.ptr(ffi.u8)
		local p = compat.cast(u8p, low)
		print(p[0], p[1], p[2], p[3])
		p[1] = 99
		print(low[1], compat.typeof(p) == u8p)

		local q = compat.cast('uint8_t *', low)
		print(q[0], q[3], compat.istype('uint8_t *', q))

		print(compat.cast('uint8_t', 258), compat.cast('int', 3.9))

		local pc = compat.cast('api_p *', compat.new('api_p', { x = 5 }))
		print(pc.x, compat.typeof(pc) == compat.typeof('api_p *'))
	]]), "10\t20\t30\t40\n99\ttrue\n10\t40\ttrue\n2\t3\n5\ttrue")
end)

-- ============================================================================
-- new: fixed arrays, unions and the VLA special case
-- ============================================================================

it("new supports fixed arrays, unions and compat.new('T[?]', n)", function()
	test.equal(out(BASE .. [[
		local n = 5
		local v = compat.new('uint8_t[?]', n)
		-- The count is part of the type, not a runtime field on the cdata.
		local vt = compat.typeof(v)
		print(compat.sizeof(v), vt == ffi.array(ffi.u8, 5), compat.sizeof(vt))
		v[0] = 7
		v[n - 1] = 9
		print(v[0], v[4])

		local w = compat.new('uint8_t[?]', 4, 'abc')
		print(ffi.string(w), compat.sizeof(w))

		local ok, err = pcall(compat.new, 'uint8_t[?]')
		print(ok, tostring(err):find('length', 1, true) ~= nil)
		local ok2, err2 = pcall(compat.new, 'uint8_t[?]', -1)
		print(ok2, tostring(err2):find('length', 1, true) ~= nil)

		local a = compat.new('api_i4', { 10, 20, 30, 40 })
		local u = compat.new('api_u', { d = 2.5 })
		print(a[0], a[3], u.d, compat.sizeof(a), compat.sizeof(u))
	]]), "5\ttrue\t5\n7\t9\nabc\t4\nfalse\ttrue\nfalse\ttrue\n"
		.. "10\t40\t2.5\t16\t8")
end)

-- ============================================================================
-- sizeof / alignof / offsetof / istype
-- ============================================================================

it("sizeof, alignof, offsetof and istype read the VM ctype", function()
	test.equal(out(BASE .. [[
		print(compat.sizeof('int'), compat.sizeof(ffi.i32), compat.sizeof(compat.new('int')))
		print(compat.sizeof('void'), compat.sizeof('api_fn'))
		print(compat.alignof('int'), compat.alignof('api_i4'), compat.alignof('api_p'))
		print(compat.offsetof('api_p', 'y'), compat.offsetof(compat.typeof('api_p'), 'x'))
		local ok, err = pcall(compat.offsetof, 'api_p', 'nope')
		print(ok, tostring(err):find('has no field', 1, true) ~= nil)

		local p = compat.new('api_p')
		local u = compat.new('api_u')
		print(compat.istype('api_p', p), compat.istype('api_p', u),
			compat.istype('int', 1))
		local q = compat.cast('api_p *', p)
		print(compat.istype('api_p *', q), compat.istype('api_u *', q))
		print(compat.istype(p, p),
			compat.istype(ffi.ptr(ffi.u8), compat.cast(ffi.ptr(ffi.u8), 0)))
	]]), "4\t4\t4\nnil\tnil\n4\t4\t8\n8\t0\nfalse\ttrue\ntrue\tfalse\tfalse\n"
		.. "true\tfalse\ntrue\ttrue")
end)

-- ============================================================================
-- The serialize path: a cdef'd union with an ffi.new instance
-- ============================================================================

it("a cdef'd union written through ffi.new matches the wire encoder", function()
	test.equal(out([[
		local ffi = require('ffi')
		local compat = require('ffi.luajit')
		-- The same declaration src/compiler/serialize.lua uses for writeF64.
		compat.cdef('typedef union { double d; uint8_t b[8]; } api_dbl_u;')
		local packed = compat.new('api_dbl_u')
		packed.d = 1.5
		local b = ffi.string(packed.b, 8)
		local bytes = {}
		for i = 1, 8 do bytes[i] = string.byte(b, i) end
		print(#b, compat.sizeof('api_dbl_u'), compat.offsetof('api_dbl_u', 'b'))
		print(table.concat(bytes, ','))
	]]), "8\t8\t0\n0,0,0,0,0,0,248,63")
end)
