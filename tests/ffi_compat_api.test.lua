-- The LuaJIT-shaped FFI API exposed by the compat front-end (LJ_FFI_COMPAT=1):
-- the aliases on `ffi`, native type introspection for low-level values, VLA
-- construction, and the LuaJIT call shapes internal modules now rely on.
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

-- The front-end is optional (LJ_FFI_COMPAT=0): skip this whole file rather
-- than failing its cases on a build that deliberately omits it.
local okCompat, compatFlag = pcall(out, "local ffi = require('ffi') print(ffi._compat_enabled)")
local compatEnabled = okCompat and compatFlag == "true"
local it = test.skipIf(not compatEnabled)

local BASE = [=[
local ffi = require('ffi')
ffi.cdef[[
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

it("ffi exposes the LuaJIT names, backed by the same compat functions", function()
	test.equal(out(BASE .. [[
		print(type(ffi.cdef), type(ffi.new), type(ffi.typeof), type(ffi.cast),
			type(ffi.load), type(ffi.C))
		print(type(ffi.sizeof), type(ffi.alignof), type(ffi.offsetof),
			type(ffi.istype))
		print(ffi.cdef == ffi.compat.cdef, ffi.new == ffi.compat.new,
			ffi.typeof == ffi.compat.typeof, ffi.cast == ffi.compat.cast,
			ffi.sizeof == ffi.compat.sizeof, ffi.alignof == ffi.compat.alignof,
			ffi.offsetof == ffi.compat.offsetof, ffi.istype == ffi.compat.istype,
			ffi.load == ffi.compat.load, ffi.C == ffi.compat.C)
		print(type(ffi.lib), type(ffi.fn), type(ffi.struct), type(ffi.union),
			type(ffi.arraytype))
		print(ffi._compat_enabled)
	]]), "function\tfunction\tfunction\tfunction\tfunction\ttable\n"
		.. "function\tfunction\tfunction\tfunction\n"
		.. "true\ttrue\ttrue\ttrue\ttrue\ttrue\ttrue\ttrue\ttrue\ttrue\n"
		.. "function\tfunction\tfunction\tfunction\tfunction\n"
		.. "true")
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
		local P = ffi.typeof('api_p')
		print(type(P), tostring(P):sub(1, 6))
		print(ffi.typeof(P) == P)
		print(ffi.typeof('unsigned int') == ffi.u32,
			ffi.typeof('size_t') == ffi.u64)

		local p = ffi.new('api_p', { x = 3, y = 2.5 })
		print(p.x, p.y, ffi.typeof(p) == P)

		-- A cdata is a type template too (its type drives the construction).
		local zero = ffi.new(p)
		print(zero.x, ffi.typeof(zero) == P)

		local outer = ffi.new('api_outer')
		print(ffi.typeof(outer.p) == P)

		local a = ffi.new('api_i4', { 1, 2, 3, 4 })
		print(ffi.typeof(a) == ffi.typeof('api_i4'))

		local u = ffi.new('api_u', { d = 2.5 })
		print(u.d, ffi.typeof(u) == ffi.typeof('api_u'))

		local pr = ffi.cast('api_p *', p)
		print(ffi.typeof(pr) == ffi.typeof('api_p *'),
			ffi.typeof(pr[0]) == P)

		local f = ffi.C.abs
		local ft = ffi.typeof(f)
		local fi = ffi._ctypeinfo(ft)
		print(type(f), type(ft), fi.kind, fi.nfields,
			fi.size == ffi.sizeof(ffi.ptr))

		local u8p = ffi.ptr(ffi.u8)
		print(ffi.typeof(u8p) == u8p)
	]]), "cdata\tctype<\ntrue\ntrue\ttrue\n3\t2.5\ttrue\n0\ttrue\ntrue\ntrue\n"
		.. "2.5\ttrue\ntrue\ttrue\nfunction\tcdata\t13\t1\ttrue\ntrue")
end)

-- ============================================================================
-- cast: strings and low-level refined pointer ctypes
-- ============================================================================

it("cast keeps a low-level refined pointer's base and indexes through", function()
	test.equal(out(BASE .. [[
		local low = ffi.new('uint8_t[4]', { 10, 20, 30, 40 })
		local u8p = ffi.ptr(ffi.u8)
		local p = ffi.cast(u8p, low)
		print(p[0], p[1], p[2], p[3])
		p[1] = 99
		print(low[1], ffi.typeof(p) == u8p)

		local q = ffi.cast('uint8_t *', low)
		print(q[0], q[3], ffi.istype('uint8_t *', q))

		print(ffi.cast('uint8_t', 258), ffi.cast('int', 3.9))

		local pc = ffi.cast('api_p *', ffi.new('api_p', { x = 5 }))
		print(pc.x, ffi.typeof(pc) == ffi.typeof('api_p *'))
	]]), "10\t20\t30\t40\n99\ttrue\n10\t40\ttrue\n2\t3\n5\ttrue")
end)

-- ============================================================================
-- new: fixed arrays, unions and the VLA special case
-- ============================================================================

it("new supports fixed arrays, unions and ffi.new('T[?]', n)", function()
	test.equal(out(BASE .. [[
		local n = 5
		local v = ffi.new('uint8_t[?]', n)
		local vi = ffi._ctypeinfo(ffi.typeof(v))
		-- The count is part of the type, not a runtime field on the cdata.
		print(ffi.sizeof(v), vi.n, vi.kind, vi.base == ffi.u8)
		v[0] = 7
		v[n - 1] = 9
		print(v[0], v[4])

		local w = ffi.new('uint8_t[?]', 4, 'abc')
		print(ffi.string(w), ffi.sizeof(w))

		local ok, err = pcall(ffi.new, 'uint8_t[?]')
		print(ok, tostring(err):find('length', 1, true) ~= nil)
		local ok2, err2 = pcall(ffi.new, 'uint8_t[?]', -1)
		print(ok2, tostring(err2):find('length', 1, true) ~= nil)

		local a = ffi.new('api_i4', { 10, 20, 30, 40 })
		local u = ffi.new('api_u', { d = 2.5 })
		print(a[0], a[3], u.d, ffi.sizeof(a), ffi.sizeof(u))
	]]), "5\t5\t16\ttrue\n7\t9\nabc\t4\nfalse\ttrue\nfalse\ttrue\n"
		.. "10\t40\t2.5\t16\t8")
end)

-- ============================================================================
-- sizeof / alignof / offsetof / istype
-- ============================================================================

it("sizeof, alignof, offsetof and istype read the VM ctype", function()
	test.equal(out(BASE .. [[
		print(ffi.sizeof('int'), ffi.sizeof(ffi.i32), ffi.sizeof(ffi.new('int')))
		print(ffi.sizeof('void'), ffi.sizeof('api_fn'))
		print(ffi.alignof('int'), ffi.alignof('api_i4'), ffi.alignof('api_p'))
		print(ffi.offsetof('api_p', 'y'), ffi.offsetof(ffi.typeof('api_p'), 'x'))
		local ok, err = pcall(ffi.offsetof, 'api_p', 'nope')
		print(ok, tostring(err):find('has no field', 1, true) ~= nil)

		local p = ffi.new('api_p')
		local u = ffi.new('api_u')
		print(ffi.istype('api_p', p), ffi.istype('api_p', u),
			ffi.istype('int', 1))
		local q = ffi.cast('api_p *', p)
		print(ffi.istype('api_p *', q), ffi.istype('api_u *', q))
		print(ffi.istype(p, p),
			ffi.istype(ffi.ptr(ffi.u8), ffi.cast(ffi.ptr(ffi.u8), 0)))
	]]), "4\t4\t4\nnil\tnil\n4\t4\t8\n8\t0\nfalse\ttrue\ntrue\tfalse\tfalse\n"
		.. "true\tfalse\ntrue\ttrue")
end)

-- ============================================================================
-- The serialize path: a cdef'd union with an ffi.new instance
-- ============================================================================

it("a cdef'd union written through ffi.new matches the wire encoder", function()
	test.equal(out([[
		local ffi = require('ffi')
		-- The same declaration src/compiler/serialize.lua uses for writeF64.
		ffi.cdef('typedef union { double d; uint8_t b[8]; } api_dbl_u;')
		local packed = ffi.new('api_dbl_u')
		packed.d = 1.5
		local b = ffi.string(packed.b, 8)
		local bytes = {}
		for i = 1, 8 do bytes[i] = string.byte(b, i) end
		print(#b, ffi.sizeof('api_dbl_u'), ffi.offsetof('api_dbl_u', 'b'))
		print(table.concat(bytes, ','))
	]]), "8\t8\t0\n0,0,0,0,0,0,248,63")
end)
