-- Exact 64-bit FFI scalars in the VM: construction, casts, arithmetic,
-- comparisons, display and the foreign-call boundary.
--
-- Every assertion here is about the exact 64-bit payload.  i64/u64 never pass
-- through a double except in tonumber(), which is the documented lossy
-- conversion.  `tostring` is the lj display policy: a plain decimal number with
-- no LL/ULL suffix, never LuaJIT's spelling.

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

--- Runs `expr` through print() so multiple results are visible.  A multi-line
--- body is already a chunk (it owns its print calls), so it runs as-is.
---@param expr string
---@param prelude? string
---@return string
local function p(expr, prelude)
	if expr:find("\n", 1, true) then return out((prelude or "") .. expr) end
	return out((prelude or "") .. " print(" .. expr .. ")")
end

-- The libc calls below need real symbols; wasm's static registry may not carry
-- strtoull/llabs.  Probe the VM, not the build host.
local vmArch = (function()
	local ok, value = pcall(p, "ffi.arch", "local ffi = require('ffi')")
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local nativeIt = test.skipIf(vmArch == "wasm32")

local FFI = "local ffi = require('ffi') "

-- ============================================================================
-- Construction, casts and display
-- ============================================================================

test.it("u64 stores the full unsigned range exactly", function()
	test.equal(p("tostring(ffi.u64(0)), tostring(ffi.u64(-1)), type(ffi.u64(-1))", FFI),
		"0\t18446744073709551615\tcdata")
	-- 2^63 is the smallest value a signed double conversion cannot represent
	-- as a positive integer; it must survive construction and reading.
	test.equal(p("tostring(ffi.u64(-9223372036854775808))", FFI), "9223372036854775808")
end)

test.it("i64 stores the full signed range exactly", function()
	test.equal(p("tostring(ffi.i64(0)), tostring(ffi.i64(-1)), tostring(ffi.i64(-9223372036854775808))", FFI),
		"0\t-1\t-9223372036854775808")
	test.equal(p("tostring((ffi.i64(1) << 63) - 1)", FFI), "9223372036854775807")
end)

test.it("2^53 and 2^53+1 are distinguishable", function()
	-- 2^53 is the last integer a double represents exactly with unit spacing.
	test.equal(p([[
		local a = ffi.u64(9007199254740992)
		local b = a + 1
		print(tostring(b), b == a, b > a, b == (a + 1))
	]], FFI), "9007199254740993\tfalse\ttrue\ttrue")
end)

test.it("integer constructors parse strings exactly", function()
	test.equal(p([[
		print(tostring(ffi.u64("9007199254740993")))
		print(tostring(ffi.i64("-9223372036854775807")))
		print(tostring(ffi.cast(ffi.u64, "0xffffffffffffffff")))
	]], FFI), "9007199254740993\n-9223372036854775807\n18446744073709551615")
end)

test.it("casts preserve all 64 bits and reinterpret sign", function()
	test.equal(p([[
		local u = ffi.u64(-1)
		local i = ffi.cast(ffi.i64, u)
		local back = ffi.cast(ffi.u64, i)
		print(tostring(i), tostring(back), back == u)
	]], FFI), "-1\t18446744073709551615\ttrue")
	test.equal(p([[
		local v = (ffi.u64(1) << 63) + 1
		print(tostring(ffi.cast(ffi.i64, v)))
	]], FFI), "-9223372036854775807")
end)

test.it("struct fields store and load i64/u64 exactly", function()
	test.equal(out([[
		local ffi = require('ffi')
		local S = ffi.struct({ { 'v', ffi.u64 }, { 'w', ffi.i64 } })
		local s = S()
		s.v = (ffi.u64(1) << 63) + 1
		s.w = (ffi.i64(1) << 63) + 1
		print(type(s.v), tostring(s.v), type(s.w), tostring(s.w))
	]], ""), "cdata\t9223372036854775809\tcdata\t-9223372036854775807")
end)

test.it("tostring is exact decimal with no suffix for every numeric FFI value", function()
	test.equal(p([[
		print(tostring(ffi.u64(-1)))
		print(tostring(ffi.i64(-1)))
		print(tostring(ffi.i32(-7)), tostring(ffi.u32(4294967295)))
		print(tostring(ffi.u64(9007199254740992) + 1))
	]], FFI), "18446744073709551615\n-1\n-7\t4294967295\n9007199254740993")
	-- No LuaJIT-style "LL"/"ULL" spelling may leak into the display.
	test.equal(p("tostring(ffi.u64(-1)):find('LL') == nil and tostring(ffi.u64(-1)):find('ULL') == nil", FFI),
		"true")
end)

test.it("ffi.gc rejects numeric scalars, as LuaJIT does", function()
	test.equal(p("select(2, pcall(ffi.gc, ffi.u64(1), function() end))", FFI),
		"ffi.gc: invalid C type")
end)

test.it("tonumber is the explicit lossy conversion", function()
	test.equal(p([[
		local a = ffi.u64(9007199254740992)
		local b = a + 1
		print(tonumber(b) == tonumber(a), tostring(b))
	]], FFI), "true\t9007199254740993")
	test.equal(p("tonumber(ffi.i64(-1)), tonumber(ffi.u64(42))", FFI), "-1\t42")
end)

-- ============================================================================
-- Arithmetic: sticky 64-bit
-- ============================================================================

test.it("narrow cdata promotes to int64 before arithmetic", function()
	test.equal(p("tostring(ffi.u32(4294967295) + 1)", FFI), "4294967296")
	test.equal(p("tostring(ffi.i32(-2147483648) - 1)", FFI), "-2147483649")
	test.equal(p("tostring(ffi.i8(127) + ffi.i8(1))", FFI), "128")
end)

test.it("either u64 operand makes the result unsigned", function()
	test.equal(p([[
		print(tostring(ffi.i64(-1) + ffi.u64(2)))
		print(tostring(ffi.u64(-1) + 1))
		print(tostring(ffi.u64(-1) + ffi.i64(2)))
	]], FFI), "1\n0\n1")
end)

test.it("signed arithmetic wraps at 64 bits", function()
	test.equal(p([[
		print(tostring(((ffi.i64(1) << 63) - 1) + 1))
		print(tostring((ffi.i64(1) << 63) - 1))
		print(tostring(ffi.i64(-1) * 2))
	]], FFI), "-9223372036854775808\n9223372036854775807\n-2")
end)

test.it("unsigned division and modulo are exact", function()
	test.equal(p([[
		print(tostring(ffi.u64(-1) / ffi.u64(2)))
		print(tostring(ffi.u64(-1) % ffi.u64(2)))
		print(tostring(ffi.i64(-7) / ffi.i64(2)))
		print(tostring(ffi.i64(-7) % ffi.i64(2)))
	]], FFI), "9223372036854775807\n1\n-3\n-1")
end)

test.it("division by zero and integer power follow the cdata rules", function()
	test.equal(p([[
		print(tostring(ffi.i64(5) / ffi.i64(0)))
		print(tostring(ffi.u64(5) % ffi.u64(0)))
		print(tostring(ffi.i64(2) ^ ffi.i64(63)))
		print(tostring(ffi.u64(2) ^ ffi.u64(64)))
	]], FFI), "-9223372036854775808\n9223372036854775808\n-9223372036854775808\n0")
end)

test.it("float cdata arithmetic keeps its double path", function()
	test.equal(p("tostring(ffi.f64(1.5) + 1), tostring(ffi.f32(0.5) + 0.25)", FFI), "2.5\t0.75")
end)

-- ============================================================================
-- Bitwise operations
-- ============================================================================

test.it("64-bit shifts keep every bit", function()
	test.equal(p([[
		print(tostring(ffi.u64(1) << 63))
		print(tostring(ffi.i64(1) << 63))
		print(tostring(ffi.u64(-1) >> ffi.u64(63)))
		print(tostring(ffi.i64(-8) ~>> 1))
	]], FFI), "9223372036854775808\n-9223372036854775808\n1\n-4")
end)

test.it("bitwise ops are 64-bit and follow the unsigned rule", function()
	test.equal(p([[
		print(tostring(~ffi.u64(0)))
		print(tostring(~ffi.u32(0)))
		print(tostring(ffi.i64(-1) & ffi.u64(255)))
		print(tostring(ffi.i64(-1) | ffi.u64(1)))
	]], FFI), "18446744073709551615\n-1\n255\n18446744073709551615")
end)

-- ============================================================================
-- Comparisons
-- ============================================================================

test.it("comparisons are exact and unsigned when either side is u64", function()
	test.equal(p([[
		local a = ffi.u64(9007199254740992)
		print(a + 1 == a + 1, a + 1 == a, a + 1 > a)
		print(ffi.u64(-1) > ffi.i64(1), ffi.i64(-1) < ffi.u64(1))
		print(ffi.i64(-1) == ffi.u64(-1))
	]], FFI), "true\tfalse\ttrue\ntrue\tfalse\ntrue")
end)

test.it("equality with a Lua number compares the exact payload", function()
	test.equal(p([[
		local b = ffi.u64(9007199254740992) + 1
		print(b == 9007199254740992, b == 9007199254740993)
		print(ffi.i64(-1) == -1, ffi.u64(-1) == -1)
	]], FFI), "false\tfalse\ntrue\ttrue")
end)

-- ============================================================================
-- Foreign calls: exact marshal and exact returns
-- ============================================================================

nativeIt("an F_U64 return is an exact u64 cdata", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', {
			strtoull = ffi.fn({ ffi.str, ffi.ptr, ffi.i32 }, ffi.u64),
		})
		local max = libc.strtoull("18446744073709551615", nil, 10)
		local hi  = libc.strtoull("9223372036854775809", nil, 10)
		print(type(max), tostring(max), max == ffi.u64(-1))
		print(tostring(hi), hi == (ffi.u64(1) << 63) + 1)
	]], ""), "cdata\t18446744073709551615\ttrue\n9223372036854775809\ttrue")
end)

nativeIt("an F_I64 return is an exact i64 cdata", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', {
			strtoll = ffi.fn({ ffi.str, ffi.ptr, ffi.i32 }, ffi.i64),
		})
		local low = libc.strtoll("-9223372036854775807", nil, 10)
		print(type(low), tostring(low))
		print(low == (ffi.i64(1) << 63) + 1)
	]], ""), "cdata\t-9223372036854775807\ntrue")
end)

nativeIt("an i64 argument marshals all 64 bits", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', {
			llabs = ffi.fn({ ffi.i64 }, ffi.i64),
		})
		local low = (ffi.i64(1) << 63) + 1        -- -2^63 + 1
		local mag = libc.llabs(low)
		print(type(mag), tostring(mag))
		print(mag == (ffi.i64(1) << 63) - 1)       -- 2^63 - 1
	]], ""), "cdata\t9223372036854775807\ntrue")
end)

nativeIt("F_INT stays a Lua number", function()
	test.equal(p("type(libc.abs(-42)), libc.abs(-42)",
		"local ffi = require('ffi') local libc = ffi.lib('c', { abs = ffi.fn({ ffi.i32 }, ffi.i32) }) "),
		"number\t42")
end)
