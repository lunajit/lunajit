-- ffi.struct: the value struct (PLAN.md §FFI).  A value struct has identity and
-- mutable typed fields like a table, but no C layout: sizeof/alignof/offsetof,
-- ffi.addr and ffi.cast refuse it, and ffi.array refuses it as an element.
-- Fields are stored packed in declaration order (a nested value struct inline),
-- so these cases pin observable semantics, not the private layout, except where
-- they check the C-layout temp a ffi.ptr(VS) parameter marshals through.
--
-- The C side of the marshalling cases is compiled from the string below with
-- the host clang into target/ffi_tests, cached by content hash.

local test = require("lde-test")
local vm   = require("tests.support.vm")

local out = vm.out

local vmArch = (function()
	local ok, value = pcall(vm.p, "ffi.arch", "local ffi = require('ffi')")
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local nativeOnly = test.skipIf(vmArch == "wasm32")

--- FNV-1a over the source, so an edited library gets a new file.
---@param s string
---@return string
local function hash(s)
	local h = 2166136261
	for i = 1, #s do
		h = ((h ~ (s:byte(i))) * 16777619) % 4294967296
	end
	return string.format("%08x", h)
end

--- Compiles `src` as a shared library and returns its path.
---@param name string
---@param src string
---@return string
local function sharedLib(name, src)
	local dir = "target/ffi_tests"
	os.execute("mkdir -p " .. dir)
	local base = dir .. "/" .. name .. "_" .. hash(src)
	local path, cpath = base .. ".so", base .. ".c"
	local have = io.open(path, "rb")
	if have then have:close() return path end
	local f = assert(io.open(cpath, "wb"))
	f:write(src)
	f:close()
	local cmd = string.format("clang -shared -fPIC -O1 -o '%s' '%s' 2>'%s.err'", path, cpath, base)
	if not os.execute(cmd) then
		local e = io.open(base .. ".err", "rb")
		local msg = e and e:read("*a") or ""
		if e then e:close() end
		error("failed to build the test C library:\n" .. msg)
	end
	return path
end

local VSRC = [[
typedef struct { int x; double y; } Pair;
typedef struct { double a; } Inner;
typedef struct { int n; Inner in; double z; } Outer;
typedef struct { unsigned char b; long long q; } Mixed;
void pair_bump(Pair *p, int dx, double dy) { p->x += dx; p->y += dy; }
int pair_sum(Pair *p) { return p->x + (int)p->y; }
int pair_isnull(Pair *p) { return p == 0; }
void outer_scale(Outer *o, double k) { o->n += 1; o->in.a *= k; o->z *= k; }
double outer_get(Outer *o) { return (double)o->n + o->in.a + o->z; }
void mixed_set(Mixed *m, int b, long long q) { m->b = (unsigned char)b; m->q = q; }
long long mixed_get(Mixed *m) { return m->q + m->b; }
]]

-- ============================================================================
-- Construction, field types, defaults
-- ============================================================================

test.it("constructs positionally and reads and writes every field type", function()
	test.equal(out([[
		local ffi = require('ffi')
		local T = ffi.struct({
			{ 'i8', ffi.i8 }, { 'u8', ffi.u8 }, { 'i16', ffi.i16 }, { 'u16', ffi.u16 },
			{ 'i32', ffi.i32 }, { 'u32', ffi.u32 }, { 'i64', ffi.i64 }, { 'u64', ffi.u64 },
			{ 'f32', ffi.f32 }, { 'f64', ffi.f64 }, { 'b', ffi.bool }, { 'p', ffi.ptr },
		})
		local t = T(-1, 250, -300, 60000, -70000, 4000000000, -9, 18, 1.5, 2.25, true, nil)
		print(type(t), t.i8, t.u8, t.i16, t.u16)
		print(t.i32, t.u32, t.i64, t.u64, t.f32, t.f64)
		print(t.b, t.p == nil, t.i64 + 1, t.u64 == 18)
		t.i8 = 300
		t.u8 = -1
		t.i64 = -5
		t.b = 0
		t.p = 'abc'
		print(t.i8, t.u8, t.i64, t.b, ffi.string(t.p, 3))
	]]), "cdata\t-1\t250\t-300\t60000\n"
		.. "-70000\t4000000000\t-9\t18\t1.5\t2.25\n"
		.. "true\ttrue\t-8\ttrue\n"
		.. "44\t255\t-5\tfalse\tabc")
end)

test.it("zero-fills unspecified fields and takes named or copied initializers", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.f64 } })
		local a = P(7, 2.5)
		local b = P{ x = 8, y = 4.5 }
		local c = P(b)
		local d = P()
		print(a.x, a.y, b.x, b.y, c.x, c.y, d.x, d.y)
		c.x = 99
		print(b.x, c.x, a.x)
		print(pcall(function() return P{ nope = 1 } end))
		print(pcall(P, 1, 2, 3))
		print(pcall(P, 1, 'x'))
	]]), "7\t2.5\t8\t4.5\t8\t4.5\t0\t0\n"
		.. "8\t99\t7\n"
		.. "false\tffi: unknown value struct field in constructor\n"
		.. "false\tffi: too many value struct initializers\n"
		.. "false\tffi: a number expected for this field")
end)

-- ============================================================================
-- Nested value structs: stored inline, copied on assignment, viewed in place
-- ============================================================================

test.it("nested value structs are inline, mutable in place, and copied on assignment", function()
	test.equal(out([[
		local ffi = require('ffi')
		local Inner = ffi.struct({ { 'a', ffi.f64 }, { 'b', ffi.i32 } })
		local Outer = ffi.struct({ { 'n', ffi.i32 }, { 'inner', Inner }, { 'tail', ffi.u8 } })
		local o = Outer(1, { a = 2.5, b = 3 }, 4)
		print(o.n, o.inner.a, o.inner.b, o.tail)
		o.inner.a = 5.5
		print(o.inner.a)
		local copy = Outer()
		copy.inner = o.inner
		o.inner.a = 6.5
		print(copy.inner.a, copy.inner.b, o.inner.a)
		local other = Outer()
		other.inner = { a = 1.0, b = 2 }
		print(other.inner.a, other.inner.b)
		print(pcall(function() other.inner = 5 end))
		-- A nested read is a view: it sees later writes, and it keeps the root
		-- object alive after the root local is gone.
		local view = other.inner
		other.inner.a = 7.5
		print(view.a)
		local function escape()
			local root = Outer(3, Inner(4.0), 5.0)
			return root.inner
		end
		local kept = escape()
		collectgarbage()
		print(kept.a)
	]]), "1\t2.5\t3\t4\n5.5\n5.5\t3\t6.5\n1\t2\n"
		.. "false\tffi: incompatible value struct field assignment\n7.5\n4")
end)

test.it("has table-like reference and identity semantics", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 } })
		local a, b = P(), P()
		local c = a
		c.x = 8
		print(a.x, a == c, a == b, a == a)
		local alias = a
		alias.x = 9
		print(a.x)
	]]), "8\ttrue\tfalse\ttrue\n9")
end)

-- ============================================================================
-- No C layout: sizeof/alignof/offsetof/addr/cast/array/field/parameter
-- ============================================================================

test.it("has no C layout for sizeof/alignof/offsetof/addr/cast", function()
	test.equal(out([[
		local ffi = require('ffi')
		local V = ffi.struct({ { 'x', ffi.i32 } })
		local v = V()
		print(select(2, pcall(ffi.sizeof, V)))
		print(select(2, pcall(ffi.sizeof, v)))
		print(select(2, pcall(ffi.alignof, V)))
		print(select(2, pcall(ffi.offsetof, V, 'x')))
		print(select(2, pcall(ffi.offsetof, v, 'x')))
		print(select(2, pcall(ffi.addr, v)))
		print(select(2, pcall(ffi.cast, V, 1)))
		print(select(2, pcall(ffi.array, V, 2)))
		print(select(2, pcall(ffi.cstruct, { { 'f', V } })))
		print(select(2, pcall(ffi.fn, { V }, ffi.void)))
	]]), "value struct has no C layout\n"
		.. "value struct has no C layout\n"
		.. "value struct has no C layout\n"
		.. "value struct has no C layout\n"
		.. "value struct has no C layout\n"
		.. "value struct has no C layout\n"
		.. "value struct has no C layout\n"
		.. "ffi.array: a value struct has no C layout\n"
		.. "ffi: a value struct has no C layout\n"
		.. "ffi: a value struct is passed through ffi.ptr(VS), not by value")
end)

test.it("ffi.istype, ffi.typeof, type and tostring work", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.f64 } })
		local p = P(1, 2)
		print(type(p), ffi.istype(P, p), ffi.istype(P, P()), ffi.istype(P, {}))
		print(ffi.typeof(p) == P, tostring(ffi.typeof(P)))
		print(tostring(p):match('^cdata<vstruct>: 0x%x+$') ~= nil)
	]]), "cdata\ttrue\ttrue\tfalse\n"
		.. "true\tctype<vstruct>\n"
		.. "true")
end)

-- ============================================================================
-- Marshalling through ffi.ptr(VS): natural C layout temp, copy in and back out
-- ============================================================================

nativeOnly("a ffi.ptr(VS) parameter marshals a C-layout temp and copies back", function()
	local LIB = sharedLib("vstruct", VSRC)
	test.equal(out([[
		local ffi = require('ffi')
		local Pair = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.f64 } })
		local lib = ffi.lib(']] .. LIB .. [[', {
			pair_bump = ffi.fn({ ffi.ptr(Pair), ffi.i32, ffi.f64 }, ffi.void),
			pair_sum = ffi.fn({ ffi.ptr(Pair) }, ffi.i32),
			pair_isnull = ffi.fn({ ffi.ptr(Pair) }, ffi.i32),
		})
		local p = Pair(1, 2.5)
		lib.pair_bump(p, 4, 0.5)
		print(p.x, p.y, lib.pair_sum(p))
		-- A nil pointer argument stays null; no temp is allocated.
		print(lib.pair_isnull(nil))
		-- A wrong value struct type is rejected before the call.
		local Q = ffi.struct({ { 'x', ffi.i32 } })
		print(pcall(lib.pair_bump, Q(), 1, 1))
	]]), "5\t3\t8\n"
		.. "1\n"
		.. "false\tffi: a value struct argument expected for this pointer parameter")
end)

nativeOnly("nested value structs use C alignment in the marshalled temp", function()
	local LIB = sharedLib("vstruct", VSRC)
	test.equal(out([[
		local ffi = require('ffi')
		local Inner = ffi.struct({ { 'a', ffi.f64 } })
		local Outer = ffi.struct({ { 'n', ffi.i32 }, { 'inner', Inner }, { 'z', ffi.f64 } })
		local lib = ffi.lib(']] .. LIB .. [[', {
			outer_scale = ffi.fn({ ffi.ptr(Outer), ffi.f64 }, ffi.void),
			outer_get = ffi.fn({ ffi.ptr(Outer) }, ffi.f64),
		})
		local o = Outer(1, Inner(2.0), 3.0)
		lib.outer_scale(o, 10)
		print(o.n, o.inner.a, o.z, lib.outer_get(o))
		local Mixed = ffi.struct({ { 'b', ffi.u8 }, { 'q', ffi.i64 } })
		local lib2 = ffi.lib(']] .. LIB .. [[', {
			mixed_set = ffi.fn({ ffi.ptr(Mixed), ffi.i32, ffi.i64 }, ffi.void),
			mixed_get = ffi.fn({ ffi.ptr(Mixed) }, ffi.i64),
		})
		local m = Mixed(1, 2)
		lib2.mixed_set(m, 255, 1099511627776)
		print(m.b, m.q, lib2.mixed_get(m))
	]]), "2\t20\t30\t52\n255\t1099511627776\t1099511628031")
end)

-- ============================================================================
-- 1e6 temporaries: collected, not leaked
-- ============================================================================

test.it("a million temporaries do not leak", function()
	test.equal(out([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.f64 } })
		collectgarbage()
		local before = collectgarbage('count')
		local acc = 0
		for i = 1, 1000000 do
			local p = P(i, i * 0.5)
			acc = acc + p.x
		end
		collectgarbage()
		local after = collectgarbage('count')
		print(acc == 500000500000, after - before < 1024)
	]]), "true\ttrue")
end)
