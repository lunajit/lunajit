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

local test    = require("lde-test")
local Proto   = require("lj.compiler.opcode")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return number code, string stdout, string stderr
local function run(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if not code then error("failed to spawn " .. VM .. ": " .. tostring(stderr)) end
	return code, stdout or "", stderr or ""
end

---@param src string
---@return string
local function out(src)
	local code, stdout, stderr = run(src)
	if code ~= 0 then error(stderr) end
	return (stdout:gsub("\n$", ""))
end

--- The program's first return value, coerced back into a Lua value.
---@param src string
---@return any
local function eval(src)
	local s = out(src)
	if s == "" or s == "nil" then return nil end
	if s == "true" then return true end
	if s == "false" then return false end
	return tonumber(s) or s
end

--- stderr of a program that is expected to fail at runtime.
---@param src string
---@return string
local function runtimeError(src)
	local code, _, stderr = run(src)
	if code == 0 then error("expected a runtime error, but the program succeeded") end
	return stderr
end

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

test.it("continue still runs the increment", function()
	test.equal(eval([[local n = 0 for i = 1, 5 do if i % 2 == 0 then continue end n = n + i end return n]]), 9)
end)

test.it("closures capture the loop variable per iteration", function()
	test.equal(eval([[local fns = {}
	for i = 1, 3 do fns[i] = function() return i end end
	return fns[1]() + fns[2]() * 10 + fns[3]() * 100]]), 321)
end)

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

test.it("an image without numRegs (0 = unknown) still runs", function()
	-- Hand-crafted protos carry no numRegs; the VM must clear the whole
	-- frame for those.
	local proto = Proto.new({ 42 })
	proto:loadConstant(1, 1)
	proto:ret(1, 1)
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if code ~= 0 then error(stderr) end
	test.equal((stdout:gsub("\n$", "")), "42")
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
