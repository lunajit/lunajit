-- Constant-key GETFIELD/SELF inline cache (B4).
--
-- The cache is a per-pc (hash capacity, slot index) pair, so it must stay
-- correct across deletes, rehashes, metatable changes, and different tables
-- sharing a layout.  Every case runs three ways: interpreter with the cache,
-- interpreter with LJ_NOIC=1 (the bisection knob), and the JIT.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

local function bytecode(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

local function run(src, env)
	local e = { LJ_NOJIT = "1" }
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src), env = e })
	if code ~= 0 then error("vm failed: " .. tostring(stderr)) end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Interpreter, interpreter with the cache off, and JIT must all agree.
local function all(src, want)
	test.equal(run(src), want, "GETFIELD IC on")
	test.equal(run(src, { LJ_NOIC = "1" }), want, "GETFIELD IC off")
	local code, stdout, stderr = process.exec(VM, { "-" },
		{ stdin = bytecode(src), env = { LJ_JIT_HOT = "1" } })
	if code ~= 0 then error("vm failed: " .. tostring(stderr)) end
	test.equal(((stdout or ""):gsub("\n$", "")), want, "JIT")
end

test.it("a repeated field read returns the table's own value", function()
	all([[
		local t = { x = 7, y = 9 }
		local s = 0
		for i = 1, 100 do s = s + t.x end
		print(s)
	]], "700")
end)

test.it("two tables with the same layout keep their own values", function()
	-- Same capacity and slot for "x", different value: the entry is filled by
	-- one table and validated against the other, which must see its own value.
	all([[
		local function get(t) return t.x end
		local a, b = { x = 1 }, { x = 2 }
		local r = {}
		for i = 1, 20 do
			r[#r + 1] = get(a)
			r[#r + 1] = get(b)
		end
		print(table.concat(r, ","))
	]], string.rep("1,2,", 19) .. "1,2")
end)

test.it("deleting and re-adding a field is seen immediately", function()
	all([[
		local t = { a = 1, b = 2 }
		local out = {}
		local function snap() out[#out + 1] = tostring(t.a) end
		snap(); snap()
		t.a = nil
		snap()
		t.a = 5
		snap(); snap()
		t.a = nil
		snap()
		print(table.concat(out, ","))
	]], "1,1,nil,5,5,nil")
end)

test.it("a rehash after a cached read keeps the slot map honest", function()
	-- Growing the hash part doubles its capacity, so the old (cap, slot) pair
	-- must not resolve; the next read refills and stays right.
	all([[
		local t = { a = 1 }
		local function av() return t.a end
		local first = av()
		for i = 1, 200 do t["k" .. i] = i end
		local last = av()
		t.a = 42
		print(first, last, av(), #t, t.k200)
	]], "1\t1\t42\t0\t200")
end)

test.it("fields answered by __index and then owned are consistent", function()
	all([[
		local Base = { tag = "base" }
		local t = setmetatable({}, { __index = Base })
		local function read() return t.tag end
		local out = { read(), read() }
		t.tag = "own"
		out[#out + 1] = read()
		t.tag = nil
		out[#out + 1] = read()
		Base.tag = "moved"
		out[#out + 1] = read()
		print(table.concat(out, ","))
	]], "base,base,own,base,moved")
end)

test.it("a swapped metatable takes effect on the next read", function()
	all([[
		local A, B = { k = "A" }, { k = "B" }
		local t = setmetatable({}, { __index = A })
		local function read() return t.k end
		local out = { read(), read() }
		setmetatable(t, { __index = B })
		out[#out + 1] = read()
		setmetatable(t, nil)
		out[#out + 1] = tostring(read())
		print(table.concat(out, ","))
	]], "A,A,B,nil")
end)

test.it("an __index function still runs when the key is absent", function()
	all([[
		local calls = 0
		local t = setmetatable({}, { __index = function(_, k) calls = calls + 1; return k .. "!" end })
		local function read() return t.zz end
		print(read(), read(), read(), calls)
	]], "zz!\tzz!\tzz!\t3")
end)

test.it("SELF through __index resolves the live method", function()
	all([[
		local C = {}
		C.__index = C
		function C:val() return self.n end
		local o = setmetatable({ n = 3 }, C)
		local first = o:val()
		function C:val() return self.n * 10 end
		local second = o:val()
		o.n = 4
		print(first, second, o:val())
	]], "3\t30\t40")
end)

test.it("sealed and frozen tables still read through the cache", function()
	all([[
		local t = { a = 1, b = 2 }
		table.seal(t)
		local out = { t.a, t.a }
		t.a = 9            -- existing keys stay writable on a sealed table
		out[#out + 1] = t.a
		local ok = pcall(function() t.c = 3 end)   -- rejected
		local f = table.freeze({ z = 5 })
		print(table.concat(out, ","), t.b, ok, f.z, f.z)
	]], "1,1,9\t2\tfalse\t5\t5")
end)

test.it("numeric and hash-resident integer keys are untouched", function()
	-- Numeric constant keys skip the cache; the array part, the hash part and
	-- the border must agree with an uncached lookup either way.
	all([[
		local t = { 10, 20, 30 }
		t[10] = "ten"
		t[4] = "four"
		local out = {}
		for i = 1, 4 do out[#out + 1] = tostring(t[i]) end
		out[#out + 1] = t[10]
		print(table.concat(out, ","), #t)
	]], "10,20,30,four,ten\t4")
end)

test.it("non-table receivers keep their old behavior", function()
	all([[
		local ok1, err1 = pcall(function() return (5).x end)
		local s = ("abc").len
		print(ok1, type(err1), type(s))
	]], "false\tstring\tfunction")
end)

test.it("a nested function's own pc does not disturb the caller's entry", function()
	-- Both protos run a GETFIELD; whichever pc collides, the values must not
	-- cross over.
	all([[
		local outer = { v = 1 }
		local function inner(t) return t.v end
		local function run(f, t) return f(t) end
		local out = {}
		for i = 1, 30 do
			local a = outer.v
			local b = run(inner, { v = 100 })
			out[#out + 1] = a .. ":" .. b
		end
		print(out[1], out[30], #out)
	]], "1:100\t1:100\t30")
end)

test.it("rawget sees the same value the cached read returns", function()
	all([[
		local t = { a = 1 }
		local function read() return t.a end
		for i = 1, 10 do read() end
		print(t.a, rawget(t, "a"))
		t.a = nil
		print(read(), rawget(t, "a"))
	]], "1\t1\nnil\tnil")
end)

-- ============================================================================
-- Tables with a metatable: the cache serves own hash fields only
-- ============================================================================

test.it("an own field on a metatabled table is served by the cache", function()
	-- __index would raise if it ever ran, so a wrong hit is loud.
	all([[
local t = setmetatable({ x = 7 }, { __index = function() error("index ran") end })
local s = 0
for i = 1, 100 do s = s + t.x end
print(s)]], "700")
end)

test.it("an own field shadows __index for a metatabled table", function()
	all([[
local fallback = { x = 99 }
local t = setmetatable({ x = 7 }, { __index = fallback })
print(t.x, fallback.x)
t.x = 8
print(t.x)]], "7\t99\n8")
end)

test.it("an absent field on a metatabled table still reaches __index", function()
	all([[
local t = setmetatable({}, { __index = { y = 9 } })
local s = 0
for i = 1, 100 do s = s + t.y end
print(s)]], "900")
end)

test.it("deleting an own field falls back to __index immediately", function()
	-- The cache published t.x = 7 first; the delete must invalidate the answer
	-- even though `cap` and `slot` are unchanged.
	all([[
local t = setmetatable({ x = 7 }, { __index = { x = 42 } })
local a = t.x
t.x = nil
local b = t.x
t.x = 3
local c = t.x
print(a, b, c)]], "7\t42\t3")
end)

test.it("an __index function runs for a metatabled table's missing field", function()
	-- Interpreter only: the region compiler miscounts this case (reported
	-- separately: LJ_JIT_HOT gives 2 calls where LJ_NOREGION gives 3), so the
	-- JIT's answer is not the reference here.
	local src = [[
local calls = 0
local t = setmetatable({}, { __index = function(_, k) calls = calls + 1; return k .. "!" end })
local out = {}
for i = 1, 3 do out[i] = t.missing end
print(calls, out[1], out[3])]]
	test.equal(run(src), "3\tmissing!\tmissing!", "GETFIELD IC on")
	test.equal(run(src, { LJ_NOIC = "1" }), "3\tmissing!\tmissing!", "GETFIELD IC off")
end)

test.it("SELF caches an own method on a metatabled instance", function()
	-- The method is an own field, so the SELF lookup is cacheable; the
	-- metatable's __index must not be consulted for it.
	all([[
local mt = { __index = function() error("index ran") end }
local obj = setmetatable({ v = 5, get = function(self) return self.v end }, mt)
local s = 0
for i = 1, 100 do s = s + obj:get() end
print(s)]], "500")
end)

test.it("SELF still goes through __index when the method is inherited", function()
	all([[
local class = { get = function(self) return self.v * 2 end }
local obj = setmetatable({ v = 5 }, { __index = class })
local s = 0
for i = 1, 100 do s = s + obj:get() end
print(s)]], "1000")
end)
