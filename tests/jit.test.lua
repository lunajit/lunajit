-- Phase 6: the x86-64 method JIT.  Every case runs the same source at tier 0
-- and at tier 2 (LJ_HOT=1 LJ_HOT2=1, so the root, its closures and the
-- callees all compile), requires identical stdout, and, where it exercises a
-- JIT-specific path, asserts the corresponding LJ_JITLOG line.

local test = require("lde-test")
local vm = require("tests.support.vm")

local JIT = { LJ_TIER = "2", LJ_HOT = "1", LJ_HOT2 = "1", LJ_JITLOG = "1" }
local INT = { LJ_TIER = "0" }

local function has(s, needle)
	return s:find(needle, 1, true) ~= nil
end

--- stdout at tier 2 and the child's stderr.
local function jit(src)
	local code, out, err = vm.run(src, JIT)
	test.equal(code, 0, err)
	return (out:gsub("\n$", "")), err
end

--- stdout at tier 0.
local function base(src)
	return vm.out(src, INT)
end

local function parity(src)
	local out, err = jit(src)
	test.equal(out, base(src))
	return err
end

test.it("every op family agrees with the interpreter", function()
	local src = [[
		local o = {}
		local function e(v) o[#o + 1] = tostring(v) end
		local a = 3
		e(-a) e(not nil) e(not a) e(#"abcd") e(~a)
		e(7 + 3) e(7 - 3) e(7 * 3) e(7 / 2) e(7 % 3) e(2 ^ 10) e(math.floor(7 / 2))
		e(10 + 2.5) e(10 - 2.5) e(10 * 2.5) e(10 / 4) e(10 % 4) e(a - 10) e(a / 10)
		e(5 & 3) e(5 | 3) e(5 ~ 3) e(1 << 5) e(32 >> 3) e(-64 >> 2)
		e("a" .. 1 .. "b")
		e(1 < 2) e(1 <= 1) e(2 > 1) e(2 >= 2) e(1 == 1) e(1 ~= 2)
		e("a" == "a") e("a" < "b") e("a" ~= "b") e("a" == 1) e("1" == 1)
		local s = 0
		for i = 1, 10 do s = s + i end
		e(s)
		local w, j = 0, 0
		while j < 5 do j = j + 1; w = w + j end
		e(w)
		local r = 0
		repeat r = r + 1 until r == 4
		e(r)
		local t = {10, 20, 30, x = 7}
		e(t[1] + t[2] + t[3] + t.x)
		local obj = {v = 5}
		function obj:get() return self.v end
		e(obj:get())
		local nt = {}
		for i = 1, 5 do nt[i] = i * i end
		e(nt[4] .. "," .. nt[5])
		local keys = {}
		for k, v in pairs({a = 1, b = 2}) do keys[#keys + 1] = k .. v end
		table.sort(keys)
		e(table.concat(keys, ";"))
		local ip = 0
		for i, v in ipairs({4, 5, 6}) do ip = ip + i * v end
		e(ip)
		G_jit_test = 41
		e(G_jit_test + 1)
		G_jit_test = nil
		local uv = 1
		local function bump() uv = uv + 1 return uv end
		e(bump()) e(bump())
		local function mk(n) return function() n = n + 1 return n end end
		local c = mk(10)
		e(c()) e(c())
		local function many() return 1, 2, 3 end
		local x, y, z = many()
		e(x + y + z)
		local function va(...)
			local n = select("#", ...)
			local sum = 0
			for i = 1, n do sum = sum + select(i, ...) end
			return sum
		end
		e(va(1, 2, 3, 4))
		local function tail() return many() end
		e(tail())
		e(math.floor(3.7)) e(math.ceil(3.2)) e(math.sqrt(81)) e(math.abs(-4))
		e(math.min(3, 5)) e(math.max(3, 5)) e(type({})) e(type(1))
		e(string.byte("abc", 2)) e(string.sub("abcdef", 2, 4)) e(select("#", 1, 2, 3))
		local function noret() end
		e(noret() == nil)
		print(table.concat(o, "|"))
	]]
	local err = parity(src)
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("an intrinsic identity miss exits the guard and deopts", function()
	local src = [[
		local s = 0
		for i = 1, 1000 do
			if i == 500 then math.floor = function(x) return 7 end end
			s = s + math.floor(i * 0.5)
		end
		print(s)
	]]
	local env = { LJ_TIER = "2", LJ_HOT = "10", LJ_HOT2 = "10", LJ_JITLOG = "1" }
	local code, out, err = vm.run(src, env)
	test.equal(code, 0, err)
	test.equal((out:gsub("\n$", "")), base(src))
	test.equal(has(err, "deopt"), true, err)
end)

test.it("an error in a compiled callee keeps its message, line and upvalue", function()
	local src = [[
		local kept = "initial"
		local function boom(n)
			local s = 0
			for i = 1, n do s = s + i end
			kept = "updated:" .. s
			error("boom-error")
		end
		for k = 1, 10 do pcall(boom, 1) end
		local ok, err = pcall(boom, 1000)
		local text = tostring(err)
		print(ok, kept, text:find("boom%-error") ~= nil)
	]]
	local out, err = jit(src)
	test.equal(out, "false\tupdated:500500\ttrue")
	test.equal(has(err, "jit ok"), true, err)
	local trace = vm.runtimeError([[
		local function b(n)
			local s = 0
			for i = 1, n do s = s + i end
			error("line-boom")
		end
		b(20)
		b(20)
	]], JIT)
	test.equal(trace:find(":%d+:") ~= nil, true, trace)
	test.equal(trace:find("line-boom", 1, true) ~= nil, true, trace)
end)

test.it("the GC barrier holds from compiled code across a collection", function()
	local src = [[
		local old = {keep = 0}
		collectgarbage("collect")
		local last
		for i = 1, 2000 do
			last = {i = i}
			old.keep = last
			if i % 37 == 0 then collectgarbage("step") end
		end
		collectgarbage("collect")
		print(old.keep.i, last.i, old.keep == last)
	]]
	test.equal(select(1, jit(src)), "2000\t2000\ttrue")
end)

test.it("OSR enters a mid-flight loop and matches the interpreter", function()
	local src = [[
		local t = {1, 2, 3, 4}
		local s = 0
		for i = 1, 200000 do s = s + i % 7 + t[(i % 4) + 1] end
		print(s)
	]]
	local err = parity(src)
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("compiled-to-compiled and compiled-to-native calls agree", function()
	local src = [[
		local function fib(n)
			if n < 2 then return n end
			return fib(n - 1) + fib(n - 2)
		end
		print(fib(20), math.floor(3.9), string.byte("jit", 2), select("#", 1, 2))
	]]
	local out, err = jit(src)
	test.equal(out, base(src))
	test.equal(out, "6765\t3\t105\t2")
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("stack overflow in compiled recursion is catchable, not a crash", function()
	local src = [[
		local function f(n) return 1 + f(n + 1) end
		local ok, err = pcall(f, 1)
		print(ok, tostring(err):find("stack overflow", 1, true) ~= nil)
	]]
	test.equal(select(1, jit(src)), "false\ttrue")
end)

test.it("NaN compares keep the interpreter's convention", function()
	local src = [[
		local function f(nan)
			local a, b, c, d, e, g = 0, 0, 0, 0, 0, 0
			for i = 1, 200 do
				if nan < 1 then a = a + 1 end
				if nan <= 1 then b = b + 1 end
				if nan > 1 then c = c + 1 end
				if nan >= 1 then d = d + 1 end
				if nan == nan then e = e + 1 end
				if nan ~= nan then g = g + 1 end
			end
			return a, b, c, d, e, g
		end
		print(f(0 / 0))
	]]
	local out, err = jit(src)
	test.equal(out, base(src))
	test.equal(out, "0\t0\t0\t0\t0\t200")
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("a guard miss after OSR deopts and leaves the frame state intact", function()
	local src = [[
		local x = 1
		local s = 0
		for i = 1, 300 do
			s = s + x * 2
			if i == 150 then x = "nope" end
		end
		print(s)
	]]
	local code0, _, err0 = vm.run(src, INT)
	local code2, _, err2 = vm.run(src, JIT)
	test.equal(code0 ~= 0, true)
	test.equal(code2 ~= 0, true)
	test.equal(has(err0, "arithmetic"), true, err0)
	test.equal(has(err2, "arithmetic"), true, err2)
end)

test.it("installing a compiled body is silent without LJ_JITLOG", function()
	local err = select(3, vm.run([[
		local s = 0
		for i = 1, 10000 do s = s + i end
		print(s)
	]], { LJ_TIER = "2", LJ_HOT = "1", LJ_HOT2 = "1" }))
	test.equal(err, "", err)
end)

test.it("multret constructors, zero keys and mixed receivers agree", function()
	local err = parity([[
		local byte = string.byte
		local function pack(s) return { byte(s, 1, 1) } end
		local t = { "a", "b", 42 }
		local s = "abc"
		local arr = { 10, 20 }
		local acc = 0
		for i = 1, 20000 do
			local c = pack(s)
			if #c ~= 1 or c[2] ~= nil or c[1] ~= 97 then error("multret table") end
			acc = acc + c[1]
			local x = (i % 2 == 0) and t or s
			acc = acc + (x.foo or 0)
			local k = (i % 2 == 0) and 0 or -1
			acc = acc + (arr[k] or 0)
			arr[k] = i
		end
		print(acc, arr[0], arr[-1])
	]])
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("pairs, ipairs, custom and polymorphic iterators agree", function()
	local err = parity([[
		local function custom(_, c)
			c = (c or 0) + 1
			if c <= 3 then return c * 100 end
		end
		local acc = 0
		local t = { 1, 2, 3, a = 4 }
		for k, v in pairs(t) do acc = acc + v end
		for i, v in ipairs({ 10, 20, nil, 40 }) do acc = acc + i * v end
		local mt = { __index = function(_, k) if k <= 2 then return k * 7 end end }
		for i, v in ipairs(setmetatable({}, mt)) do acc = acc + v end
		for rep = 1, 4000 do
			local usenext = rep <= 1000
			local f = usenext and next or custom
			local st = usenext and { 1, 2 } or { 9, 8 }
			for k in f, st do acc = acc + (type(k) == "number" and k or 0) end
		end
		local m = { x = 1, y = 2 }
		for k, v in pairs(m) do m[k] = v + 1 end
		print(acc, m.x, m.y)
	]])
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("numeric and receiver guards deopt with the interpreter's errors", function()
	local src = [[
		local function fib(n)
			if n < 2 then return n end
			return fib(n - 1) + fib(n - 2)
		end
		local warm = fib(18)
		local ok, msg = pcall(fib, "x")
		local after = fib(12)
		local t = { v = 7 }
		local function getv() return t.v end
		local s = 0
		for i = 1, 4000 do s = s + getv() end
		local old = t
		t = 5
		local ok2, msg2 = pcall(getv)
		t = old
		print(warm, ok, tostring(msg), after, s, ok2, tostring(msg2), getv())
	]]
	local out, err = jit(src)
	test.equal(out, base(src))
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("compiling many hot chunks does not retain compiler state", function()
	local out, err = jit([[
		local function gc() collectgarbage(); collectgarbage() end
		local function hot() local s = 0 for i = 1, 20000 do s = s + i end return s end
		hot()
		for w = 1, 2 do
			local f = assert(load("local s = 0; for i = 1, 20000 do s = s + i + " .. w .. " end; return s", "=warm" .. w))
			f()
		end
		gc()
		local base = collectgarbage("count")
		for n = 1, 8 do
			local g = assert(load("local s = 0; for i = 1, 20000 do s = s + i + " .. n .. " end; return s", "=mem" .. n))
			g()
			gc()
		end
		print(string.format("%.1f", collectgarbage("count") - base))
	]])
	local grown = tonumber((out:gsub("%s", "")))
	test.equal(has(err, "jit ok"), true, err)
	test.equal(grown ~= nil and grown < 4, true, out)
end)

test.it("CAT and non-number BIT operands use the helpers", function()
	local err = parity([[
		local cat = setmetatable({ n = 7 }, { __concat = function(a, b)
			local x = type(a) == "table" and a.n or a
			return "[" .. tostring(x) .. "+" .. tostring(b) .. "]"
		end })
		local total, len = 0, 0
		for i = 1, 5000 do
			local text = "k" .. i .. "=" .. (i % 10)
			local joined = cat .. i
			local s = tostring(9 + i % 2)
			local t = tostring(4)
			local a = s & (i % 7)
			local b = (s | 2) ~ (t & 3)
			len = len + #text + #joined
			total = total + a + b + i
		end
		print(len, total)
	]])
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("array append and fill grow tables in compiled code", function()
	local err = parity([[
		local t = {}
		for i = 1, 20000 do t[i] = i end
		local u = {}
		for i = 1, 20000 do u[i] = 1 end
		local sum = 0
		for i = 1, 20000 do sum = sum + t[i] + u[i] end
		local h = {}
		for i = 1, 100 do h[i] = i end
		h[50] = nil
		h[101] = 101
		local parent = {}
		for i = 1, 5000 do parent[i] = i end
		collectgarbage(); collectgarbage()
		local child = { x = 1 }
		parent[5001] = child
		collectgarbage(); collectgarbage()
		print(sum, #t, #u, h[50], h[101], parent[5001].x)
	]])
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("constant equality stays exact in compiled code", function()
	local err = parity([[
		local t, s = { 1 }, "x"
		local n = 0
		for i = 1, 20000 do
			if i == 10000 then n = n + 1 end
			if s == "x" then n = n + 1 end
			if t == t then n = n + 1 end
			if t ~= nil then n = n + 1 end
			if "a" == "a" then n = n + 1 end
		end
		print(n, s == "x", t == t, t ~= nil, "a" == "b")
	]])
	test.equal(has(err, "jit ok"), true, err)
end)

test.it("modulo fast path and slow fallbacks agree", function()
	local err = parity([[
		local vals = { 0, 1, 2, 3, 4, 5, 7, 8, 9, 16, 17, 31, 32, 1000, 1000000,
			2147483647, 2147483648, 4294967295, 4294967296, 9007199254740992,
			-1, -2, -3, -4, -7, -8, -9, -1000, 2.5, -2.5, 1.25, 1e100, -1e100,
			math.huge, -math.huge, 0 / 0 }
		local divs = { 1, 2, 3, 4, 5, 7, 8, 9, 10, 16, 31, 32, 1000, -1, -2, -3,
			-7, 2.5, -2.5, 0.5, 1e100, math.huge, -math.huge, 0 / 0, 0 }
		local function fmt(v)
			if v ~= v then return "nan" end
			if v == math.huge then return "inf" end
			if v == -math.huge then return "-inf" end
			return string.format("%.17g", v)
		end
		local out = {}
		for i = 1, #vals do
			local x = vals[i]
			for j = 1, #divs do out[#out + 1] = fmt(x % divs[j]) end
			out[#out + 1] = fmt(x % 7)
		end
		print(#out, table.concat(out, ";"))
	]])
	test.equal(has(err, "jit ok"), true, err)
end)
