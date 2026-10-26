-- VM fixed arrays and unions: layout, initialization, 0-based indexing,
-- write-through aggregate elements, and the pointer-decay rules.
--
-- Every case runs once pinned to the interpreter and once under the JIT with a
-- one-call hot threshold.  Arrays and unions have no dedicated fast path, so
-- the JIT reaches the same tableIndex -> cdataGet/cdataSet helpers; both runs
-- must produce the interpreter's output.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- Runs a chunk on the lj VM.  Without `jitOn` the interpreter is pinned by
--- LJ_NOJIT=1; with it the hot threshold is lowered so the access helpers are
--- reached from compiled code.
---@param src string
---@param env? table<string, string>
---@param jitOn? boolean
---@return string  stdout minus the trailing newline
local function run(src, env, jitOn)
	local e = {}
	if not jitOn then e.LJ_NOJIT = "1" end
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src), env = e })
	if code ~= 0 then error("vm failed: " .. tostring(stderr)) end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Runs the chunk in the interpreter and under the JIT, checks both against
--- the expected text, and therefore checks they agree with each other.
---@param src string
---@param want string  interpreter stdout
---@param jitWant? string  JIT stdout; defaults to `want`
local function both(src, want, jitWant)
	test.equal(run(src), want)
	test.equal(run(src, { LJ_JIT_HOT = "1" }, true), jitWant or want)
end

-- The libc calls below need real symbols; the wasm registry may not carry
-- strlen/memset.  Probe the VM, not the build host.
local vmArch = (function()
	local ok, value = pcall(function()
		return run("local ffi = require('ffi') print(ffi.arch)")
	end)
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local nativeIt = test.skipIf(vmArch == "wasm32")

-- ============================================================================
-- Type shape: size, alignment and zero initialization
-- ============================================================================

test.it("a fixed array type has the element stride times count and no runtime length", function()
	both([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 3)
		local a = A()
		print(ffi.sizeof(A), ffi.sizeof(a), type(a))
		print(a[0], a[1], a[2])
		a[0], a[1], a[2] = 1, 2, 3
		print(a[0], a[1], a[2], ffi.sizeof(A))
	]], "12\t12\tcdata\n0\t0\t0\n1\t2\t3\t12")
end)

test.it("array alignment is the base alignment (a u8 before it pads to offset 4)", function()
	both([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 3)
		local S = ffi.struct({ { 'tag', ffi.u8 }, { 'a', A } })
		print(ffi.sizeof(S), ffi.sizeof(A))
	]], "16\t12")
end)

test.it("a zero-length array type has size 0 and is still a cdata", function()
	both([[
		local ffi = require('ffi')
		local Z = ffi.arraytype(ffi.u8, 0)
		print(ffi.sizeof(Z), type(Z()), tostring(Z()):match('^cdata<array>: ') ~= nil)
	]], "0\tcdata\ttrue")
end)

-- ============================================================================
-- Initializers
-- ============================================================================

test.it("a table initializer maps t[1]..t[n] to a[0]..a[n-1] and zero-fills", function()
	both([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 4)
		local a = A({ 10, 20 })
		print(a[0], a[1], a[2], a[3])
		local empty = A({})
		print(empty[0], empty[3])
	]], "10\t20\t0\t0\n0\t0")
end)

test.it("too many table initializers are an error, not a dropped write", function()
	both([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 2)
		print(select(2, pcall(function() return A({ 1, 2, 3 }) end)))
	]], "ffi: too many array initializers")
end)

test.it("a string initializes a byte array, copies at most n bytes and zero-fills", function()
	both([[
		local ffi = require('ffi')
		local a = ffi.arraytype(ffi.i8, 6)('abc')
		print(a[0], a[1], a[2], a[3], a[4], a[5])
		local t = ffi.arraytype(ffi.u8, 2)('abcd')
		print(t[0], t[1], ffi.sizeof(t))
		print(select(2, pcall(function() return ffi.arraytype(ffi.i32, 2)('ab') end)))
	]], "97\t98\t99\t0\t0\t0\n97\t98\t2\nffi: only a byte array can be initialized from a string")
end)

test.it("a compatible array cdata copies by value in the constructor", function()
	both([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 3)
		local a = A({ 1, 2, 3 })
		local b = A(a)
		a[0] = 99
		print(b[0], b[1], b[2])
	]], "1\t2\t3")
end)

test.it("scalar construction of an array or union is rejected", function()
	both([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 2)
		local U = ffi.union({ { 'i', ffi.i32 } })
		print(select(2, pcall(function() return A(5) end)))
		print(select(2, pcall(function() return U(5) end)))
	]], "ffi: an array constructor expects a table, string or cdata\n" ..
		"ffi: a union constructor expects a table or cdata")
end)

-- ============================================================================
-- Element access
-- ============================================================================

test.it("indexing is 0-based and accepts an integer cdata index", function()
	both([[
		local ffi = require('ffi')
		local a = ffi.arraytype(ffi.i32, 3)({ 10, 20, 30 })
		a[ffi.i64(1)] = 99
		print(a[0], a[ffi.u32(1)], a[2])
	]], "10\t99\t30")
end)

test.it("non-integer and non-numeric indexes are loud errors", function()
	both([[
		local ffi = require('ffi')
		local a = ffi.arraytype(ffi.i32, 2)()
		print(select(2, pcall(function() return a[1.5] end)))
		print(select(2, pcall(function() return a['x'] end)))
		print(select(2, pcall(function() return #a end)))
	]], "ffi: an array index must be an integer\n" ..
		"ffi: an array index must be a number\n" ..
		"attempt to get length of a non-string/table value")
end)

test.it("i64 and u64 array elements keep their full payload", function()
	both([[
		local ffi = require('ffi')
		local a = ffi.arraytype(ffi.u64, 2)()
		a[0] = ffi.u64(-1)
		print(tostring(a[0]), tostring(a[1]))
		local b = ffi.arraytype(ffi.i64, 1)()
		b[0] = ffi.i64(-9223372036854775808)
		print(tostring(b[0]))
	]], "18446744073709551615\t0\n-9223372036854775808")
end)

-- ============================================================================
-- Aggregates as elements and fields
-- ============================================================================

test.it("an array-of-struct element is a write-through reference", function()
	both([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local A = ffi.arraytype(P, 2)
		local a = A()
		a[0].x = 7
		a[1].y = 9
		local e = a[0]
		e.x = 11
		print(a[0].x, a[1].y, ffi.sizeof(a[0]), ffi.sizeof(A))
		local p = P({ x = 3, y = 4 })
		a[1] = p
		p.x = 99
		print(a[1].x, a[1].y)
	]], "11\t9\t8\t16\n3\t4")
end)

test.it("an array field in a struct reads as a reference and writes through", function()
	both([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 3)
		local S = ffi.struct({ { 'tag', ffi.u8 }, { 'a', A } })
		local s = S()
		s.a[0] = 5
		s.a[1] = 6
		print(s.a[0], s.a[1], s.a[2], ffi.sizeof(s.a))
		local other = A({ 7, 8, 9 })
		s.a = other
		other[0] = 70
		print(s.a[0], s.a[1], s.a[2])
	]], "5\t6\t0\t12\n7\t8\t9")
end)

test.it("arrays of arrays index through nested write-through references", function()
	both([[
		local ffi = require('ffi')
		local Inner = ffi.arraytype(ffi.i32, 2)
		local Outer = ffi.arraytype(Inner, 2)
		local o = Outer()
		o[0][0] = 5
		o[1][1] = 7
		print(o[0][0], o[0][1], o[1][0], o[1][1], ffi.sizeof(Outer))
	]], "5\t0\t0\t7\t16")
end)

-- ============================================================================
-- Unions
-- ============================================================================

test.it("union fields share offset 0 and the size is the largest member", function()
	both([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local U = ffi.union({ { 'i', ffi.i32 }, { 'd', ffi.f64 }, { 'p', P } })
		print(ffi.sizeof(U))
		local u = U()
		u.p.x = 5
		u.p.y = 6
		print(u.p.x, u.p.y, u.i)
		u.i = 42
		print(u.p.x, ffi.sizeof(u.p))
	]], "8\n5\t6\t5\n42\t8")
end)

test.it("a union aggregate field reads and writes through, and copies as a whole", function()
	both([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local U = ffi.union({ { 'p', P }, { 'd', ffi.f64 } })
		local u = U()
		u.p.x = 1
		u.p.y = 2
		local alias = u.p
		alias.x = 8
		print(u.p.x, u.p.y)
		local copy = U(u)
		u.p.x = 9
		print(copy.p.x, copy.p.y)
		local named = U({ p = P({ x = 3, y = 4 }) })
		print(named.p.x, named.p.y)
		print(tostring(U()):match('^cdata<union>: ') ~= nil)
	]], "8\t2\n8\t2\n3\t4\ntrue")
end)

-- ============================================================================
-- Sizeof, type and display
-- ============================================================================

test.it("sizeof and type work on aggregate ctypes and cdata", function()
	both([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i16, 3)
		local U = ffi.union({ { 'i', ffi.i32 }, { 'd', ffi.f64 } })
		print(ffi.sizeof(A), ffi.sizeof(A()), ffi.sizeof(U), ffi.sizeof(U()))
		print(type(A), type(U), type(A()), type(U()))
		print(tostring(A()):match('^cdata<array>: ') ~= nil,
		      tostring(U()):match('^cdata<union>: ') ~= nil)
	]], "6\t6\t8\t8\ncdata\tcdata\tcdata\tcdata\ntrue\ttrue")
end)

test.it("array and union cdata decay to their storage address", function()
	both([[
		local ffi = require('ffi')
		local bytes = ffi.arraytype(ffi.u8, 4)('abc')
		local p = ffi.cast(ffi.ptr(ffi.u8), bytes)
		print(p[0], p[1], p[2], p[3])
		local U = ffi.union({ { 'i', ffi.i32 } })
		local u = U()
		u.i = 0
		local q = ffi.cast(ffi.ptr(ffi.u8), u)
		q[0] = 65
		q[1] = 66
		print(q[0], q[1])
	]], "97\t98\t99\t0\n65\t66")
end)

nativeIt("F_STR and F_PTR arguments accept array/union cdata by address", function()
	both([[
		local ffi = require('ffi')
		local lib = ffi.lib('c', {
			strlen = ffi.fn({ ffi.str }, ffi.u64),
			memset = ffi.fn({ ffi.ptr, ffi.i32, ffi.u64 }, ffi.ptr),
		})
		local bytes = ffi.arraytype(ffi.u8, 4)('abc')
		print(tostring(lib.strlen(bytes)))
		local U = ffi.union({ { 'i', ffi.i32 } })
		local u = U()
		u.i = 0
		lib.memset(u, 65, 4)
		local p = ffi.cast(ffi.ptr(ffi.u8), u)
		print(p[0], p[1], p[2], p[3])
	]], "3\n65\t65\t65\t65")
end)

-- ============================================================================
-- Hot loops: the same semantics from compiled code
-- ============================================================================

test.it("array indexing and field access agree in a hot compiled loop", function()
	both([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 8)({ 1, 2, 3, 4, 5, 6, 7, 8 })
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local B = ffi.arraytype(P, 4)
		local b = B()
		local function sum(a, n)
			local s = 0
			for i = 0, n - 1 do s = s + a[i] end
			return s
		end
		local function bump(u, n)
			for _ = 1, n do u.i = u.i + 1 end
			return u.i
		end
		for i = 0, 3 do
			b[i].x = i
			b[i].y = i * 2
		end
		print(sum(A, 8))
		print(b[0].x, b[3].x, b[3].y)
		print(bump(ffi.union({ { 'i', ffi.i32 } })(), 100))
	]], "36\n0\t3\t6\n100")
end)

-- ============================================================================
-- Rejected forms are loud
-- ============================================================================

test.it("a missing count is a VLA and is rejected in this slice", function()
	both([[
		local ffi = require('ffi')
		print(select(2, pcall(function() return ffi.arraytype(ffi.i32) end)))
		print(select(2, pcall(function() return ffi.arraytype(ffi.i32, -1) end)))
		print(select(2, pcall(function() return ffi.arraytype(4, 4) end)))
		print(select(2, pcall(function() return ffi.arraytype(ffi.void, 4) end)))
	]], "ffi.arraytype expects an element count\n" ..
		"ffi.arraytype: a negative element count\n" ..
		"ffi: a type must be a ctype (ffi.u64, ffi.ptr, ...)\n" ..
		"ffi.arraytype: an array element type must be a C object type")
end)
