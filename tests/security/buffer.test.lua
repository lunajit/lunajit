-- P0-4 / P1-8: buffer state and ffi byte lengths must fail closed.
--
-- `string.buffer` used to keep the allocation, the pointer and the used length
-- in plain table fields, so a Lua assignment could aim memcpy outside the
-- block.  These children run with a deadline: a regression that corrupts the
-- heap or hangs is a test failure, not a suite hang.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

--- Compiles and runs `src`, returning stdout without the final newline.  A
--- non-zero exit (including a signal or the timeout) fails the test.
---@param src string
---@return string
local function out(src)
	local proto = compile(parse(lex(src, "<security>"), "<security>"))
	local code, stdout, stderr = process.exec("timeout", { "5", VM, "-" },
		{ stdin = proto:bytecode() })
	if code ~= 0 then
		error("vm failed (exit " .. tostring(code) .. "): " .. tostring(stderr))
	end
	return ((stdout or ""):gsub("\n$", ""))
end

-- ============================================================================
-- Buffer: valid API
-- ============================================================================

test.it("buffer operations still work after tamper hardening", function()
	test.equal(out([[
		local b = string.buffer.new(4)
		b:put("ab", 12):putRange("XYZ", 2, 3)
		print(b:len(), b:tostring(), #b)
		b:reset():put(("q"):rep(100))
		print(b:len(), b:tostring() == ("q"):rep(100))
		print(string.rep("ab", 3, "-"), string.reverse("abc"), string.upper("aBc"))
		print(string.gsub("hello world", "%w+", "x"))
		print(table.concat({"a", "b", "c"}, "-"))
	]]), table.concat({
		"6\tab12YZ\t6",
		"100\ttrue",
		"ab-ab-ab\tcba\tABC",
		"x x\t2",
		"a-b-c",
	}, "\n"))
end)

test.it("buffer growth from zero and reserve remain valid", function()
	test.equal(out([[
		local b = string.buffer.new(0)
		b:reserve(20)
		b:put(("x"):rep(20))
		print(b:len(), b:tostring() == ("x"):rep(20))
		local c = string.buffer.new(8)
		c.length = 3
		print(c:len())
		c.length = 8
		print(c:len())
		local d = string.buffer.new(0):putRange("abcdef", 2, 4)
		print(d:len(), d:tostring())
	]]), table.concat({
		"20\ttrue",
		"3",
		"8",
		"3\tbcd",
	}, "\n"))
end)

test.it("buffer.new rejects negative, NaN, fractional and huge sizes", function()
	test.equal(out([[
		print(pcall(string.buffer.new, 0/0))
		print(pcall(string.buffer.new, -1))
		print(pcall(string.buffer.new, 1.5))
		print(pcall(string.buffer.new, 1e12))
	]]), table.concat({
		"false\tbuffer: size out of bounds",
		"false\tbuffer: size out of bounds",
		"false\tbuffer: size out of bounds",
		"false\tbuffer: size out of bounds",
	}, "\n"))
end)

-- ============================================================================
-- P0-4: forged fields cannot reach the allocation
-- ============================================================================

test.it("a negative length is rejected and cannot move the write cursor", function()
	test.equal(out([[
		local b = string.buffer.new(16)
		print(pcall(function() b.length = -8 end))
		b:put(("A"):rep(16))
		print(b:len(), #b, #b:tostring(), b:tostring() == ("A"):rep(16))
		local c = string.buffer.new(16)
		rawset(c, "length", -8)
		c:put(("B"):rep(16))
		print(c:len(), #c, #c:tostring(), c:tostring() == ("B"):rep(16))
	]]), table.concat({
		"false\tbuffer: length must be an integer within the allocation",
		"16\t16\t16\ttrue",
		"16\t16\t16\ttrue",
	}, "\n"))
end)

test.it("a forged capacity cannot outgrow the real allocation", function()
	test.equal(out([[
		local c = string.buffer.new(8)
		print(pcall(function() c.capacity = 1000000 end))
		c:put(("C"):rep(100))
		print(c:len(), #c:tostring(), c:tostring() == ("C"):rep(100))
		local d = string.buffer.new(8)
		print(pcall(function() d.pointer = nil end))
		print(pcall(function() d.address = 0 end))
		local e = string.buffer.new(8)
		rawset(e, "capacity", 1000000)
		rawset(e, "pointer", 0)
		rawset(e, "address", 0)
		e:put(("E"):rep(100))
		print(e:len(), e:tostring() == ("E"):rep(100), tostring(e) == ("E"):rep(100))
	]]), table.concat({
		"false\tbuffer: capacity is read-only",
		"100\t100\ttrue",
		"false\tbuffer: pointer is read-only",
		"false\tbuffer: address is read-only",
		"100\ttrue\ttrue",
	}, "\n"))
end)

test.it("NaN, fractional and huge lengths are rejected", function()
	test.equal(out([[
		local b = string.buffer.new(8)
		print(pcall(function() b.length = 0/0 end))
		print(pcall(function() b.length = 1.5 end))
		print(pcall(function() b.length = 1e12 end))
		print(b:len())
		print(pcall(function() b.length = 9 end))
		print(pcall(function() b:reserve(0/0) end))
		print(pcall(function() b:reserve(1.5) end))
		print(pcall(function() b:reserve(1e12) end))
		b:reserve(-5)
		b.length = 8
		print(b:len())
	]]), table.concat({
		"false\tbuffer: length must be an integer within the allocation",
		"false\tbuffer: length must be an integer within the allocation",
		"false\tbuffer: length must be an integer within the allocation",
		"0",
		"false\tbuffer: length must be an integer within the allocation",
		"false\tbuffer: reserve count out of bounds",
		"false\tbuffer: reserve count out of bounds",
		"false\tbuffer: reserve count out of bounds",
		"8",
	}, "\n"))
end)

-- ============================================================================
-- P1-8: ffi lengths fail closed
-- ============================================================================

test.it("ffi.string rejects negative, NaN, fractional and huge lengths", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', { malloc = ffi.fn({ ffi.u64 }, ffi.ptr), free = ffi.fn({ ffi.ptr }, ffi.void) })
		local p = libc.malloc(32)
		local nan = 0/0
		print(pcall(function() return ffi.string(p, -1) end))
		print(pcall(function() return ffi.string(p, nan) end))
		print(pcall(function() return ffi.string(p, 1.5) end))
		print(pcall(function() return ffi.string(p, 2^32) end))
		libc.free(p)
	]]), table.concat({
		"false\tffi.string expects a length",
		"false\tffi.string expects a length",
		"false\tffi.string expects a length",
		"false\tffi.string expects a length",
	}, "\n"))
end)

test.it("ffi.copy and ffi.fill reject invalid lengths and fill bytes", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', { malloc = ffi.fn({ ffi.u64 }, ffi.ptr), free = ffi.fn({ ffi.ptr }, ffi.void) })
		local p = libc.malloc(32)
		local nan = 0/0
		print(pcall(function() return ffi.copy(p, 'x', -1) end))
		print(pcall(function() return ffi.copy(p, 'x', 1.5) end))
		print(pcall(function() return ffi.fill(p, -1) end))
		print(pcall(function() return ffi.fill(p, 2^40) end))
		print(pcall(function() return ffi.fill(p, 4, nan) end))
		libc.free(p)
	]]), table.concat({
		"false\tffi.copy expects a length",
		"false\tffi.copy expects a length",
		"false\tffi.fill expects a length",
		"false\tffi.fill expects a length",
		"false\tffi.fill expects a byte",
	}, "\n"))
end)

-- ============================================================================
-- Sustained growth under the JIT
-- ============================================================================

test.it("sustained growth keeps the realloc pointer current", function()
	test.equal(out([[
		local b = string.buffer.new(4)
		for i = 1, 2000 do b:put("ab") end
		print(b:len(), b:tostring() == ("ab"):rep(2000))
		local text, count = string.rep("ab", 2000):gsub("a", "[%0]")
		print(#text, count, text:sub(1, 12), text:sub(-12))
	]]), table.concat({
		"4000\ttrue",
		"8000\t2000\t[a]b[a]b[a]b\t[a]b[a]b[a]b",
	}, "\n"))
end)

test.it("valid ffi.byte operations are unchanged", function()
	test.equal(out([[
		local ffi = require('ffi')
		local libc = ffi.lib('c', { malloc = ffi.fn({ ffi.u64 }, ffi.ptr), free = ffi.fn({ ffi.ptr }, ffi.void) })
		local p = libc.malloc(8)
		ffi.copy(p, 'hello', 5)
		print(ffi.string(p, 5))
		ffi.fill(p, 3, 65)
		print(ffi.string(p, 5))
		ffi.fill(p, 8)
		print(ffi.string(p, 8):byte(1, 8))
		libc.free(p)
	]]), table.concat({
		"hello",
		"AAAlo",
		"0\t0\t0\t0\t0\t0\t0\t0",
	}, "\n"))
end)
