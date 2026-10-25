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
-- The two must print the same thing, except for the `jit.iscompiled` lines
-- that the representative cases below use to pin a specific compile.
--
-- "JIT on" means the LJ_NOJIT key is absent, not empty: the VM treats any
-- value, even "", as "interpreter only".  The profile report on stderr is
-- asserted to show that machine code really ran, because an LJ_NOJIT that
-- leaks into the JIT run otherwise makes every case below pass against the
-- interpreter.  Cases that print `jit.iscompiled(f)` expect false in the
-- interpreter run and true in the JIT run.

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

--- A VM invocation: stdout with the trailing newline removed, plus the raw
--- stderr (the profiler writes its report there).
---@class RunResult
---@field stdout string
---@field stderr string

--- Runs a chunk on the lj VM.  With `jitOn` unset the interpreter is pinned
--- by LJ_NOJIT=1; with it set the LJ_NOJIT key is omitted entirely, because
--- the VM treats even an empty value as "interpreter only".
---@param src string
---@param env? table<string, string>  extra environment (LJ_JIT_HOT, LJ_PROFILE, ...)
---@param jitOn? boolean
---@return RunResult
local function run(src, env, jitOn)
	local e = {}
	if not jitOn then e.LJ_NOJIT = "1" end
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src), env = e })
	if code ~= 0 then error("vm failed: " .. tostring(stderr)) end
	return {
		stdout = ((stdout or ""):gsub("\n$", "")),
		stderr = stderr or "",
	}
end

--- The same chunk with the JIT ON and the hot threshold low enough that the
--- compiled path is what produced the output.
---@param src string
---@param env? table<string, string>
---@return RunResult
local function runJit(src, env)
	local e = { LJ_JIT_HOT = "1" }
	for k, v in pairs(env or {}) do e[k] = v end
	return run(src, e, true)
end

--- Checks a chunk under the interpreter and under the JIT, and checks that
--- the two agree.  A chunk that prints nothing is a bug in the test, not a
--- passing case, so an empty result is rejected too.
---
--- The JIT run also sets LJ_PROFILE=1 and requires the report on stderr to
--- show that machine code ran or that a region was compiled.  Without that,
--- a leaked LJ_NOJIT makes the "JIT" side a second interpreter run and every
--- case passes vacuously.
---@param src string
---@param want? string  expected interpreter stdout; defaults to what it prints
---@param jitWant? string  expected JIT stdout; defaults to `want` (or the
---   interpreter's output).  Cases that print `jit.iscompiled(f)` use it.
local function both(src, want, jitWant)
	local interpreted = run(src)
	test.truthy(interpreted.stdout ~= "", "the chunk printed nothing")
	local compiled = runJit(src, { LJ_PROFILE = "1" })
	test.truthy(
		compiled.stderr:match("machine%-code calls: [1-9]")
			or compiled.stderr:match("regions compiled: [1-9]"),
		"the JIT did not compile or run any machine code; stderr:\n" .. compiled.stderr)
	if want then test.equal(interpreted.stdout, want) end
	test.equal(compiled.stdout, jitWant or want or interpreted.stdout)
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
		print(jit.iscompiled(count))
		local function brk()
			local i, s = 1, 0
			while i <= 100 do if i > 10 then break end s = s + i i = i + 1 end
			return i, s
		end
		print(brk())
		print(jit.iscompiled(brk))
		local function ret()
			local i = 1
			while true do if i > 7 then return i end i = i + 1 end
		end
		print(ret())
		print(jit.iscompiled(ret))
	]],
		"301\t300\nfalse\n11\t55\nfalse\n8\nfalse",
		"301\t300\ntrue\n11\t55\ntrue\n8\ntrue")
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
		print(jit.iscompiled(rep), jit.iscompiled(whi))
	]],
		"45150\t45150\ttrue\nfalse\tfalse",
		"45150\t45150\ttrue\ntrue\ttrue")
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
-- Live-register feedback (J1)
--
-- The VM's hot-loop trigger hands _hotloop the interpreter's live register
-- base and count (register -> reflect.liveRegister reads one read-only).
-- A region compile therefore sees the receiver and the current registers,
-- without changing what the compiled loop computes.  LJ_NOREGFEEDBACK=1 is
-- the bisection knob: the same chunk still compiles and prints the same
-- result, with no frame fed.
-- ============================================================================

local LIVE_REG_SRC = [[
	local ffi = require("ffi")
	local ok, jm = pcall(require, "lj.jit")
	local target
	local bump
	local seen, recvOk, argOk, regsOk = 0, false, false, false
	if ok then
		local reflect = require("lj.jit.reflect")
		local function protoRegs(fn)
			local p = reflect.peekPtr(ffi.addr(fn), 16)
			local n = math.floor(reflect.peek4(p, 16) / 65536) % 256
			return n == 0 and 256 or n
		end
		jm._regionProbe = function(closure, pc, regs, nregs)
			if closure ~= bump then return end
			seen = seen + 1
			local r1 = reflect.liveRegister(regs, 1, nregs)
			local r2 = reflect.liveRegister(regs, 2, nregs)
			if r1 and r1.kind == "table" then
				recvOk = (ffi.addr(target) - ffi.cast(ffi.ptr, r1.addr)) == 0
			end
			argOk = r2 ~= nil and r2.kind == "number" and r2.value == 300
			regsOk = nregs == protoRegs(bump)
		end
	end
	function bump(t, n)
		local s = 0
		for i = 1, n do s = s + i end
		return s + t.v
	end
	target = { v = 0 }
	print(bump(target, 300), seen, recvOk, argOk, regsOk)
]]

test.it("a region compile observes the live receiver and registers", function()
	both(LIVE_REG_SRC, "45150\t0\tfalse\tfalse\tfalse", "45150\t1\ttrue\ttrue\ttrue")
end)

test.it("LJ_NOREGFEEDBACK compiles the same region without a live frame", function()
	local r = runJit(LIVE_REG_SRC, { LJ_NOREGFEEDBACK = "1", LJ_PROFILE = "1" })
	test.equal(r.stdout, "45150\t1\tfalse\tfalse\tfalse")
	test.truthy(
		r.stderr:match("machine%-code calls: [1-9]")
			or r.stderr:match("regions compiled: [1-9]"),
		"no machine code ran under LJ_NOREGFEEDBACK; stderr:\n" .. r.stderr)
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
		print(jit.iscompiled(loop), jit.iscompiled(step))
	]],
		"110\n10100\nfalse\tfalse",
		"110\n10100\ntrue\ttrue")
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
		print(jit.iscompiled(measure))
	]],
		"1500\t600\nfalse",
		"1500\t600\ntrue")
end)
