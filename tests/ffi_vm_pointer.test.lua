-- Direct pointer and aggregate access, write-through references, null
-- pointers, pointer arithmetic and function-pointer fields.
--
-- A struct field or pointer element that is itself an aggregate now returns a
-- reference cdata (O_CDV) into the owner's storage.  Reads and writes through
-- it must reach that storage, and aliases must observe each other.  Pointer
-- values never round-trip through a double: comparisons use addresses and a
-- typed pointer's difference is an element count.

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

-- The libc abs() call in the function-pointer field case needs a real symbol.
local vmArch = (function()
	local ok, value = pcall(function()
		return out("local ffi = require('ffi') print(ffi.arch)")
	end)
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local nativeIt = test.skipIf(vmArch == "wasm32")

-- P: 16 bytes, S: 24 bytes (P at 0, u8 tag at 16).
local TYPES = [[
	local ffi = require('ffi')
	local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.f64 } })
	local S = ffi.struct({ { 'p', P }, { 'tag', ffi.u8 } })
	local Arr = ffi.struct({ { 'e0', P }, { 'e1', P } })
]]

-- ============================================================================
-- Field access through pointers and references
-- ============================================================================

test.it("a pointer to a struct reads and writes fields directly", function()
	test.equal(out(TYPES .. [[
		local pv = P({ x = 1, y = 2.5 })
		local pp = ffi.cast(ffi.ptr(P), pv)
		print(type(pp), pp.x, pp.y)
		pp.x = 7
		pp.y = 4.5
		print(pv.x, pv.y, pp.x, pp.y)
	]]), "cdata\t1\t2.5\n7\t4.5\t7\t4.5")
end)

test.it("p[i].x reads and writes the i-th aggregate in place", function()
	test.equal(out(TYPES .. [[
		local arr = Arr()
		local p = ffi.cast(ffi.ptr(P), arr)
		p[0].x = 3
		p[1].x = 4
		print(arr.e0.x, arr.e1.x, p[0].x, p[1].x)
		print(type(p[0]), type(p[0].x))
	]]), "3\t4\t3\t4\ncdata\tnumber")
end)

test.it("nested struct field writes go through (s.p.x = v)", function()
	test.equal(out(TYPES .. [[
		local s = S()
		s.p.x = 7
		s.p.y = 1.5
		print(s.p.x, s.p.y, type(s.p))
	]]), "7\t1.5\tcdata")
end)

test.it("nested assignment churn survives collector stack scans", function()
	-- Regression: a CDataRef's owner/pointer locals on the C stack made the
	-- conservative collector probe an address that shared a 1 MiB key with a
	-- block but lay outside it, indexing the bitmap out of bounds.
	test.equal(out(TYPES .. [[
		local s = S()
		local acc = 0
		for i = 1, 200000 do
			s.p = P({ x = i % 17, y = i % 13 })
			acc = acc + s.p.x + s.p.y
		end
		print(acc > 0)
	]]), "true")
end)

test.it("two references to the same field see each other's writes", function()
	test.equal(out(TYPES .. [[
		local s = S()
		local a = s.p
		local b = s.p
		a.x = 9
		print(b.x, s.p.x)
		local px = ffi.cast(ffi.ptr(P), s.p)
		px.x = 12
		-- Read b.x through a call: the compiler's GETFIELD2 fusion currently
		-- miscompiles three field reads in one expression (LJ_NOGETFIELD2=1
		-- restores correct bytecode); this test is about the reference alias,
		-- not the unrelated fusion pass.
		local function x(v) return v.x end
		print(s.p.x, a.x, x(b))
	]]), "9\t9\n12\t12\t12")
end)

test.it("whole-aggregate assignment copies; field writes do not", function()
	test.equal(out(TYPES .. [[
		local s = S()
		local src = P({ x = 5, y = 6 })
		s.p = src
		src.x = 99
		print(s.p.x, s.p.y, src.x)
		local r = S()
		r.p = s.p
		r.p.x = 7
		print(s.p.x, r.p.x)
	]]), "5\t6\t99\n5\t7")
end)

test.it("a reference is a cdata whose sizeof is its target size", function()
	test.equal(out(TYPES .. [[
		local s = S()
		local p = ffi.cast(ffi.ptr(P), s.p)
		print(ffi.sizeof(s.p), ffi.sizeof(p), ffi.sizeof(p[0]), ffi.sizeof(P))
	]]), "16\t8\t16\t16")
end)

test.it("a pointer field keeps its base type", function()
	test.equal(out([[
		local ffi = require('ffi')
		local Cell = ffi.struct({ { 'v', ffi.i32 } })
		local Q = ffi.struct({ { 'q', ffi.ptr(ffi.i32) } })
		local c = Cell({ v = 7 })
		local q = Q()
		q.q = ffi.cast(ffi.ptr(ffi.i32), c)
		print(q.q[0])
		q.q[0] = 8
		print(c.v)
	]]), "7\n8")
end)

test.it("pointer indexing accepts an integer cdata index", function()
	test.equal(out(TYPES .. [[
		local arr = Arr()
		local p = ffi.cast(ffi.ptr(P), arr)
		p[ffi.u64(1)].x = 5
		print(arr.e1.x, p[ffi.i64(0)].x)
	]]), "5\t0")
end)

test.it("indexing a pointer field returns a pointer cdata, not a scalar copy", function()
	test.equal(out([[
		local ffi = require('ffi')
		local Cell = ffi.struct({ { 'v', ffi.i32 } })
		local Holder = ffi.struct({ { 'p', ffi.ptr(ffi.i32) } })
		local c = Cell({ v = 7 })
		local h = Holder({ p = ffi.cast(ffi.ptr(ffi.i32), c) })
		local pp = ffi.cast(ffi.ptr(ffi.ptr(ffi.i32)), h)
		print(type(pp[0]), pp[0][0])
		pp[0][0] = 9
		print(c.v)
	]]), "cdata\t7\n9")
end)

-- ============================================================================
-- Null pointers
-- ============================================================================

test.it("a null pointer cdata equals nil", function()
	test.equal(out([[
		local ffi = require('ffi')
		local np = ffi.cast(ffi.ptr, 0)
		print(type(np), np == nil, nil == np, np ~= nil)
		print(np == 0, np == false)
	]], ""), "cdata\ttrue\ttrue\tfalse\nfalse\tfalse")
end)

test.it("nil stores as NULL and reads back as a null pointer", function()
	test.equal(out([[
		local ffi = require('ffi')
		local R = ffi.struct({ { 'pos', ffi.ptr }, { 'len', ffi.u64 } })
		local r = R()
		r.pos = 'hello'
		print(type(r.pos), ffi.string(r.pos, 2))
		r.pos = nil
		print(r.pos == nil, type(r.pos))
	]], ""), "cdata\the\ntrue\tcdata")
end)

-- ============================================================================
-- Pointer arithmetic, difference and comparison
-- ============================================================================

test.it("a typed pointer difference is an element count", function()
	test.equal(out(TYPES .. [[
		local arr = Arr()
		local p0 = ffi.cast(ffi.ptr(P), arr)
		local p1 = ffi.cast(ffi.ptr(P), arr.e1)
		print(tostring(p1 - p0), tostring((p0 + 1) - p0))
		print((p0 + 1)[0].x == p0[1].x, tostring((p0 + 1)[0].x))
	]]), "1\t1\ntrue\t0")
end)

test.it("a generic ffi.ptr difference is a byte count", function()
	test.equal(out(TYPES .. [[
		local arr = Arr()
		local b0 = ffi.cast(ffi.ptr, arr)
		local b1 = ffi.cast(ffi.ptr, arr.e1)
		print(tostring(b1 - b0), tostring((b0 + 8) - b0))
	]]), "16\t8")
end)

test.it("pointer arithmetic on void* errors instead of guessing a size", function()
	test.equal(out(TYPES .. [[
		local arr = Arr()
		local vp = ffi.cast(ffi.ptr(ffi.void), arr)
		print(pcall(function() return vp - vp end))
	]]), "false\tffi: pointer arithmetic on a type with no size")
end)

test.it("pointer comparison uses the address, not a double", function()
	test.equal(out(TYPES .. [[
		local arr = Arr()
		local p0 = ffi.cast(ffi.ptr(P), arr)
		local p1 = ffi.cast(ffi.ptr(P), arr.e1)
		print(p0 == p1, p0 < p1, p0 <= p1, p1 > p0)
		local pv = P({ x = 1 })
		print(ffi.cast(ffi.ptr(P), pv) == ffi.cast(ffi.ptr(P), pv))
		print(p0 == nil)
	]]), "false\ttrue\ttrue\ttrue\ntrue\nfalse")
end)

-- ============================================================================
-- Function-pointer fields
-- ============================================================================

test.it("a function-pointer field reads back callable and writes through", function()
	test.equal(out([[
		local ffi = require('ffi')
		local F = ffi.fn({ ffi.i32 }, ffi.i32)
		local T = ffi.struct({ { 'op', F }, { 'tag', ffi.i32 } })
		local absfn = ffi.lib('c', { abs = ffi.fn({ ffi.i32 }, ffi.i32) }).abs
		local t = T()
		t.op = absfn
		local f = t.op
		print(type(f), f(-9), f(7))
		local empty = T()
		print(empty.op == nil, type(empty.op))
	]]), "function\t9\t7\ntrue\tnil")
end)

nativeIt("storing a Lua function in a function-pointer field is rejected", function()
	test.equal(out([[
		local ffi = require('ffi')
		local F = ffi.fn({ ffi.i32 }, ffi.i32)
		local T = ffi.struct({ { 'op', F } })
		local t = T()
		print(pcall(function() t.op = function() return 1 end end))
	]]), "false\tffi: callbacks are not implemented (cannot store a Lua function in a function-pointer field)")
end)
