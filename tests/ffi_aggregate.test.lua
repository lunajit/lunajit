-- Arrays and unions as first-class C types: layout, initialization, 0-based
-- element access, write-through aggregate elements, and the no-runtime-length
-- array rule.
--
-- These cases run chunks in the VM (compiled from source here) and pin the
-- observable behavior.  An array's element count is part of its C type
-- (`ffi.arraytype(base, n)`), never part of the cdata object: `ffi.sizeof`
-- recovers the whole size, `ffi.sizeof(a) / ffi.sizeof(base)` recovers the
-- count, and `#a` is not a predefined operation.
--
-- Aggregate element reads are references into the owner's storage, so field
-- writes go through.  A whole-aggregate store is a byte copy, so later writes
-- through the source are not observed.  Every case here is 0-based, like C and
-- like LuaJIT's release-build array indexing.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- Runs a chunk and returns stdout (minus the final newline) plus stderr.
---@param src string
---@param env? table<string, string>
---@return string stdout
---@return string stderr
local function run(src, env)
	local code, stdout, stderr = process.exec(VM, { "-" }, {
		stdin = bytecode(src),
		env = env or {},
	})
	if code ~= 0 then error("vm failed: " .. (stderr or "")) end
	return ((stdout or ""):gsub("\n$", "")), stderr or ""
end

--- The interpreter alone, with the JIT disabled by the VM's own knob.
---@param src string
---@return string
local function runInterp(src)
	return (run(src, { LJ_NOJIT = "1" }))
end

--- The JIT enabled with a low hot threshold.  LJ_NOJIT must be absent
--- entirely: the VM treats any value, even "", as interpreter-only.
---@param src string
---@return string
local function runJit(src)
	return (run(src, { LJ_JIT_HOT = "1" }))
end

local compatEnabled = (function()
	local ok, value = pcall(runInterp, "local ffi = require('ffi') print(ffi._compat_enabled)")
	return ok and value == "true"
end)()

-- Arbitrary user errors raised from the interpreter/FFI come back with no
-- source-position prefix (they are not `error()` calls), so the second pcall
-- result is a stable, exact message.  `p` prints it like any other value.
---@param expr string
---@param prelude? string
---@return string
local function p(expr, prelude)
	if expr:find("\n", 1, true) then return (runInterp((prelude or "") .. expr)) end
	return (runInterp((prelude or "") .. " print(" .. expr .. ")"))
end

local FFI = "local ffi = require('ffi') "

-- The JIT in this tree is x86-64 only.  Probe the VM, not the build host:
-- LJ_VM may name a cross binary or a wasm runner.
local vmArch = (function()
	local ok, value = pcall(runInterp, FFI .. "print(ffi.arch)")
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local x64It = test.skipIf(vmArch ~= "x86_64")

-- ============================================================================
-- Layout: size and alignment come from the type
-- ============================================================================

test.it("a fixed array ctype has C size and element alignment", function()
	-- sizeof(i32[4]) == 16 and align == 4.  Alignment is observable through a
	-- struct: u8 followed by the array pads to the array alignment.
	test.equal(p([[
		local A = ffi.arraytype(ffi.i32, 4)
		print(ffi.sizeof(A), ffi.sizeof(A()), ffi.sizeof(ffi.arraytype(ffi.u8, 0)))
		print(ffi.sizeof(ffi.struct({ { 'c', ffi.u8 }, { 'a', A } })))
		print(ffi.sizeof(ffi.struct({ { 'c', ffi.u8 }, { 'a', ffi.arraytype(ffi.f64, 2) } })))
	]], FFI), "16\t16\t0\n20\n24")
end)

test.it("the element count lives in the type, not the cdata", function()
	-- Two arrays of the same base and different counts are different types
	-- with different sizes.  A cdata never carries a count that could
	-- disagree: `ffi.sizeof` is the only source, and `#a` is not defined.
	test.equal(p([[
		local A3 = ffi.arraytype(ffi.i32, 3)
		local A5 = ffi.arraytype(ffi.i32, 5)
		local a = A3()
		print(ffi.sizeof(a), ffi.sizeof(A3), ffi.sizeof(A5))
		print(ffi.sizeof(a) / ffi.sizeof(ffi.i32))
		local ok, err = pcall(function() return #a end)
		print(ok, type(err) == 'string' and err:find('length') ~= nil)
	]], FFI), "12\t12\t20\n3\nfalse\ttrue")
end)

test.it("type() and ffi.sizeof agree for array and union ctypes", function()
	test.equal(p([[
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local A = ffi.arraytype(P, 3)
		local a = A()
		local U = ffi.union({ { 'i', ffi.u32 }, { 'f', ffi.f32 } })
		local u = U()
		print(type(A), type(a), type(a[0]), type(a[0].x))
		print(type(U), type(u), type(u.i))
		print(ffi.sizeof(A), ffi.sizeof(a), ffi.sizeof(a[0]), ffi.sizeof(P))
		print(ffi.sizeof(U), ffi.sizeof(u), ffi.sizeof(ffi.u64))
	]], FFI), "cdata\tcdata\tcdata\tnumber\ncdata\tcdata\tnumber\n24\t24\t8\t8\n4\t4\t8")
end)

-- ============================================================================
-- Initialization
-- ============================================================================

test.it("a fixed array zero-initializes and takes a 1-based table", function()
	test.equal(p([[
		local A = ffi.arraytype(ffi.i32, 4)
		local z = A()
		print(z[0], z[1], z[2], z[3])
		local a = A({ 10, 20 })
		print(a[0], a[1], a[2], a[3])
		local b = A({ 1, 2, 3, 4 })
		b[0], b[3] = 99, 40
		print(b[0], b[3], a[0])
	]], FFI), "0\t0\t0\t0\n10\t20\t0\t0\n99\t40\t10")
end)

test.it("a byte array copies a string, zero-fills and truncates", function()
	test.equal(p([[
		local B = ffi.arraytype(ffi.u8, 8)
		local b = B("abc")
		print(b[0], b[1], b[2], b[3])
		print(ffi.string(b, 3))
		local c = B("abcdefghij")
		print(c[7], ffi.sizeof(c), ffi.sizeof(B))
	]], FFI), "97\t98\t99\t0\nabc\n104\t8\t8")
end)

test.it("a union zero-initializes and takes named fields", function()
	test.equal(p([[
		local U = ffi.union({ { 'i', ffi.u32 }, { 'f', ffi.f32 } })
		local z = U()
		print(z.i, z.f == 0)
		local u = U({ i = 7 })
		print(u.i)
	]], FFI), "0\ttrue\n7")
end)

-- ============================================================================
-- Array-of-struct access: write-through versus copy
-- ============================================================================

test.it("array-of-struct field writes reach the array storage", function()
	test.equal(p([[
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local A = ffi.arraytype(P, 2)
		local a = A()
		a[0].x = 7
		a[1].y = 8
		print(a[0].x, a[0].y, a[1].x, a[1].y)
		local e = a[0]
		e.x = 9
		print(a[0].x, ffi.sizeof(e))
	]], FFI), "7\t0\t0\t8\n9\t8")
end)

test.it("a whole-element store copies; a reference write-through does not", function()
	test.equal(p([[
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local A = ffi.arraytype(P, 2)
		local a = A()
		a[0].x, a[0].y = 5, 6
		local b = A()
		b[1] = a[0]
		a[0].x = 11
		print(b[1].x, b[1].y, a[0].x)
		local c = P(a[0])
		a[0].x = 21
		print(c.x, c.y)
		local ref = a[0]
		ref.y = 30
		print(a[0].y)
	]], FFI), "5\t6\t11\n11\t6\n30")
end)

-- ============================================================================
-- An array field inside a struct
-- ============================================================================

test.it("a struct array field indexes in place and copies on assignment", function()
	test.equal(p([[
		local Vec = ffi.arraytype(ffi.i32, 4)
		local S = ffi.struct({ { 'tag', ffi.u8 }, { 'a', Vec } })
		local s = S()
		s.tag = 5
		s.a[0] = 1
		s.a[3] = 4
		print(s.tag, s.a[0], s.a[3], ffi.sizeof(s), ffi.sizeof(s.a))
		local src = Vec({ 7, 8, 9 })
		s.a = src
		src[0] = 99
		print(s.a[0], s.a[1], s.a[2], src[0])
	]], FFI), "5\t1\t4\t20\t16\n7\t8\t9\t99")
end)

-- ============================================================================
-- Unions: overlapping fields, nesting and aggregate views
-- ============================================================================

test.it("union fields overlap at offset zero", function()
	test.equal(p([[
		local U = ffi.union({ { 'i', ffi.u32 }, { 'f', ffi.f32 } })
		print(ffi.sizeof(U), ffi.sizeof(U()))
		local u = U()
		u.f = 1.0
		print(u.i == 1065353216)
		u.i = 1078530011
		print(u.f > 3.14159 and u.f < 3.14160)
	]], FFI), "4\t4\ntrue\ntrue")
end)

test.it("a union's size and alignment follow its widest field", function()
	test.equal(p([[
		local U = ffi.union({ { 'i', ffi.u32 }, { 'w', ffi.u64 } })
		print(ffi.sizeof(U), ffi.sizeof(ffi.struct({ { 'c', ffi.u8 }, { 'u', U } })))
	]], FFI), "8\t16")
end)

test.it("a union as a struct field views its array member in place", function()
	test.equal(p([[
		local U = ffi.union({ { 'i', ffi.i32 }, { 'b', ffi.arraytype(ffi.u8, 4) } })
		local S = ffi.struct({ { 'tag', ffi.u8 }, { 'u', U } })
		print(ffi.sizeof(U), ffi.sizeof(S))
		local s = S()
		s.tag = 3
		s.u.i = -1
		print(s.tag, s.u.b[0], s.u.b[3], ffi.sizeof(s.u.b))
		s.u.b[0] = 0
		-- Endian-neutral: the write changes the all-ones pattern, whichever
		-- byte of the i32 the first array element aliases.
		print(s.u.i ~= -1, s.u.b[0], s.u.b[3])
	]], FFI), "4\t8\n3\t255\t255\t4\ntrue\t0\t255")
end)

test.it("union field writes through a struct field reach storage", function()
	test.equal(p([[
		local U = ffi.union({ { 'i', ffi.u32 }, { 'f', ffi.f32 } })
		local S = ffi.struct({ { 'u', U } })
		local s = S()
		s.u.f = 1.0
		print(s.u.i == 1065353216)
		s.u.i = 1078530011
		print(s.u.f > 3.14159 and s.u.f < 3.14160)
	]], FFI), "true\ntrue")
end)

-- ============================================================================
-- Clear errors
-- ============================================================================

test.it("an array index must be an integer or a number", function()
	test.equal(p("select(2, pcall(function() return a[1.5] end))",
		FFI .. "local a = ffi.arraytype(ffi.i32, 4)()"),
		"ffi: an array index must be an integer")
	test.equal(p("select(2, pcall(function() return a['x'] end))",
		FFI .. "local a = ffi.arraytype(ffi.i32, 4)()"),
		"ffi: an array index must be a number")
end)

test.it("ffi.arraytype rejects a bad base type", function()
	test.equal(p("select(2, pcall(ffi.arraytype, 4, 4))", FFI),
		"ffi: a type must be a ctype (ffi.u64, ffi.ptr, ...)")
	test.equal(p("select(2, pcall(ffi.arraytype, ffi.void, 4))", FFI),
		"ffi.arraytype: an array element type must be a C object type")
end)

test.it("a VLA is unsupported and says so; a fixed count is required", function()
	-- The deferred VLA/VLS support is spelled by omitting the element count.
	-- It must be a clear error, never a silently unbounded array.
	test.equal(p("select(2, pcall(ffi.arraytype, ffi.i32))", FFI),
		"ffi.arraytype expects an element count")
	test.equal(p("select(2, pcall(ffi.arraytype, ffi.i32, -1))", FFI),
		"ffi.arraytype: a negative element count")
	test.equal(p("select(2, pcall(ffi.arraytype, ffi.i32, 1.5))", FFI),
		"ffi.arraytype expects an integer element count")
	-- The compat front-end has the actual C spelling and must reject it with a
	-- location, rather than silently treating `[?]` as a zero- or one-element
	-- array.  Column numbers are the parser's business; assert the stable parts.
	if compatEnabled then
		test.equal(p([[
			local ok, err = pcall(ffi.compat.typeof, 'int[?]')
			print(ok, err:find('variable-length array', 1, true) ~= nil,
				err:find('line 1', 1, true) ~= nil)
		]], FFI), "false\ttrue\ttrue")
	end
end)

test.it("an array or union constructor rejects a bare scalar", function()
	test.equal(p("select(2, pcall(A, 5))",
		FFI .. "local A = ffi.arraytype(ffi.i32, 4)"),
		"ffi: an array constructor expects a table, string or cdata")
	test.equal(p("select(2, pcall(U, 5))",
		FFI .. "local U = ffi.union({ { 'i', ffi.u32 } })"),
		"ffi: a union constructor expects a table or cdata")
end)

-- ============================================================================
-- Interpreter / JIT equivalence
-- ============================================================================

-- Every aggregate access kind in one loop: fixed array read/write,
-- array-of-struct field read/write, union field read/write, and a struct
-- array field.  The checksum is pure integer arithmetic, so it is exact in
-- both engines and can be computed independently by the host.
local AGGREGATE_SRC = [[
	local ffi = require('ffi')
	local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
	local A = ffi.arraytype(ffi.i32, 8)
	local S = ffi.arraytype(P, 4)
	local U = ffi.union({ { 'i', ffi.u32 }, { 'f', ffi.f32 } })
	local Vec = ffi.arraytype(ffi.u8, 4)
	local H = ffi.struct({ { 'tag', ffi.u8 }, { 'a', Vec } })

	local function spin(n)
		local a, s, u, h = A(), S(), U(), H()
		local acc = 0
		for i = 1, n do
			local k = i % 8
			a[k] = k * 3 + 1
			acc = acc + a[k]

			local j = i % 4
			s[j].x = j + 1
			s[j].y = j + 2
			acc = acc + s[j].x + s[j].y

			u.i = i % 251
			acc = acc + u.i

			h.a[i % 4] = i % 97
			acc = acc + h.a[i % 4]
		end
		return acc
	end

	print(spin(5000))
]]

--- The same checksum in host Lua: `%` on positive integers is identical, and
--- every intermediate is far below 2^53.
---@param n integer
---@return integer
local function expectedAggregate(n)
	local acc = 0
	for i = 1, n do
		local k = i % 8
		acc = acc + (k * 3 + 1)
		local j = i % 4
		acc = acc + (j + 1) + (j + 2)
		acc = acc + (i % 251)
		acc = acc + (i % 97)
	end
	return acc
end

test.it("aggregate access is exact in the interpreter", function()
	test.equal(runInterp(AGGREGATE_SRC), tostring(expectedAggregate(5000)))
end)

x64It("aggregate access is identical with the JIT on", function()
	test.equal(runJit(AGGREGATE_SRC), runInterp(AGGREGATE_SRC))
end)
