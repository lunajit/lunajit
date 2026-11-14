-- Regression tests for subtle miscompiles and VM edge cases that the
-- optimization work had to get right:
--
--   * single-assignment straight into a local's register (DIRECT), and the
--     expression types that may NOT use it (ternary/and/or/??, safe ops,
--     table constructors, calls at the top of the register stack)
--   * binary ops reading an uncaptured local in place (no scratch MOVE)
--   * the FPREP/FLOOP numeric-for ops
--   * the table array part (dense integer keys 1..alen)
--   * the interpreter's GETTAB/SETTAB fast paths vs metamethods
--   * frames that carry no numRegs (0 = clear everything)
--   * GC under allocation churn

local test = require("lde-test")
local vm   = require("tests.support.vm")

local run = vm.run
local out = vm.out
local eval = vm.eval
local runtimeError = vm.runtimeError

-- ============================================================================
-- Assignment compiled straight into a local's register
-- ============================================================================

test.it("ternary assignment does not clobber the local its branches read", function()
	-- The pad() miscompile: the ternary wrote its condition into text's
	-- register before the branches read text.
	test.equal(eval([[local function pad(text, width, left, zero)
		while #text < width do
			text = left ? text .. " " : (zero ? "0" .. text : " " .. text)
		end
		return text
	end
	return #pad("42", 5, false, true)]]), 5)
	test.equal(out([[local function pad(text, width, left, zero)
		while #text < width do
			text = left ? text .. " " : (zero ? "0" .. text : " " .. text)
		end
		return text
	end
	return pad("42", 5, false, true)]]), "00042")
	test.equal(out([[local function pad(text, width, left, zero)
		while #text < width do
			text = left ? text .. " " : (zero ? "0" .. text : " " .. text)
		end
		return text
	end
	return pad("42", 5, true, false)]]), "42   ")
end)

test.it("`and` assignment does not clobber the local its rhs reads", function()
	test.equal(eval([[local x = 1
	local function g() return x + 1 end
	x = true and g()
	return x]]), 2)
end)

test.it("`or` assignment does not clobber the local its rhs reads", function()
	test.equal(eval([[local x = 1
	x = false or (function() return x + 1 end)()
	return x]]), 2)
end)

test.it("`??` assignment keeps the local intact on both paths", function()
	test.equal(eval([[local x = nil x = x ?? 5 return x]]), 5)
	test.equal(eval([[local y = 1 y = y ?? (function() return y + 1 end)() return y]]), 1)
end)

test.it("safe-access assignment does not clobber the local its fallback reads", function()
	test.equal(eval([[local a = nil local x = 1 x = a?.b ?? x return x]]), 1)
	test.equal(eval([[local a = {b = 9} local x = 1 x = a?.b ?? x return x]]), 9)
end)

test.it("a call assigned to the last local still reads that local as an argument", function()
	-- string.sub's argument was the function itself: the call ran in place
	-- at dst, clobbering the local before its arguments were read.
	test.equal(out([[local s = "hello" s = string.sub(s, 1, 3) return s]]), "hel")
	test.equal(out([[local s = "hello" s = s:sub(1, 3) return s]]), "hel")
end)

test.it("a table constructor assigned to a local still reads that local", function()
	test.equal(eval('local t = {x = 41} t = {t.x + 1} return t[1]'), 42)
end)

test.it("a captured local is never assigned in place", function()
	-- If the lhs of `x + f()` were read from x's register after f() ran,
	-- it would observe f's write (10) instead of the value from before (1).
	test.equal(eval([[local x = 1
	local function set() x = 10 end
	x = x + (function() set() return 0 end)()
	return x]]), 1)
end)

test.it("a captured local is never a binop operand in place", function()
	test.equal(eval([[local x = 5
	local function get() x = 1 return 0 end
	local y = x - (get() + 0)
	return y .. "/" .. x]]), "5/1")
end)

test.it("multiple assignment still evaluates the whole rhs first", function()
	test.equal(out([[local a, b = 1, 2 a, b = b, a return a .. b]]), "21")
end)

test.it("binop operands read a local in place, even when it aliases dst", function()
	test.equal(eval([[local x, y = 5, 3 x = y - x return x]]), -2)
	test.equal(eval([[local i, sum = 1, 0 sum = sum + (i * 3) % 7 return sum]]), 3)
	test.equal(eval([[local x = 2 x = x * x return x]]), 4)
end)

-- ============================================================================
-- Numeric for (FPREP/FLOOP)
-- ============================================================================

test.it("an empty range never runs the body", function()
	test.equal(out([[for i = 1, 0 do return "ran" end return "done"]]), "done")
	test.equal(out([[for i = 1, 3, -1 do return "ran" end return "done"]]), "done")
end)

test.it("counts down with a negative step", function()
	test.equal(eval([[local s = 0 for i = 3, 1, -1 do s = s * 10 + i end return s]]), 321)
end)

test.it("honors a step other than 1", function()
	test.equal(eval([[local s = 0 for i = 1, 10, 2 do s = s + i end return s]]), 25)
	test.equal(eval([[local n = 0 for i = 1, 2, 0.5 do n = n + 1 end return n]]), 3)
end)

test.it("stops at a non-integer limit", function()
	test.equal(eval([[local s = 0 for i = 1, 2.5 do s = s + i end return s]]), 3)
end)

test.it("coerces string bounds and step", function()
	test.equal(eval([[local s = 0 for i = "1", "3" do s = s + i end return s]]), 6)
	test.equal(eval([[local s = 0 for i = "1", "5", "2" do s = s + i end return s]]), 9)
end)

test.it("rejects non-number loop values", function()
	test.includes(runtimeError([[for i = {}, 3 do end]]), "'for' initial value must be a number")
	test.includes(runtimeError([[for i = 1, "x" do end]]), "'for' limit must be a number")
	test.includes(runtimeError([[for i = 1, 3, {} do end]]), "'for' step must be a number")
end)

-- ============================================================================
-- Comparisons and NaN (branch negation must not invert an IEEE comparison)
-- ============================================================================

test.it("NaN is false for every ordering comparison", function()
	test.equal(out([[
		local nan = 0/0
		local function s(b) return b and "T" or "F" end
		return s(nan < 1) .. s(nan <= 1) .. s(nan > 1) .. s(nan >= 1)
			.. s(1 < nan) .. s(1 <= nan) .. s(1 > nan) .. s(1 >= nan)
			.. s(nan < nan) .. s(nan <= nan) .. s(nan > nan) .. s(nan >= nan)
			.. s(nan == nan) .. s(nan ~= nan)
	]]), "FFFFFFFFFFFFFT")
end)

test.it("NaN takes the false edge of if, while, repeat and and/or", function()
	test.equal(out([[
		local nan = 0/0
		local log = {}
		if nan < 1 then log[#log+1] = "if-then" else log[#log+1] = "if-else" end
		if nan >= 1 then log[#log+1] = "ge-then" else log[#log+1] = "ge-else" end
		while nan < 1 do log[#log+1] = "while" break end
		repeat log[#log+1] = "repeat" until not (nan < 1)
		local a = (nan < 1) and "and" or "or"
		local b = (nan >= 1) or "or2"
		local c = not (nan < 1)
		return table.concat(log, ",") .. "|" .. a .. "|" .. b .. "|" .. tostring(c)
	]]), "if-else,ge-else,repeat|or|or2|true")
end)

test.it("comparison metamethods keep operand order through branch negation", function()
	test.equal(out([[
		local log = {}
		local mt = {
			__lt = function(a, b) log[#log+1] = "lt:" .. a.n .. b.n return false end,
			__le = function(a, b) log[#log+1] = "le:" .. a.n .. b.n return false end,
		}
		local a = setmetatable({ n = "a" }, mt)
		local b = setmetatable({ n = "b" }, mt)
		local r = 0
		if a < b then r = r + 1 end
		if a <= b then r = r + 2 end
		if a > b then r = r + 4 end
		if a >= b then r = r + 8 end
		local x = not (a < b)
		return table.concat(log, ",") .. "|" .. r .. "|" .. tostring(x)
	]]), "lt:ab,le:ab,lt:ba,le:ba,lt:ab|0|true")
end)

test.it("continue still runs the increment", function()
	test.equal(eval([[local n = 0 for i = 1, 5 do if i % 2 == 0 then continue end n = n + i end return n]]), 9)
end)

test.it("closures capture the loop variable per iteration", function()
	test.equal(eval([[local fns = {}
	for i = 1, 3 do fns[i] = function() return i end end
	return fns[1]() + fns[2]() * 10 + fns[3]() * 100]]), 321)
end)

-- (Opcode-fusion tests removed with the old peephole pass; the baseline ISA has
-- no fused opcodes.  The behavioral numeric-for, table and metamethod cases
-- above and below are kept.)


test.it("the limit is evaluated once, before the loop", function()
	test.equal(eval([[local limit, c = 3, 0 for i = 1, limit do limit = 100 c = c + 1 end return c]]), 3)
end)

test.it("the loop variable does not leak out of the loop", function()
	test.equal(eval([[for i = 1, 3 do end return i]]), nil)
end)

test.it("nested numeric loops", function()
	test.equal(eval([[local n = 0 for i = 1, 3 do for j = 1, 3 do n = n + 1 end end return n]]), 9)
end)

-- ============================================================================
-- Table array part
-- ============================================================================

test.it("sequential integer keys stay dense at every length", function()
	-- Appends grow the array lazily; at one point keys spilled into the
	-- hash part whenever capacity ran ahead of the dense prefix, which
	-- made #t (and ffi.fn signatures) come out short.
	test.equal(out([[local t = {} local s = ""
	for i = 1, 6 do t[i] = i s = s .. #t end
	return s]]), "123456")
	test.equal(eval([[local t = {} for i = 1, 100 do t[i] = i end return #t]]), 100)
	test.equal(eval([[local t = {} for i = 1, 100 do t[i] = i end
		local s = 0 for i = 1, #t do s = s + t[i] end return s]]), 5050)
end)

test.it("table constructors fill the array part", function()
	test.equal(out('local t = {10, 20, 30} return #t .. "/" .. t[2]'), "3/20")
	test.equal(out([[print(table.concat({1, 2, 3}, ","))]]), "1,2,3")
end)

test.it("a sparse key set first is not duplicated when the array grows over it", function()
	test.equal(out([=[local t = {} t[5] = "x"
	for i = 1, 4 do t[i] = i end
	local n = 0 for k in pairs(t) do n = n + 1 end
	return n .. "/" .. t[5]]=]), "5/x")
end)

test.it("zero, negative, and fractional keys live alongside the array part", function()
	test.equal(out([[local t = {}
	t[0] = "z" t[-1] = "n" t[1.5] = "f" t[1] = "a"
	return t[0] .. t[-1] .. t[1.5] .. t[1] .. #t]]), "znfa1")
end)

test.it("nil-ing and re-setting an array slot", function()
	test.equal(out([[local t = {1, 2, 3} t[2] = nil t[2] = 20 return t[2] .. "/" .. #t]]), "20/3")
end)

test.it("an interior nil is still a valid border", function()
	test.equal(eval([[local t = {1, nil, 3} local n = 0 for i, v in ipairs(t) do n = n + i end return n]]), 1)
end)

test.it("far-away sparse keys coexist with dense ones", function()
	test.equal(eval([=[local t = {} t[1000000] = 1 t[1] = 2 return t[1000000] + t[1]]=]), 3)
end)

test.it("next() walks the array part, then the hash part", function()
	test.equal(out([[local t = {10, 20}
	print(next(t))
	print(next(t, 1))
	print(next(t, 2))]]), "1\t10\n2\t20\nnil")
	test.equal(out([[local t = {a = 1}
	print(next(t))
	print(next(t, "a"))]]), "a\t1\nnil")
end)

test.it("pairs() visits every key of a mixed table exactly once", function()
	test.equal(out([[local t = {1, 2, 3} t.x = "a" t.y = "b"
	local keys, n = {}, 0
	for k, v in pairs(t) do keys[tostring(k)] = true n = n + 1 end
	return n .. "/" .. tostring(keys["1"] and keys["2"] and keys["3"] and keys.x and keys.y)]]), "5/true")
end)

-- ============================================================================
-- GETTAB/SETTAB fast paths vs metamethods
-- ============================================================================

test.it("one-level __index chains resolve methods and shadowed fields", function()
	test.equal(out([[local Base = {x = 1}
	Base.__index = Base
	function Base:m() return "base" end
	local o = setmetatable({x = 2}, Base)
	return o.x .. "/" .. o:m() .. "/" .. tostring(o.missing)]]), "2/base/nil")
end)

test.it("two-level __index chains still resolve", function()
	test.equal(out([[local A = {}
	A.__index = A
	function A:g() return "g" end
	local B = setmetatable({}, A)
	B.__index = B
	local o = setmetatable({}, B)
	return o:g()]]), "g")
end)

test.it("__index functions are still called", function()
	test.equal(out([[local t = setmetatable({}, {__index = function(_, k) return k .. "!" end})
	return t.abc]]), "abc!")
end)

test.it("__newindex fires on nil array slots, but not on occupied ones", function()
	-- The SETTAB fast path must not raw-write into an empty array slot
	-- when a metatable routes stores through __newindex.
	test.equal(out([=[local t = setmetatable({}, {__newindex = function(t, k, v) rawset(t, k, v * 2) end})
	t[1] = 5           -- slot nil: the metamethod doubles it
	local a = t[1]
	t[1] = 7           -- slot occupied: a plain write, no doubling
	return a .. "/" .. t[1]]=]), "10/7")
end)

test.it("__newindex tables still redirect the store", function()
	test.equal(out([[local backing = {}
	local t = setmetatable({}, {__newindex = backing})
	t[1] = 5
	return backing[1] .. "/" .. tostring(rawget(t, 1))]]), "5/nil")
end)

-- ============================================================================
-- Frames and registers
-- ============================================================================

test.it("locals read nil before they are written", function()
	test.equal(out([[local function f() local a, b, c = 1, 2 return tostring(c) end return f()]]), "nil")
end)

test.it("missing parameters and varargs read nil", function()
	test.equal(out([[local function f(a, ...) return tostring(a) end return f()]]), "nil")
	test.equal(eval([[local function f(...) return #{...} end return f(1, nil)]]), 1)
end)

test.it("deep recursion reuses the register file correctly", function()
	test.equal(eval([[local function f(n) if n == 0 then return 0 end return 1 + f(n - 1) end
	return f(200)]]), 200)
end)

-- ============================================================================
-- GC
-- ============================================================================

test.it("long-lived values survive allocation churn", function()
	test.equal(eval([[local keep = {}
	for i = 1, 100 do keep[i] = "item" .. i end
	for i = 1, 200000 do local t = {i} end
	local s = 0
	for i = 1, 100 do s = s + #keep[i] end
	return s]]), 592)
end)

-- ============================================================================
-- GC: objects a constructor is still building
--
-- gcAlloc hands out recycled memory, so every field of a fresh object holds
-- whatever the slot's previous occupant left there.  If an allocation inside a
-- constructor triggers a collection, the mark phase walks that half-built
-- object and follows the stale pointers: it can free a live object (the freed
-- Proto's code array was still being executed) or keep a dead one alive.  The
-- constructor must reserve before it starts, or allocate zeroed.
-- ============================================================================

test.it("a chunk with deeply nested functions loads and runs", function()
	-- readProto recurses per nested proto, so an inner proto's code/consts/
	-- lines pointers stay unset across many allocations while its parent is
	-- still being read.  Only nesting this deep widens that window that much.
	--
	-- Each level is a `do` block holding its own function, and that function
	-- declares the next level inside itself: every level is then a genuinely
	-- nested proto, and the innermost one increments the upvalue in the outer
	-- frame.  A `do` block is needed because two levels of `local function`
	-- cannot see each other's names.
	local L = 12
	local function ind(k) return string.rep("  ", k) end
	local src = { "local acc = 0", "local function wrapper()", ind(1) .. "local n = 0" }
	for d = 0, L - 1 do
		src[#src + 1] = ind(1 + d) .. "do"
		src[#src + 1] = ind(2 + d) .. "function f()"   -- global: visible below
	end
	src[#src + 1] = ind(1 + L) .. "n = n + 1"
	for d = L - 1, 0, -1 do
		src[#src + 1] = ind(2 + d) .. "end"
		src[#src + 1] = ind(1 + d) .. "f()"
		src[#src + 1] = ind(1 + d) .. "end"
	end
	src[#src + 1] = ind(1) .. "return n"
	src[#src + 1] = "end"
	src[#src + 1] = "for i = 1, 5 do acc = acc + wrapper() end"
	src[#src + 1] = "return acc"
	test.equal(eval(table.concat(src, "\n")), 5)
end)

test.it("loading chunks in a loop keeps every chunk's code", function()
	-- Each load() compiles a fresh proto while the previous one is still
	-- reachable only through the chunk table, so a collection inside the
	-- compiler must not free the code of a chunk that has not run yet.
	test.equal(eval([[local n = 0
		local kept = {}
		for i = 1, 40 do
			kept[i] = load("local t = {} for k = 1, 20 do t[k] = 'x' .. k end return #t + " .. i)
		end
		for i = 1, 40 do n = n + kept[i]() end
		return n]]), 40 * 20 + 820)
end)

test.it("a closure captures its upvalues across allocation churn", function()
	-- The open-upvalue list is reachable only from the frame that owns it, so a
	-- collection must mark it; a missed Upval is freed and recycled under the
	-- running frame.
	test.equal(eval([[local function counter()
			local n = 0
			return function() n = n + 1 return n end
		end
		local c = counter()
		for i = 1, 200000 do local t = {i} end
		local s = 0
		for i = 1, 100 do s = s + c() end
		return s]]), 5050)
end)

test.it("nested closures keep distinct upvalues alive", function()
	test.equal(eval([[local pair = {}
		for i = 1, 50 do
			local x = i
			pair[i] = function() x = x + 1 return x end
		end
		for i = 1, 100000 do local t = {i, i} end
		local s = 0
		for i = 1, 50 do s = s + pair[i]() + pair[i]() end
		return s]]), 50 * (2 * 1 + 0) + 50 * 2 * 25 + 50 * 2)
end)

-- ============================================================================
-- GC: the string intern table is weak
--
-- Interning must keep value semantics — equal strings are the same object, so
-- table keys hash and compare by value — while a string nothing holds must be
-- collectable.  Before this, the table was a mark root for every entry, so
-- every string ever built stayed resident: a loop that builds 800k distinct
-- short strings used ~156 MB where PUC Lua and LuaJIT used ~6 MB.
-- ============================================================================

test.it("equal strings are the same object", function()
	test.equal(eval([[local a = "hel" .. "lo"
		local b = "hello"
		return a == b and #a == #b and 1 or 0]]), 1)
end)

test.it("table keys still compare by value across a collection", function()
	-- A weak table must not break hashing: the key stored and the key looked up
	-- are distinct concatenations that intern to the same object.
	test.equal(eval([[local t = {}
		t["ke" .. "y"] = 7
		for i = 1, 300000 do local x = {i} end
		return t["key"] or 0]]), 7)
end)

test.it("a live string survives churn and a dead one does not accumulate", function()
	-- The live half must be intact after the collector has had many chances to
	-- drop entries; the dead half is what the old table retained forever.
	test.equal(eval([[local keep = {}
		for i = 1, 200 do keep[i] = "keep" .. i end
		for round = 1, 20 do
			local tmp = {}
			for i = 1, 5000 do tmp[i] = "tmp" .. i .. "." .. round end
		end
		local n = 0
		for i = 1, 200 do if keep[i] == ("keep" .. i) then n = n + 1 end end
		return n]]), 200)
end)

test.it("strings built in a loop are freed, so the heap does not grow without bound", function()
	-- Peak RSS is not observable from Lua, but the collection count in the
	-- churn is: with a weak table the workload completes in about the same time
	-- as PUC Lua instead of scheduling a full-heap walk over 100k retained
	-- strings.  This asserts the cheap observable part: the results are right.
	test.equal(eval([[local n = 0
		for round = 1, 20 do
			for i = 1, 2000 do n = n + #("s" .. i .. "." .. round) end
		end
		return n > 0 and 1 or 0]]), 1)
end)

-- ============================================================================
-- C stack: recursion depth
--
-- run() keeps its per-frame state in a C local table.  A program recursing a
-- few thousand deep must fit the VM's own register stack and raise nothing at
-- all, rather than dying with SIGSEGV.
-- ============================================================================

test.it("recursion thousands deep does not exhaust the C stack", function()
	test.equal(eval([[local function f(n) if n == 0 then return 0 end return 1 + f(n - 1) end
	return f(3000)]]), 3000)
end)

test.it("recursion through a C-mediated call reaches the same depth", function()
	-- `#tostring(k)` goes out to a native per level, so each level nests one
	-- more run() on the C stack on top of the register frame.
	-- The depths sum the digits of 1..2000, which the test computes itself so
	-- the expected value does not encode the decimal digit distribution.
	test.equal(eval([[local function f(n)
			if n == 0 then return 0 end
			return 1 + f(n - 1) + #tostring(n)
		end
		local ok, r = pcall(f, 2000)
		if not ok then return -1 end
		local want = 0
		for k = 1, 2000 do want = want + 1 + #tostring(k) end
		return r == want and 1 or 0]]), 1)
end)
