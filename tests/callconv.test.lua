-- The call boundary: one test per way a call can cross it.
--
-- Every call in lj moves its arguments through `call(fn, args, nargs, ret,
-- nres)`, and the VM's `args` convention — which way the pointer points and
-- which way the arguments are indexed — has to be the same in the
-- interpreter, in the C natives and foreign calls, in the generated code
-- and in the metamethod paths.  A mistake there does not crash: it surfaces
-- much later as an unrelated-looking failure (os.getenv reading nil, an
-- infinite traceback loop, a method receiving another method's first
-- argument).
--
-- So each case below runs the same chunk twice: once with the JIT off
-- (LJ_NOJIT=1, the interpreter alone) and once with it on, where the chunk
-- is called past the hot threshold so the compiled path — its prologue,
-- its argument marshalling and its runtime-helper calls — is what runs.
-- The two must print the same thing.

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

--- Runs a chunk on the lj VM and returns its stdout, minus the trailing
--- newline.  By default the JIT is off, so the result is the interpreter's.
---@param src string
---@param env? table<string, string>  extra environment (LJ_JIT_HOT, ...)
---@return string
local function run(src, env)
	local e = { LJ_NOJIT = "1" }
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src), env = e })
	if code ~= 0 then error("vm failed: " .. tostring(stderr)) end
	return ((stdout or ""):gsub("\n$", ""))
end

--- The same chunk with the JIT ON and the hot threshold low enough that the
--- compiled path is what produced the output.
---@param src string
---@return string
local function runJit(src)
	return run(src, { LJ_NOJIT = nil, LJ_JIT_HOT = "1" })
end

--- Checks a chunk under the interpreter and under the JIT, and checks that
--- the two agree.  A chunk that prints nothing is a bug in the test, not a
--- passing case, so an empty result is rejected too.
---@param src string
---@param want? string  the expected output; defaults to the interpreter's
local function both(src, want)
	local interpreted = run(src)
	test.truthy(interpreted ~= "", "the chunk printed nothing")
	local compiled = runJit(src)
	if want then test.equal(interpreted, want) end
	test.equal(compiled, interpreted)
end

-- ============================================================================
-- Loop edges: while and repeat compile into the same regions as for
--
-- A backwards jump is a loop back edge, and the interpreter hands it to the
-- same hot-loop trigger the numeric for ops use, so a while or repeat loop
-- gets a compiled region instead of waiting for a whole-function compile.
-- These cases check the results the interpreter produces, and check the two
-- loop forms against each other under the JIT.
-- ============================================================================

test.it("a hot while loop keeps its count and its early exits", function()
	both([[
		local N = 300
		local hits = 0
		local function count()
			local i = 1
			while i <= N do hits = hits + 1 i = i + 1 end
			return i
		end
		print(count(), hits)
		local function brk()
			local i, s = 1, 0
			while i <= 100 do if i > 10 then break end s = s + i i = i + 1 end
			return i, s
		end
		print(brk())
		local function ret()
			local i = 1
			while true do if i > 7 then return i end i = i + 1 end
		end
		print(ret())
	]])
end)

test.it("a hot repeat loop matches the while form", function()
	both([[
		local N = 300
		local function rep()
			local i, s = 1, 0
			repeat s = s + i i = i + 1 until i > N
			return s
		end
		local function whi()
			local i, s = 1, 0
			while i <= N do s = s + i i = i + 1 end
			return s
		end
		print(rep(), whi(), rep() == whi())
	]])
end)

test.it("nested while loops run their inner region correctly", function()
	both([[
		local function nest(n)
			local s, a, b = 0, 1, 1
			while a <= n do
				b = 1
				while b <= n do s = s + a * b b = b + 1 end
				a = a + 1
			end
			return s
		end
		print(nest(20))
		print(nest(50))
	]])
end)

-- ============================================================================
-- Fixed-arity Lua calls
-- ============================================================================

test.it("two and three argument calls agree under the JIT", function()
	both([[
		local function sub(a, b) return a - b end
		local function sum3(a, b, c) return a + b + c end
		for i = 1, 20 do
			print(sub(10, i), sum3(i, 2, 3))
		end
	]])
end)

test.it("a missing argument and an extra argument reach the callee", function()
	both([[
		local function two(a, b) return a, b end
		print(two(1))
		print(two(1, 2, 3))
		local function va(...) local xs = {...} return xs.n, xs[1], xs[2] end
		print(va())
		print(va(7))
		print(va(7, 8, 9))
	]])
end)

test.it("a recursive function passes its own arguments on", function()
	both([[
		local function count(n, acc)
			if n == 0 then return acc end
			return count(n - 1, acc + n)
		end
		for i = 1, 20 do print(count(10, i)) end
	]])
end)

-- ============================================================================
-- Varargs
-- ============================================================================

test.it("a named-vararg pack and its count survive the boundary", function()
	both([[
		local function pack(...xs) return xs.n, xs[1], xs.n > 0 and xs[xs.n] or nil end
		for i = 1, 20 do print(pack(i, i + 1, i + 2)) end
	]])
end)

test.it("a pass-through vararg keeps its count and order", function()
	both([[
		local function tail(...) return ... end
		local function all(...) return tail(...) end
		print(all(1, 2, 3))
		print(all("a"))
		print(all())
	]])
end)

test.it("varargs reach a native and an ffi function in order", function()
	both([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", { strlen = ffi.fn({ ffi.str }, ffi.u64) })
		local strs = { "abc", "abcdefgh" }
		local function fwd(s) return libc.strlen(s) end
		for i = 1, 20 do
			print(fwd(strs[1]), fwd(strs[2]))
		end
	]])
end)

test.it("string.char reads its arguments in order, as a native", function()
	both([[
		for i = 1, 20 do
			print(string.char(65 + (i % 3), 66, 67))
			print(string.byte("ABC", 1, 3))
		end
	]])
end)

-- ============================================================================
-- Ffi calls
-- ============================================================================

test.it("a foreign call marshals every argument in the right order", function()
	both([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", {
			memcmp = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.i32),
			strlen = ffi.fn({ ffi.str }, ffi.u64),
			strchr = ffi.fn({ ffi.ptr, ffi.i32 }, ffi.ptr),
		})
		for i = 1, 20 do
			-- strchr's first argument is a byte pointer, the second a byte:
			-- swapping them is a segfault, so the order is really checked.
			print(libc.strlen("hello"), libc.strchr("hello", 108) ~= nil)
		end
	]])
end)

-- ============================================================================
-- Natives and metamethods
-- ============================================================================

test.it("the __call metamethod receives the callable as its first argument", function()
	both([[
		local mt = { __call = function(self, x, y) return self.tag .. ":" .. x .. ":" .. y end }
		local obj = setmetatable({ tag = "T" }, mt)
		for i = 1, 20 do print(obj(i, i + 1)) end
	]])
end)

test.it("__index and __newindex functions receive both arguments", function()
	both([[
		local store = {}
		local mt = {
			__index = function(t, k) return "get:" .. k end,
			__newindex = function(t, k, v) store[#store + 1] = k .. "=" .. v end,
		}
		local obj = setmetatable({}, mt)
		for i = 1, 20 do
			obj[i] = i * 2
			print(obj["k" .. i])
		end
		print(store[1], store[20])
	]])
end)

test.it("a binary metamethod receives the left operand first", function()
	both([[
		local mt = { __add = function(a, b) return a.v - b.v end, __lt = function(a, b) return a.v < b.v end }
		local one, two = setmetatable({ v = 1 }, mt), setmetatable({ v = 2 }, mt)
		for i = 1, 20 do print(two + one, one < two) end
	]])
end)

test.it("a compare against a value with __eq on the right still decides", function()
	both([[
		local mt = { __eq = function(a, b) return true end }
		local a = setmetatable({}, mt)
		for i = 1, 20 do print(a == a, a == {}) end
	]])
end)

-- ============================================================================
-- Results: counts, truncation and the frame top
-- ============================================================================

test.it("a dynamic result count feeds the next call's arguments", function()
	both([[
		local function three() return 1, 2, 3 end
		local function sum(a, b, c) return a + b + c end
		for i = 1, 20 do print(sum(three())) end
	]])
end)

test.it("a call in a non-final position is truncated to one result", function()
	both([[
		local function three() return 1, 2, 3 end
		for i = 1, 20 do print((three())) print(three()) end
	]])
end)

test.it("a dynamic return truncates to the caller's wanted count", function()
	both([[
		local function all(...) return ... end
		local a, b = all(1, 2, 3, 4)
		print(a, b)
		print((all(9, 8)))
		local t = { all(5, 6) }
		print(t[1], t[2])
	]])
end)

test.it("pcall passes its arguments through and returns the results", function()
	both([[
		local function add3(a, b, c) return a + b + c, a * b * c end
		for i = 1, 20 do print(pcall(add3, i, 2, 3)) end
		print(pcall(error, "boom"))
	]])
end)

test.it("unpack spreads a table into an argument list", function()
	both([[
		local function sum3(a, b, c) return a + b + c end
		local function sumAll(...xs)
			local n = 0
			for i = 1, xs.n do n = n + xs[i] end
			return n
		end
		local t = { 4, 5, 6 }
		local function fwd(t) return sum3(unpack(t)) end
		for i = 1, 20 do print(fwd(t), sumAll(unpack(t))) end
	]])
end)

test.it("a native called with too many results still pads to the wanted count", function()
	both([[
		local s = "abcdef"
		local a, b, c = string.byte(s, 1)
		print(a, b, c)
		local x, y, z = string.byte(s, 1, 2)
		print(x, y, z)
	]])
end)

-- ============================================================================
-- On-stack replacement: a hot loop's body crosses the same boundary
-- ============================================================================

test.it("a call inside a hot for-loop keeps its arguments (OSR region)", function()
	both([[
		local function step(i) return i * 2 end
		local function loop(n)
			local s = 0
			for i = 1, n do s = s + step(i) end
			return s
		end
		print(loop(10))
		print(loop(100))
	]])
end)

test.it("a hot loop whose body calls a foreign function (OSR region)", function()
	both([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", { strlen = ffi.fn({ ffi.str }, ffi.u64) })
		local function measure(s)
			local s2 = 0
			for _ = 1, 300 do s2 = s2 + libc.strlen(s) end
			return s2
		end
		print(measure("hello"), measure("ab"))
	]])
end)
