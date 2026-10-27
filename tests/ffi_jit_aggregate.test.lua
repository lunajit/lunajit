-- JIT fast paths for cdata fixed-array and refined-pointer scalar elements,
-- plus correctness coverage for struct/union fields and array-of-struct
-- access (those fields still use the runtime helper).
--
-- Every case runs pinned to the interpreter and again with a one-call hot
-- threshold (and the profile report, which proves machine code ran), then the
-- two outputs must agree.  The guards are checked explicitly too: a wrong key
-- kind, a nil key, a fractional array index, a numeric key on a struct and an
-- aggregate element all have to fall back to the interpreter helper and keep
-- its exact result or error message.  The 64-bit cases compare payload bytes,
-- never tonumber(), so a lost low bit cannot hide behind a rounded double.
--
-- Nothing here asserts a machine-code byte sequence: the paths may be
-- reorganized, only their observable behavior is a contract.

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

---@param src string
---@param env? table<string, string>
---@return string stdout  stdout minus the trailing newline
---@return string stderr
local function run(src, env)
	local code, stdout, stderr = process.exec(VM, { "-" }, {
		stdin = bytecode(src),
		env = env or {},
	})
	if code ~= 0 then error("vm failed: " .. tostring(stderr)) end
	return ((stdout or ""):gsub("\n$", "")), stderr or ""
end

--- The interpreter alone, with LJ_NOJIT set.  Any value disables the JIT.
local function runInterp(src)
	return (run(src, { LJ_NOJIT = "1" }))
end

--- The JIT, hot on the first call, with the profile report that proves the
--- machine code ran.
---@return string stdout
---@return string stderr
local function runJit(src)
	return run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
end

-- The JIT in this tree is x86-64 only.  Probe the VM, not the build host.
local vmArch = (function()
	local ok, value = pcall(runInterp, "local ffi = require('ffi') print(ffi.arch)")
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local x64It = test.skipIf(vmArch ~= "x86_64")

--- Interpreter and JIT must agree, and the JIT must actually have compiled
--- something (`regions compiled: N` or `machine-code calls: N` in the profile).
---@param src string
---@return string  the shared output
local function agree(src)
	local interpreted = runInterp(src)
	local compiled, stderr = runJit(src)
	test.equal(compiled, interpreted)
	test.truthy(
		stderr:match("machine%-code calls: [1-9]")
			or stderr:match("regions compiled: [1-9]"),
		"the JIT compiled or ran no machine code; stderr:\n" .. stderr)
	return interpreted
end

-- ============================================================================
-- Fixed arrays: scalar reads and writes for every scalar element class
-- ============================================================================

x64It("array element reads and writes keep every numeric scalar class", function()
	agree([[
		local ffi = require('ffi')

		local function spin(AT, seed, n)
			local a = AT()
			local s = 0
			for r = 1, 4000 do
				local i = r % n
				a[i] = (r * 37 + seed) % 113
				s = s + a[i]
			end
			local t = 0
			for i = 0, n - 1 do t = t + a[i] * (i + 1) end
			return s, t
		end

		print(spin(ffi.arraytype(ffi.u8, 8), 1, 8))
		print(spin(ffi.arraytype(ffi.i8, 8), 2, 8))
		print(spin(ffi.arraytype(ffi.u16, 8), 3, 8))
		print(spin(ffi.arraytype(ffi.i16, 8), 4, 8))
		print(spin(ffi.arraytype(ffi.u32, 8), 5, 8))
		print(spin(ffi.arraytype(ffi.i32, 8), 6, 8))
		print(spin(ffi.arraytype(ffi.f32, 8), 9, 9))
		print(spin(ffi.arraytype(ffi.f64, 8), 10, 11))
	]])
end)

x64It("bool elements round-trip through their byte representation", function()
	agree([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.bool, 8)
		local a = A()
		local c = 0
		for r = 1, 4000 do
			local i = r % 8
			a[i] = (r % 3 == 0)
			if a[i] then c = c + 1 end
		end
		-- A number store goes through the same conversion rules.
		for r = 1, 500 do a[r % 8] = r % 2 end
		print(c, type(a[0]), a[0], a[1])
	]])
end)

-- ============================================================================
-- Exact i64/u64 element reads
-- ============================================================================

x64It("i64/u64 array elements keep all 64 bits through the JIT", function()
	agree([[
		local ffi = require('ffi')
		local I = ffi.arraytype(ffi.i64, 4)
		local U = ffi.arraytype(ffi.u64, 4)
		local I2 = ffi.arraytype(ffi.i64, 4)
		local U2 = ffi.arraytype(ffi.u64, 4)
		local src_i, src_u = I(), U()
		local out_i, out_u = I2(), U2()

		-- These are exact cdata values: (1 << 63) + 1 and -1 have payloads a
		-- double cannot hold, and the low bit would vanish through tonumber().
		local iv = {
			(ffi.i64(1) << 63) + 1,        -- -2^63 + 1
			ffi.i64(-1),
			ffi.i64(0),
			(ffi.i64(1) << 62) + 12345,
		}
		local uv = {
			(ffi.u64(1) << 63) + 1,        -- 2^63 + 1
			ffi.u64(-1),                   -- 2^64 - 1
			ffi.u64(0),
			(ffi.u64(1) << 63) + 987654321,
		}
		for k = 0, 3 do src_i[k] = iv[k + 1] src_u[k] = uv[k + 1] end

		local x, y
		for r = 1, 4000 do
			local k = r % 4
			x = src_i[k]
			out_i[k] = x
			y = src_u[k]
			out_u[k] = y
		end

		local function payload(v)
			return ffi.cast(ffi.ptr(ffi.u8), ffi.addr(v) + 32)
		end
		local function same(a, b)
			local pa, pb = payload(a), payload(b)
			for n = 0, 7 do if pa[n] ~= pb[n] then return false end end
			return true
		end
		local ok = true
		for k = 0, 3 do
			ok = ok and same(out_i[k], iv[k + 1]) and same(out_u[k], uv[k + 1])
		end
		print(ok, type(x), tostring(x), tostring(y))
	]])
end)

-- ============================================================================
-- Pointers: pointer elements and pointer indexing
-- ============================================================================

x64It("pointer elements keep their pointee type and index in the JIT", function()
	agree([[
		local ffi = require('ffi')
		local ints = ffi.arraytype(ffi.i32, 4)({ 10, 20, 30, 40 })
		local PA = ffi.arraytype(ffi.ptr(ffi.i32), 2)
		local pa = PA()
		pa[0] = ffi.cast(ffi.ptr(ffi.i32), ints)
		pa[1] = ffi.cast(ffi.ptr(ffi.i32), ints)

		local s, p = 0
		for r = 1, 4000 do
			local i = r % 2
			p = pa[i]         -- element read: must keep ptr(i32), not ptr
			s = s + p[i]      -- pointer indexing with a variable index
		end
		print(s, type(p))

		local q = ffi.cast(ffi.ptr(ffi.i32), ints)
		local t = 0
		for r = 1, 4000 do t = t + q[r % 4] end
		print(t)
	]])
end)

-- ============================================================================
-- Array of struct, union fields, owned and reference structs
-- ============================================================================

x64It("array-of-struct fields read and write through the helper", function()
	agree([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local PA = ffi.arraytype(P, 8)
		local a = PA()

		local s = 0
		for r = 1, 4000 do
			local i = r % 8
			a[i].x = r % 97
			a[i].y = r % 89
			s = s + a[i].x + a[i].y
		end
		local t = 0
		for r = 1, 4000 do local i = r % 8; t = t + a[i].x + a[i].y end
		print(s, t)
	]])
end)

x64It("union fields read and write, and their aliases stay consistent", function()
	agree([[
		local ffi = require('ffi')
		local U = ffi.union({ { 'i', ffi.u32 }, { 'f', ffi.f32 },
		                      { 'd', ffi.f64 }, { 'p', ffi.ptr(ffi.i32) } })
		local u = U()
		local s = 0
		for r = 1, 4000 do
			u.i = r % 251
			s = s + u.i
		end
		u.d = 1.5
		print(s, type(u.i), u.d)
	]])
end)

x64It("owned and reference struct fields stay correct", function()
	agree([[
		local ffi = require('ffi')
		local S = ffi.struct({ { 'a', ffi.i32 }, { 'd', ffi.f64 } })
		local o = S()
		local s = 0
		for r = 1, 4000 do
			o.a = r % 101
			o.d = (r % 10) * 0.5
			s = s + o.a + o.d
		end
		print(s, type(o))

		local A = ffi.arraytype(S, 4)
		local a = A()
		local ref = a[1]
		local rs = 0
		for r = 1, 4000 do
			ref.a = r % 77
			rs = rs + ref.a + a[0].d
		end
		print(rs, type(ref))

		local Inner = ffi.struct({ { 'v', ffi.i32 } })
		local Outer = ffi.struct({ { 'inner', Inner }, { 'tag', ffi.i32 } })
		local out = Outer()
		local ns = 0
		for r = 1, 4000 do
			out.inner.v = r % 55
			ns = ns + out.inner.v + out.tag
		end
		print(ns)
	]])
end)

-- ============================================================================
-- Guard fallbacks: wrong key kind, nil, fractional index, wrong ctype,
-- aggregate element
-- ============================================================================

x64It("bad keys and receivers fall back to the interpreter's exact errors", function()
	agree([[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 4)()
		local function get(a, k) return a[k] end
		local function put(a, k, v) a[k] = v end

		local lastGet, lastPut
		for n = 1, 40 do
			local ok, e = pcall(get, A, nil)
			lastGet = tostring(e)
			local ok2, e2 = pcall(put, A, nil, 1)
			lastPut = tostring(e2)
		end

		local S = ffi.struct({ { 'x', ffi.i32 } })()
		print(lastGet, lastPut)
		print(select(2, pcall(get, S, 0)))          -- numeric key on a struct
		print(select(2, pcall(get, A, 1.5)))        -- fractional array index
		print(select(2, pcall(get, A, {})))         -- non-numeric key
		print(select(2, pcall(get, A, 'x')))        -- string key on an array
	]])
end)

x64It("an aggregate element yields a usable reference after an intervening op", function()
	agree([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 } })
		local PA = ffi.arraytype(P, 4)
		local a = PA()
		for i = 0, 3 do a[i].x = i * 10 end

		-- A global assignment sits between the element GETTAB and the field
		-- GETFIELD, so the element reference is materialized and the field
		-- read follows it.
		R = nil
		local s = 0
		for r = 1, 2000 do
			R = a[r % 4]
			s = s + R.x
		end
		print(type(R), R.x, s)
	]])
end)

-- ============================================================================
-- Ordinary table and string access is unchanged
-- ============================================================================

x64It("table and string indexing keep working next to the cdata paths", function()
	agree([[
		local t = {}
		for i = 1, 64 do t[i] = i * 3 end
		local o = { x = 5, y = 7 }
		local s, q, n = 0, 0, 0
		local str = 'abcdefgh'
		for r = 1, 4000 do
			s = s + t[(r % 64) + 1]
			q = q + o.x + o.y
			n = n + #str
		end
		print(s, q, n, #str, str:byte(1))
	]])
end)

-- ============================================================================
-- The paths are type-directed: a scalar array does not misread an aggregate
-- array and vice versa.
-- ============================================================================

x64It("mixed scalar and aggregate arrays keep their own element semantics", function()
	agree([[
		local ffi = require('ffi')
		local P = ffi.struct({ { 'x', ffi.i32 }, { 'y', ffi.i32 } })
		local ints = ffi.arraytype(ffi.i32, 4)()
		local pairs = ffi.arraytype(P, 4)()
		for i = 0, 3 do
			ints[i] = i * 2
			pairs[i].x = i * 3
			pairs[i].y = i * 5
		end
		local s, t = 0, 0
		for r = 1, 4000 do
			local i = r % 4
			s = s + ints[i]
			t = t + pairs[i].x + pairs[i].y
		end
		print(s, t, ffi.sizeof(ints), ffi.sizeof(pairs))
	]])
end)

x64It("integer-cdata indices index arrays and pointers exactly", function()
	agree([==[
		local ffi = require('ffi')
		local A = ffi.arraytype(ffi.i32, 4)
		local a = A()
		for i = 0, 3 do a[i] = (i + 1) * 11 end

		local keys = {
			ffi.i64(0), ffi.i64(1), ffi.u32(2), ffi.i16(3),
		}
		local s = 0
		for r = 1, 4000 do
			local k = keys[(r % 4) + 1]
			s = s + a[k]
		end
		print(s)

		local p = ffi.cast(ffi.ptr(ffi.i32), a)
		local t = 0
		for r = 1, 4000 do
			local k = keys[(r % 4) + 1]
			t = t + p[k]
		end
		print(t)

		-- A negative integer cdata is a valid pointer offset (no bounds
		-- check), exactly like the interpreter.
		local q = ffi.cast(ffi.ptr(ffi.i32), a) + 2
		print(q[ffi.i64(-2)], q[ffi.i64(-1)], q[ffi.i64(0)])
	]==])
end)
