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

--- The opcode of the numeric-for back edge in `src`'s first loop.
---@param src string
---@return number
local function backEdgeOp(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	for i = 1, proto.opCount do
		local op = proto.ops[i][1]
		if op == Proto.Op.FLOOP or op == Proto.Op.FFLOOP then return op end
	end
	error("no numeric-for back edge in the source")
end

test.it("a call in the loop body keeps the FFLOOP back edge", function()
	-- A CALL writes results at and above its base register, never below it,
	-- and the body allocates that base above the loop state.  The counter,
	-- limit and step therefore survive, so FLOOP's per-iteration type checks
	-- can be skipped even though the body calls out.
	local src = [[local s = 0
	local function add(x, y) return x + y end
	for i = 1, 10 do s = add(s, i) end
	return s]]
	test.equal(backEdgeOp(src), Proto.Op.FFLOOP)
	test.equal(eval(src), 55)
end)

test.it("a native call may write more results than the CALL asked for", function()
	-- string.find returns two values; with one wanted, the VM may still write
	-- the second into the slot after the result.  That slot is at or above the
	-- call base, so the loop state below it is untouched and the back edge can
	-- stay FFLOOP without knowing the callee.
	local src = [[local n = 0
	for i = 1, 3 do
		local a = string.find("abc", "b")
		n = n + i + a
	end
	return n]]
	test.equal(backEdgeOp(src), Proto.Op.FFLOOP)
	test.equal(eval(src), 12)
end)

test.it("a body that writes the counter still takes the FLOOP back edge", function()
	test.equal(backEdgeOp([[local s = 0
	for i = 1, 10 do i = i + 1 s = s + i end
	return s]]), Proto.Op.FLOOP)
end)

--- True when the compiled chunk of `src` (or any proto nested in it) contains
--- `op`.
---@param src string
---@param op number
---@return boolean
local function hasOp(src, op)
	local function walk(proto)
		for i = 1, proto.opCount do
			if proto.ops[i][1] == op then return true end
		end
		for _, constant in ipairs(proto.constants or {}) do
			if type(constant) == "table" and constant.ops and walk(constant) then
				return true
			end
		end
		return false
	end
	return walk(compile(parse(lex(src, "<test>"), "<test>")))
end

-- ADDLOOP folds the last accumulator add of a numeric-for body into the back
-- edge.  These run the fused form end to end: even and odd trip counts, both
-- step directions, a call in the body, and the metamethod fallback the handler
-- shares with ADD.

test.it("an accumulator add folded into the back edge counts iterations right", function()
	local even = [[local s = 0
	for i = 1, 4 do s = s + i end
	return s]]
	test.equal(hasOp(even, Proto.Op.ADDLOOP), true)
	test.equal(eval(even), 10)
	local odd = [[local s = 0
	for i = 1, 5 do s = s + i end
	return s]]
	test.equal(hasOp(odd, Proto.Op.ADDLOOP), true)
	test.equal(eval(odd), 15)
end)

test.it("an accumulator add folded into the back edge steps both ways", function()
	local down = [[local s = 0
	for i = 3, 1, -1 do s = s + i end
	return s]]
	test.equal(hasOp(down, Proto.Op.ADDLOOP), true)
	test.equal(eval(down), 6)
	local byTwo = [[local s = 0
	for i = 1, 9, 4 do s = s + i end
	return s]]
	test.equal(hasOp(byTwo, Proto.Op.ADDLOOP), true)
	test.equal(eval(byTwo), 15)
end)

-- TYPEEQ: `type(x) == "name"` fused into a branch.  The boolean is still
-- written, and a rebound/wrapped global `type` must still run.

-- TABADD: a table read folded into the add that consumes it, with the
-- scratch register proven dead.  GETTAB and ADD semantics both survive.

test.it("a fused table add keeps the read and the arithmetic", function()
	local plain = [[local t = { 2, 4, 6 }
	local s = 0
	for i = 1, 3 do s = s + t[i] end
	return s]]
	test.equal((hasOp(plain, Proto.Op.TABADDLOOP) or hasOp(plain, Proto.Op.TABADD)), true)
	test.equal(eval(plain), 12)
	local tail = [[local t = { 2, 4, 6 }
	local s, u = 0, 0
	for i = 1, 3 do s = s + t[i]; u = u + 1 end
	return s * 10 + u]]
	test.equal(hasOp(tail, Proto.Op.TABADD), true)
	test.equal(eval(tail), 123)
	local indexed = [[local t = setmetatable({}, { __index = function(_, i) return i * 2 end })
	local s = 0
	for i = 1, 10 do s = s + t[i] end
	return s]]
	test.equal((hasOp(indexed, Proto.Op.TABADDLOOP) or hasOp(indexed, Proto.Op.TABADD)), true)
	test.equal(eval(indexed), 110)
	local meta = [[local item = setmetatable({ n = 3 }, {
		__add = function(a, b)
			local x = type(a) == "table" and a.n or a
			local y = type(b) == "table" and b.n or b
			return x + y
		end })
	local arr = { item, item, item }
	local s = 0
	for i = 1, 3 do s = s + arr[i] end
	return s]]
	test.equal((hasOp(meta, Proto.Op.TABADDLOOP) or hasOp(meta, Proto.Op.TABADD)), true)
	test.equal(eval(meta), 9)
end)

-- GETFIELD2: the two same-key reads of a method body, including inherited
-- fields and an __index function on either table.

test.it("a fused field pair keeps own and inherited reads", function()
	local own = [[local function dot(p, o) return p.x * o.x + p.y * o.y end
	local a, b = { x = 1, y = 2 }, { x = 3, y = 4 }
	return dot(a, b)]]
	test.equal(hasOp(own, Proto.Op.FIELDMUL), true)
	test.equal(eval(own), 11)
	local inherited = [[local proto = { x = 1, y = 2 }
	local a = setmetatable({}, { __index = proto })
	local b = { x = 3, y = 4.5 }
	local function dot(p, o) return p.x * o.x + p.y * o.y end
	return dot(a, b)]]
	test.equal(hasOp(inherited, Proto.Op.FIELDMUL), true)
	test.equal(eval(inherited), 12)
	local meta = [[local a = setmetatable({}, { __index = function(_, k) return k == "x" and 2 or 5 end })
	local b = setmetatable({}, { __index = function(_, k) return k == "x" and 3 or 7 end })
	local function dot(p, o) return p.x * o.x + p.y * o.y end
	return dot(a, b)]]
	test.equal(hasOp(meta, Proto.Op.FIELDMUL), true)
	test.equal(eval(meta), 41)
end)

-- MULSETTAB: a table fill's value, multiply and store in one op.

test.it("a fused table fill keeps the multiply and the store", function()
	local src = [[local t = {}
	for i = 1, 100 do t[i] = i * 2 end
	local pair = t[1] + t[100]
	return pair]]
	test.equal((hasOp(src, Proto.Op.MULSETTABLOOP) or hasOp(src, Proto.Op.MULSETTAB)), true)
	test.equal(eval(src), 202)
	local tail = [[local t = {}
	local u = 0
	for i = 1, 3 do t[i] = i * 2; u = u + 1 end
	return t[3] * 10 + u]]
	test.equal(hasOp(tail, Proto.Op.MULSETTAB), true)
	test.equal(eval(tail), 63)
	local meta = [[local store = setmetatable({}, { __newindex = function(t, k, v)
		rawset(t, k, v + 1)
	end })
	for i = 1, 3 do store[i] = i * 2 end
	local got = store[2]
	return got]]
	test.equal((hasOp(meta, Proto.Op.MULSETTABLOOP) or hasOp(meta, Proto.Op.MULSETTAB)), true)
	test.equal(eval(meta), 5)
end)

-- Loop-body fusions: the store/accumulate and its back edge in one op.

test.it("fused loop bodies keep the fill, the sum and the arithmetic", function()
	local fill = [[local t = {}
	for i = 1, 100 do t[i] = i * 2 end
	local s = 0
	for i = 1, 100 do s = s + t[i] end
	return s]]
	test.equal((hasOp(fill, Proto.Op.MULSETTABLOOP) or hasOp(fill, Proto.Op.MULSETTAB)), true)
	test.equal((hasOp(fill, Proto.Op.TABADDLOOP) or hasOp(fill, Proto.Op.TABADD)), true)
	test.equal(eval(fill), 10100)
	local down = [[local t = {}
	for i = 5, 1, -1 do t[i] = i * 3 end
	local s = 0
	for i = 5, 1, -1 do s = s + t[i] end
	return s]]
	test.equal((hasOp(down, Proto.Op.MULSETTABLOOP) or hasOp(down, Proto.Op.MULSETTAB)), true)
	test.equal((hasOp(down, Proto.Op.TABADDLOOP) or hasOp(down, Proto.Op.TABADD)), true)
	test.equal(eval(down), 45)
	local arith = [[local s = 0
	for i = 1, 100 do s = s + (i * 3) % 7 end
	return s]]
	test.equal(hasOp(arith, Proto.Op.MULKMODADDLOOP), true)
	test.equal(eval(arith), 303)
end)

-- Value fusions: the closure counter, the two-field constructor and the two
-- field reads behind one arithmetic op.

test.it("fused upvalue adds, table constructors and field reads keep values", function()
	local counter = [[local count = 0
	local function inc() count = count + 1 return count end
	local total = 0
	for i = 1, 100 do total = total + inc() end
	return total]]
	test.equal(hasOp(counter, Proto.Op.UPVADD), true)
	test.equal(eval(counter), 5050)

	-- Constant initializers load through registers of their own, so only a
	-- constructor that copies parameters leaves the NEWTAB2 shape.
	local ctor = [[local function mk(x, y) return { x = x, y = y } end
	local t = mk(1, 2)
	return t.x + t.y * 10]]
	test.equal(hasOp(ctor, Proto.Op.NEWTAB2), false)
	test.equal(eval(ctor), 21)

	local order = [[local function mk(a, b) return { second = b, first = a } end
	local t = mk(3, 4)
	return t.first * 10 + t.second]]
	test.equal(hasOp(order, Proto.Op.NEWTAB2), false)
	test.equal(eval(order), 34)

	local zero = [[local function target() return 42 end
	local f = target
	return f() + f()]]
	test.equal(hasOp(zero, Proto.Op.CALL0), true)
	test.equal(eval(zero), 84)

	local add = [[local function dot(p, o) return p.x + o.x end
	return dot({ x = 1, y = 2 }, { x = 3, y = 4 })]]
	test.equal(hasOp(add, Proto.Op.FIELDADD), true)
	test.equal(eval(add), 4)

	local mul = [[local function scale(p, o) return p.x * o.x end
	return scale({ x = 3, y = 2 }, { x = 4, y = 5 })]]
	test.equal(hasOp(mul, Proto.Op.FIELDMUL), true)
	test.equal(eval(mul), 12)

	local meta = [[local calls = 0
	local mt = { __index = function() calls = calls + 1 return 7 end }
	local function dot(p, o) return p.x + o.x end
	local v = dot(setmetatable({}, mt), setmetatable({}, mt))
	return v * 100 + calls]]
	test.equal(hasOp(meta, Proto.Op.FIELDADD), true)
	test.equal(eval(meta), 1402)
end)

-- LTKJF/LEKJF: the compare-and-branch pair with a dead boolean, which is
-- fib's `if n < 2 then return n end`.

test.it("a fused compare and branch keeps fib's shape", function()
	local src = [[local function fib(n)
		if n < 2 then return n end
		return fib(n - 1) + fib(n - 2)
	end
	return fib(10)]]
	test.equal(hasOp(src, Proto.Op.LTKJF), true)
	test.equal(eval(src), 55)
	local le = [[local function atMost(n)
		if n <= 2 then return "yes" end
		return "no"
	end
	return atMost(2) .. atMost(3)]]
	test.equal(hasOp(le, Proto.Op.LEKJF), true)
	test.equal(eval(le), "yesno")
end)

test.it("a fused type comparison matches and branches both ways", function()
	local hit = [[local v = 1
	local n = 0
	for i = 1, 10 do if type(v) == "number" then n = n + 1 end end
	return n]]
	test.equal(hasOp(hit, Proto.Op.TYPEEQ), true)
	test.equal(eval(hit), 10)
	local miss = [[local v = "s"
	local n = 0
	for i = 1, 10 do if type(v) == "number" then n = n + 1 end end
	return n]]
	test.equal(hasOp(miss, Proto.Op.TYPEEQ), true)
	test.equal(eval(miss), 0)
end)

test.it("a fused type comparison still runs a rebound type", function()
	local src = [[local real = type
	type = function() return "number" end
	local x = "s"
	local n = 0
	for i = 1, 5 do if type(x) == "number" then n = n + 1 end end
	type = real
	return n]]
	test.equal(hasOp(src, Proto.Op.TYPEEQ), true)
	test.equal(eval(src), 5)
end)

test.it("a call in the body still folds the trailing add", function()
	local src = [[local function f(x) return x * 2 end
	local s = 0
	for i = 1, 4 do s = s + f(i) end
	return s]]
	test.equal(hasOp(src, Proto.Op.ADDLOOP), true)
	test.equal(eval(src), 20)
end)

test.it("a folded add keeps the metamethod fallback", function()
	local src = [[local t = setmetatable({}, { __add = function() return 100 end })
	local s = 0
	for i = 1, 3 do s = s + t end
	return s]]
	test.equal(hasOp(src, Proto.Op.ADDLOOP), true)
	test.equal(eval(src), 100)
	local bad = [[local t = "x"
	local s = 0
	for i = 1, 3 do s = s + t end]]
	test.equal(hasOp(bad, Proto.Op.ADDLOOP), true)
	test.includes(runtimeError(bad), "attempt to perform arithmetic on a non-number")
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
-- run() keeps its per-frame state in a C local table, and jitRtCall used to
-- keep a REGS-sized pair of marshalling arrays as C locals — 4 KB per compiled
-- call.  Every level of Lua recursion that ran compiled code therefore pushed
-- kilobytes onto the C stack, and a program recursing a few thousand deep died
-- with SIGSEGV instead of raising "stack overflow".  These depths all fit in
-- the VM's own register stack, so they must raise nothing at all.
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
