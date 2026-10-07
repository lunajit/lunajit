-- The method JIT (src/jit): jit.compile() turns a chunk's bytecode into
-- x86-64 machine code; the VM's call() runs it and falls back to the
-- interpreter when the code bails out.
--
-- Two layers of tests:
--
--   1. Host: the pure half of the jit (ljbc decoding and code generation)
--      runs on the host toolchain; the generated code executes through
--      LuaJIT's ffi. Skipped when the ffi is not available.
--   2. End-to-end: programs run on the lj VM binary, compiled with the Lua
--      compiler and fed to stdin as ljbc images.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local jitm    = require("lj.jit")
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
---@return string  stdout minus the trailing newline
local function out(src)
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = bytecode(src) })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

--- Runs `expr` through print() so multiple results are visible.
---@param expr string
---@param prelude? string
---@return string
local function p(expr, prelude)
	return out((prelude or "") .. " print(" .. expr .. ")")
end

-- ============================================================================
-- Host: ljbc decoding and code generation
-- ============================================================================

test.it("decodes an ljbc image", function()
	local proto = jitm._decode(bytecode("local a, b = ... return a * 2 + b"))
	test.equal(proto.numParams, 0)
	test.equal(proto.numUpvals, 0)
	-- a * 2 folds into MULK, so there is no separate constant LOADK.
	test.equal(#proto.ops, 5)
	test.equal(#proto.consts, 1)
	-- The number constant 2 stays as its raw 8 bytes.
	test.equal(type(proto.consts[1]), "string")
	test.equal(#proto.consts[1], 8)
end)

test.it("decodes and skips nested protos and strings", function()
	local proto = jitm._decode(bytecode("local s = 'x' local function f() return 1 end return s"))
	test.equal(#proto.consts, 2)
	test.falsy(proto.consts[1])   -- the string
	test.falsy(proto.consts[2])   -- the nested proto
end)

test.it("rejects non-ljbc input", function()
	local ok, err = pcall(jitm._decode, "return 1")
	test.falsy(ok)
	test.includes(err, "not an ljbc image")
end)

test.it("rejects unsupported ops", function()
	local ok, err = pcall(function()
		return jitm._compileProto(jitm._decode(bytecode("local t = {} return t")))
	end)
	test.falsy(ok)
	test.includes(err, "jit: unsupported op")
end)

test.it("rejects string and function constants", function()
	local ok, err = pcall(function()
		return jitm._compileProto(jitm._decode(bytecode("return 'x'"))
		)
	end)
	test.falsy(ok)
	test.includes(err, "jit: only number, boolean, nil and string constants")
end)

-- ------------------------------------------------------------ host execution
--
-- Generated code runs through LuaJIT's ffi, like in tests/asm.test.lua, but
-- with the jit calling convention: fn(args, nargs, ret, consts) where args
-- and ret are NaN-boxed Values (a number's Value is its double bits).

local hasFfi, ffi = pcall(require, "ffi")
local canExec = hasFfi and ffi and jit and jit.arch == "x64"
if canExec then
	local ok = pcall(ffi.cdef, [[
		void *mmap(void *, size_t, int, int, int, long);
		int mprotect(void *, size_t, int);
		typedef int (*jitfn_t)(uint64_t *args, int nargs, uint64_t *ret, const void *consts);
	]])
	canExec = ok and pcall(function() ffi.C.mmap(nil, 4096, 3, 0x22, -1, 0) end)
end

local NIL_BOX   = 0x7FFC000000000001ULL   -- the NaN-boxed nil
local FALSE_BOX = 0x7FFC000000000002ULL
local TRUE_BOX  = 0x7FFC000000000003ULL

--- Compiles `src` with the jit and calls the code with the given numbers.
--- Returns the result count and the raw 64-bit result Values.
local function call(src, ...)
	local proto = jitm._decode(bytecode(src))
	local code, consts = jitm._compileProto(proto)
	local p = ffi.C.mmap(nil, 4096, 3, 0x22, -1, 0)
	assert(tonumber(ffi.cast("intptr_t", p)) ~= -1, "mmap failed")
	ffi.copy(p, code, #code)
	ffi.C.mprotect(p, 4096, 5)
	local fn = ffi.cast("jitfn_t", p)
	local vals = { ... }
	local dargs = ffi.new("double[?]", #vals, vals)
	local ret = ffi.new("uint64_t[8]")
	local cbuf = ffi.new("uint8_t[?]", math.max(#consts, 1))
	ffi.copy(cbuf, consts, #consts)
	local n = fn(ffi.cast("uint64_t*", dargs), #vals, ret, cbuf)
	return n, ret
end

--- Like call, but the results read as numbers.
local function run(src, ...)
	local n, ret = call(src, ...)
	local dout = ffi.cast("double*", ret)
	return n, dout[0], dout[1]
end

--- Like call, but returns the first raw result Values (for booleans/nil).
local function runBits(src, ...)
	local n, ret = call(src, ...)
	return n, ret[0], ret[1], ret[2]
end

local it = test.skipIf(not canExec)

it("executes: a * 2 + b", function()
	local n, r = run("local a, b = ... return a * 2 + b", 3, 4)
	test.equal(n, 1)
	test.equal(r, 10)
end)

it("executes: several results", function()
	local n, x, y = run("local a, b = ... return a + b, a - b", 7, 3)
	test.equal(n, 2)
	test.equal(x, 10)
	test.equal(y, 4)
end)

it("executes: constants only, no arguments", function()
	local n, r = run("return 42")
	test.equal(n, 1)
	test.equal(r, 42)
end)

it("executes: division and float constants", function()
	local n, r = run("local a = ... return a / 3 + 0.5", 10)
	test.equal(n, 1)
	test.equal(r, 10 / 3 + 0.5)
end)

it("executes: unary minus flips the sign bit exactly", function()
	local n, r = run("local a = ... return -a", 0)
	test.equal(n, 1)
	test.equal(1 / r, -math.huge)   -- -0, not 0
	local _, r2 = run("local a = ... return -a", 5)
	test.equal(r2, -5)
end)

it("executes: numeric for loops", function()
	local n, r = run("local s = 0 for i = 1, 10 do s = s + i end return s")
	test.equal(n, 1)
	test.equal(r, 55)

	local _, r2 = run("local s = 0 for i = 10, 1, -2 do s = s + i end return s")
	test.equal(r2, 10 + 8 + 6 + 4 + 2)

	local _, r3 = run("local s = 0 for i = 1, 2, 0.5 do s = s + i end return s")
	test.equal(r3, 1 + 1.5 + 2)

	-- A NaN step runs the body once, exactly like the interpreter.
	local _, r4 = run("local s = 0 for i = 1, 3, 0/0 do s = s + i end return s")
	test.equal(r4, 1)
end)

it("executes: an empty range never runs the body", function()
	local n, r = run("local s = 7 for i = 1, 0 do s = s + i end return s")
	test.equal(n, 1)
	test.equal(r, 7)
	local _, r2 = run("local s = 7 for i = 1, 3, -1 do s = s + i end return s")
	test.equal(r2, 7)
end)

it("executes: while loops with comparisons and break", function()
	local n, r = run("local i = 1 while i <= 10 do i = i + 1 end return i")
	test.equal(n, 1)
	test.equal(r, 11)
	local _, r2 = run("local a = ... while true do a = a - 1 if a == 0 then break end end return a", 5)
	test.equal(r2, 0)
end)

it("executes: if/else through LT and JF", function()
	local _, r = run("local a, b = ... if a < b then return a else return b end", 3, 9)
	test.equal(r, 3)
	local _, r2 = run("local a, b = ... if a < b then return a else return b end", 9, 3)
	test.equal(r2, 3)
end)

it("executes: comparisons and NOT produce boxed booleans", function()
	local n, eq, lt, nt = runBits("return 1 == 1, 1 < 2, not 0")
	test.equal(n, 3)
	test.equal(eq, TRUE_BOX)
	test.equal(lt, TRUE_BOX)
	-- 0 is truthy, so not 0 is false.
	test.equal(nt, FALSE_BOX)
end)

it("executes: EQ is lj's bit equality", function()
	-- -0.0 and 0.0 differ in bits, so they are unequal without bailing.
	local n, r = runBits("return 0 == -0.0")
	test.equal(n, 1)
	test.equal(r, FALSE_BOX)
	local n2, r2 = runBits("return nil == nil")
	test.equal(n2, 1)
	test.equal(r2, TRUE_BOX)
end)

it("bails when arithmetic meets a boolean", function()
	local n = run("local a = ... return a + (a < 2)", 1)
	test.equal(n, -1)
end)

it("bails when a for bound is not a number", function()
	local n = run("for i = 1, 1 == 1 do end return 0")
	test.equal(n, -1)
end)

it("bails when the loop counter turns non-numeric", function()
	local n = run("for i = 1, 3 do i = i == 2 end return 1")
	test.equal(n, -1)
end)

it("executes: a non-number argument bails out with -1", function()
	local proto = jitm._decode(bytecode("local a = ... return a * 2"))
	local code, consts = jitm._compileProto(proto)
	local p = ffi.C.mmap(nil, 4096, 3, 0x22, -1, 0)
	ffi.copy(p, code, #code)
	ffi.C.mprotect(p, 4096, 5)
	local fn = ffi.cast("jitfn_t", p)
	local args = ffi.new("uint64_t[1]", NIL_BOX)
	local ret = ffi.new("uint64_t[1]")
	local cbuf = ffi.new("uint8_t[?]", math.max(#consts, 1))
	ffi.copy(cbuf, consts, #consts)
	test.equal(fn(args, 1, ret, cbuf), -1)
	-- Fewer arguments than the vararg wants also bails.
	test.equal(fn(args, 0, ret, cbuf), -1)
end)

-- ============================================================================
-- End-to-end on the lj VM
-- ============================================================================

test.it("jit is a global with compile", function()
	test.equal(p("type(jit), type(jit.compile)"), "table\tfunction")
end)

test.it("compiled chunks compute like the interpreter", function()
	test.equal(p("f(3, 4)", "local f = jit.compile('local a, b = ... return a * 2 + b')"), "10")
	test.equal(p("f(7, 3)", "local f = jit.compile('local a, b = ... return a + b, a - b')"), "10\t4")
	test.equal(p("jit.compile('return 42')()"), "42")
	test.equal(p("f(0.5)", "local f = jit.compile('local a = ... return a + 1.5')"), "2")
end)

test.it("extra arguments are ignored", function()
	test.equal(p("f(3, 4, 99)", "local f = jit.compile('local a, b = ... return a * 2 + b')"), "10")
end)

test.it("the VM counts calls and bails in the struct", function()
	test.equal(out([[
		local f = jit.compile('local a = ... return a * 2')
		f(3)
		print(f.calls, f.bails)
		pcall(f, 'x')
		print(f.calls, f.bails)
		f(4)
		print(f.calls, f.bails)
	]]), "1\t0\n2\t1\n3\t1")
end)

test.it("a non-number argument bails out to the interpreter's error", function()
	test.equal(
		p("select(2, pcall(f, 'x'))", "local f = jit.compile('local a = ... return a * 2')"),
		"attempt to perform arithmetic on a non-number")
	test.equal(
		p("select(2, pcall(f, 'x'))", "local f = jit.compile('local a = ... return -a')"),
		"attempt to negate a non-number")
end)

test.it("fewer arguments bail out to the interpreter", function()
	test.equal(
		p("select(2, pcall(f, 1))", "local f = jit.compile('local a, b = ... return a + b')"),
		"attempt to perform arithmetic on a non-number")
	-- ...but when the missing value is never used in arithmetic, the result is fine.
	test.equal(p("f(5)", "local f = jit.compile('local a, b = ... return a')"), "5")
end)

test.it("a function that keeps bailing is blacklisted and stays correct", function()
	test.equal(out([[
		local f = jit.compile('local a = ... return a * 2')
		for i = 1, 30 do pcall(f, 'x') end
		print(f.bails)
		print(f(21))
	]]), "17\n42")
end)

test.it("the fallback closure survives garbage collections", function()
	test.equal(out([[
		local f = jit.compile('local a = ... return a + 1')
		for i = 1, 2000 do local t = { i, i + 1 } end
		pcall(f, {})
		for i = 1, 2000 do local t = { i, i + 1 } end
		print(f(41))
	]]), "42")
end)

test.it("jit.compile accepts an ljbc image directly", function()
	test.equal(p("f(1)", "local bc = loadbc('local a = ... return a + 1') local f = jit.compile(bc)"), "2")
end)

test.it("jit.compile reports syntax errors", function()
	test.includes(p("select(2, pcall(jit.compile, 'return ('))"), "=(jit)")
end)

test.it("compiled functions work through pcall and multiple assignment", function()
	test.equal(out([[
		local f = jit.compile('local a, b = ... return a + b, a * b')
		local s, pr = f(4, 5)
		print(s, pr)
		local ok, res = pcall(f, 2, 3)
		print(ok, res)
	]]), "9\t20\ntrue\t5")
end)

-- ============================================================================
-- End-to-end: loops (stage 3)
-- ============================================================================

test.it("compiled numeric for loops compute like the interpreter", function()
	test.equal(p("f()", "local f = jit.compile('local s = 0 for i = 1, 10 do s = s + i end return s')"), "55")
	test.equal(p("f()", "local f = jit.compile('local s = 0 for i = 10, 1, -2 do s = s + i end return s')"), "30")
	test.equal(p("f()", "local f = jit.compile('local s = 0 for i = 1, 2, 0.5 do s = s + i end return s')"), "4.5")
	-- An empty range never runs the body.
	test.equal(p("f()", "local f = jit.compile('local s = 0 for i = 1, 0 do s = 99 end return s')"), "0")
	-- A NaN step runs the body once, exactly like the interpreter.
	test.equal(p("f()", "local f = jit.compile('local s = 0 for i = 1, 3, 0/0 do s = s + i end return s')"), "1")
	-- Fibonacci through a loop with several live registers.
	test.equal(p("f(10)",
		"local f = jit.compile('local n = ... local a, b = 0, 1 for i = 1, n do a, b = b, a + b end return a')"), "55")
end)

test.it("compiled while loops compute like the interpreter", function()
	test.equal(p("f()", "local f = jit.compile('local i = 1 while i <= 10 do i = i + 1 end return i')"), "11")
	test.equal(p("f(100)",
		"local f = jit.compile('local a = ... while true do a = a - 1 if a == 0 then break end end return a')"), "0")
	-- Collatz through float division: 27/2*2 == 27 is exactly true, so the
	-- halving branch runs more often than integer arithmetic would suggest;
	-- the point is that the jit follows the interpreter bit for bit.
	local collatz = "local f = jit.compile('local n = ... "
		.. "local steps = 0 while n ~= 1 do "
		.. "if n / 2 * 2 == n then n = n / 2 else n = 3 * n + 1 end "
		.. "steps = steps + 1 end return steps')"
	test.equal(p("f(27)", collatz), "1075")
end)

test.it("compiled bitwise ops match the interpreter bit for bit", function()
	-- band / bor / bxor / bnot on plain integers.
	test.equal(p("f(12, 10)",
		"local f = jit.compile('local a, b = ... return a & b, a | b, a ~ b, ~a')"), "8\t14\t6\t-13")
	-- Shift counts mask to 6 bits: 65 is 1, 69 is 5.
	test.equal(p("f()",
		"local f = jit.compile('return 1 << 3, 1 << 65, 256 >> 4, 256 >> 69')"), "8\t2\t16\t8")
	-- >> is the logical shift, ~>> the arithmetic one.
	test.equal(p("f(-8)",
		"local f = jit.compile('local a = ... return a >> 1, a ~>> 1')"), "9.2233720368548e+18\t-4")
	-- Operands convert like C's (int64_t)x: truncation toward zero, so
	-- 7.9 becomes 7 and -7.9 becomes -7 (whose two's complement & 7 is 1).
	test.equal(p("f(7.9, -7.9)", "local f = jit.compile('local a, b = ... return a & 7, b & 7')"), "7\t1")
	-- A non-number operand bails to the interpreter, whose coercion then
	-- applies (a numeric string is a valid operand there).
	test.equal(out([[
		local f = jit.compile('local a, b = ... return a & b')
		print(f('10', 3), f.bails)
	]]), "2\t1")
end)

test.it("compiled pow is a bare call to libm's pow", function()
	-- Each result on its own line: a non-final call in an expression list
	-- truncates to one value, like everywhere else in Lua.
	test.equal(out([[
		local f = jit.compile('local a = ... return a ^ 10, a ^ 0.5, a ^ -2, (-a) ^ 3')
		print(f(2))
		print(f.bails)
	]]), "1024\t1.4142135623731\t0.25\t-8\n0")
end)

test.it("compiled mod and floor division match the interpreter", function()
	test.equal(out([[
		local f = jit.compile('local a = ... return a % 3, a // 3')
		print(f(7))
		print(f(-7))
		print(f(7.5))
	]]), "1\t2\n2\t-3\n1.5\t2")
end)

test.it("bitwise ops and pow compile inside hot loops", function()
	-- xorshift: shifts and xors through 100 iterations.
	test.equal(p("f()",
		"local f = jit.compile('local x = 88172645463325252 for i = 1, 100 do "
		.. "x = x ~ (x << 13) x = x ~ (x >> 7) x = x ~ (x << 17) end return x')"), "2.6713342238799e+18")
	test.equal(p("f()",
		"local f = jit.compile('local s = 0 for i = 1, 1000 do s = s + (i & 0xFF) ^ 2 end return s')"), "20868380")
end)

test.it("compiled type() is a bit test, not a call", function()
	-- Every kind maps to its interned string exactly like the native type().
	test.equal(p("f(1), f('x'), f(nil), f(true), f({}), f(function() end), f(1.5), f(0/0)",
		"local f = jit.compile('local v = ... return type(v)')"),
		"number\tstring\tnil\tboolean\ttable\tfunction\tnumber\tnumber")
	-- The result feeds arithmetic without ever calling into the VM.
	test.equal(p("f()",
		"local f = jit.compile('local s = 0 for i = 1, 1000 do "
		.. "if type(i % 2) == \"number\" then s = s + 1 end end return s')"), "1000")
end)

test.it("type() in a hot loop compiles and matches the interpreter", function()
	test.equal(out([[
		local vals = { 1, "s", nil, true }
		local n = 0
		for i = 1, 100000 do
			local v = vals[i % 4 + 1]
			if type(v) == "number" then n = n + 1
			elseif type(v) == "string" then n = n + 2
			elseif type(v) == "boolean" then n = n + 4
			else n = n + 5 end
		end
		print(n)
	]]), "300000")
end)

test.it("an upvalue ffi call in a hot loop compiles to a bare call", function()
	-- libc.memcpy is module-local (an upvalue of the closure); the JIT
	-- reflects it through the live closure at compile time and inlines the
	-- call. The loop back-edges cross the hot threshold in one call.
	test.equal(out([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", {
			memcpy = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.ptr),
			malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
			free = ffi.fn({ ffi.ptr }, ffi.void),
		})
		local function f(n)
			local buf = ffi.gc(libc.malloc(64), libc.free)
			local s = "hello"
			for i = 1, n do libc.memcpy(buf, s, 5) end
			return ffi.string(buf, 5)
		end
		print(f(100))
		print(jit.iscompiled(f))
	]]), "hello\ntrue")
end)

test.it("compiled comparisons produce lj booleans", function()
	test.equal(p("f(1, 2)", "local f = jit.compile('local a, b = ... return a < b, a == b, not a')"), "true\tfalse\tfalse")
	-- Bit equality: -0.0 and 0.0 are unequal, and nil equals itself.
	test.equal(p("f()", "local f = jit.compile('return 0 == -0.0, nil == nil')"), "false\ttrue")
end)

test.it("compiled if/else picks the right branch", function()
	test.equal(p("f(3, 9), f(9, 3)",
		"local f = jit.compile('local a, b = ... if a < b then return a else return b end')"), "3\t3")
end)

test.it("a non-numeric for bound bails out to the interpreter's error", function()
	test.includes(
		p("select(2, pcall(f))", "local f = jit.compile('for i = 1, 1 == 1 do end')"),
		"'for' limit must be a number")
	test.includes(
		p("select(2, pcall(f, 'x'))", "local f = jit.compile('local x = ... for i = x, 3 do end')"),
		"'for' initial value must be a number")
end)

test.it("a loop counter that turns non-numeric bails out", function()
	test.includes(
		p("select(2, pcall(f))", "local f = jit.compile('for i = 1, 3 do i = i == 2 end')"),
		"'for' counter must be a number")
end)

test.it("a bailing loop counts bails and gets blacklisted, staying correct", function()
	test.equal(out([[
		local f = jit.compile('local a = ... return a + (a < 2)')
		for i = 1, 30 do pcall(f, 1) end
		print(f.bails)
		print(select(2, pcall(f, 1)))
	]]), "17\nattempt to perform arithmetic on a non-number")
end)

test.it("loops give the same answers compiled and interpreted", function()
	test.equal(out([[
		local src = 'local n = ... local s = 0 for i = 1, n, 3 do s = s + i * 2 end return s'
		local f = jit.compile(src)
		local g = load(src)
		print(f(20), g(20))
		print(f.calls, f.bails)
	]]), "140\t140\n1\t0")
end)

-- ============================================================================
-- End-to-end: inlined foreign calls (stage 3)
--
-- A call to a bound foreign function with an all-f64 signature (the whole
-- math library is that) compiles to a bare SysV call to its address.
-- ============================================================================

test.it("calls to f64 ffi functions become bare machine-code calls", function()
	test.equal(p("f(2.7), f(-2.3), f.calls, f.bails",
		"local f = jit.compile('local x = ... return math.floor(x)')"), "2\t-3\t2\t0")
	-- sqrt inside a numeric loop: bit-identical to the interpreter.
	test.equal(out([[
		local src = 'local x = ... local s = 0 for i = 1, 100 do s = s + math.sqrt(i * x) end return s'
		local f = jit.compile(src)
		local g = load(src)
		print(f(2.5), g(2.5))
		print(f.calls, f.bails)
	]]), "1061.6761386276\t1061.6761386276\n1\t0")
end)

test.it("inlined calls pass several double arguments", function()
	test.equal(out([[
		local libc = ffi.lib("c", { pow = ffi.fn({ ffi.f64, ffi.f64 }, ffi.f64) })
		mypow = { pow = libc.pow }
		local f = jit.compile('local a, b = ... return mypow.pow(a, b)')
		print(f(2, 10), f(3, 3), f.bails)
	]]), "1024\t27\t0")
end)

test.it("an inlined call with no wanted results still runs", function()
	test.equal(p("f(5.5)",
		"local f = jit.compile('local x = ... math.floor(x) return x')"), "5.5")
end)

test.it("nested inlined calls", function()
	test.equal(p("f(16)",
		"local f = jit.compile('local x = ... return math.floor(math.sqrt(x) + 0.5)')"), "4")
end)

test.it("a non-number argument to an inlined call bails out", function()
	test.equal(
		p("select(2, pcall(f, 'x'))", "local f = jit.compile('local x = ... return math.floor(x)')"),
		"ffi: a number argument expected")
end)

test.it("a shadowed global is honored at runtime, never a wrong call", function()
	test.equal(out([[
		local real = math.floor
		math.floor = function(x) return 999 end
		local f = jit.compile('local x = ... return math.floor(x)')
		print(f(2))
		math.floor = real
	]]), "999")
end)

-- The callee reached through a bare upvalue (`local floor = math.floor` then
-- `floor(x)`) is the shape the module-local call actually compiles to, and
-- the only one whose chain op can stay live code — so it is the one shape
-- whose callee can be guarded rather than baked blindly.

test.it("a call through an upvalue inlines, and the upvalue is guarded", function()
	-- Reassigning the upvalue must take effect immediately: the emitted call
	-- compares the register against the FFun it resolved and takes the
	-- generic path when they differ.
	test.equal(out([[
		local f = math.floor
		local function loop(n)
			local acc = 0
			for i = 1, n do acc = acc + f(i * 1.5) end
			return acc
		end
		print(loop(300))       -- hot: the loop compiles into a region
		f = math.ceil          -- rebind the upvalue the region guarded
		print(loop(300))
		local function ref(g) local a = 0 for i = 1, 300 do a = a + g(i * 1.5) end return a end
		print(ref(math.ceil) == loop(300))
	]]), "67650\n67800\ntrue")
end)

test.it("an upvalue call is inlined, not routed through the runtime helper", function()
	-- The profile counts calls into jitRtCall; an inlined foreign call makes
	-- none.  20000 iterations is well past the hot threshold.
	local code, stdout = process.exec(VM, { "-" }, {
		stdin = bytecode([[
			local f = math.floor
			local acc = 0
			for i = 1, 20000 do acc = acc + f(i * 1.5) end
			print(acc)
		]]),
		env = { LJ_PROFILE = "1" },
	})
	test.equal(code, 0)
	test.equal(stdout:match("([^\n]*)\n") or "", "300010000")
	test.equal((stdout or ""):match("    call +%d+") == nil, true)
end)

test.it("a region bail reports the op to resume at, so nothing is re-run", function()
	-- The EQ op used to jump straight to the bail label without leaving a
	-- resume pc in rax.  In a region that meant the VM read whatever the last
	-- call had left there: a non-positive continuation made it assume the
	-- loop was done and re-run the iteration from the loop head, committing
	-- its side effects twice.  A cdata operand is what makes EQ bail.
	test.equal(out([[
		local p = ffi.cast(ffi.ptr, 0)   -- never nil, so EQ must decide by value
		local n = 0
		for i = 1, 2000 do
			if p ~= nil then n = n + 1 end
		end
		print(n)
	]]), "2000")
	-- Same shape with a running sum, where a duplicated iteration shows up as
	-- a wrong number rather than a wrong count.
	test.equal(out([[
		local p = ffi.cast(ffi.ptr, 0)
		local acc = 0
		for i = 1, 500 do
			acc = acc + math.floor(i * 1.5)
			if p ~= nil then acc = acc + 0 end
		end
		print(acc)
	]]), "187750")
	-- Two tables: the interpreter decides, so that bails too.
	test.equal(out([[
		local a, b = {}, {}
		local n = 0
		for i = 1, 2000 do
			if a == b then n = n + 1 end
		end
		print(n)
	]]), "0")
end)

test.it("every signature lj binds inlines, not just the double ones", function()
	-- One hot loop exercising f64, f32, i32, i64, u64 and ptr parameters and
	-- results.  The profile counts calls into jitRtCall; an inlined foreign
	-- call makes none of them, whatever the SysV register class.
	local code, stdout = process.exec(VM, { "-" }, {
		stdin = bytecode([[
			local libc = ffi.lib("c", {
				floor   = ffi.fn({ ffi.f64 }, ffi.f64),
				sqrtf   = ffi.fn({ ffi.f32 }, ffi.f32),
				toupper = ffi.fn({ ffi.i32 }, ffi.i32),
				llabs   = ffi.fn({ ffi.i64 }, ffi.i64),
				strlen  = ffi.fn({ ffi.str }, ffi.u64),
			})
			local function run(n)
				local d, f, i, l, u = 0, 0, 0, 0, 0
				local s = string.rep("x", 8)
				for k = 1, n do
					d = d + libc.floor(k * 1.5)
					f = f + libc.sqrtf(k * 4.0)
					i = i + libc.toupper(97)
					l = l + libc.llabs(-7)
					u = u + libc.strlen(s)
				end
				return d, i, l, u
			end
			print(run(20000))
		]]),
		env = { LJ_PROFILE = "1" },
	})
	test.equal(code, 0)
	test.equal(stdout:match("([^\n]*)\n") or "", "300010000\t1300000\t140000\t160000")
	test.equal((stdout or ""):match("    call +%d+") == nil, true)
end)

test.it("a local held callee inlines too, MOVE hop and all", function()
	-- At the top level of a chunk the callee is a local, so the compiler
	-- copies it into the call's base register first:
	-- `GETFIELD R1, R2, K; MOVE R7, R1; CALL R7, ...`.  The trace follows
	-- that hop to the table walk that produced R1.  Without it a script's
	-- main loop — the most common place a hot loop lives — stayed on the
	-- generic runtime call.
	local code, stdout = process.exec(VM, { "-" }, {
		stdin = bytecode([[
			local f = math.floor
			local acc = 0
			for i = 1, 20000 do acc = acc + f(i * 1.5) end
			print(acc)
		]]),
		env = { LJ_PROFILE = "1" },
	})
	test.equal(code, 0)
	test.equal(stdout:match("([^\n]*)\n") or "", "300010000")
	test.equal((stdout or ""):match("    call +%d+") == nil, true)
	-- A local that is reassigned between runs of the loop still has to win:
	-- the shape is baked, so the region has to be re-entered to see it.
	test.equal(out([[
		local f = math.floor
		local function loop(n)
			local acc = 0
			for i = 1, n do acc = acc + f(i * 1.5) end
			return acc
		end
		print(loop(300))
		f = math.ceil
		print(loop(300))
	]]), "67650\n67800")
end)

test.it("an upvalue rebind mid-call is seen by the guard", function()
	-- The GETUPV stays live code inside the compiled loop, so the guard
	-- re-reads it on every iteration rather than once per region entry.
	test.equal(out([[
		local f = math.floor
		local function loop(n)
			local acc = 0
			for i = 1, n do
				acc = acc + f(i * 1.5)
				if i == 150 then f = math.ceil end
			end
			return acc
		end
		local got = loop(300)
		local function ref()
			local a = 0
			for i = 1, 300 do a = a + (i <= 150 and math.floor(i * 1.5) or math.ceil(i * 1.5)) end
			return a
		end
		print(got, ref(), got == ref())
	]]), "67725\t67725\ttrue")
end)

test.it("a region is shared by every closure of its proto, and the guard holds", function()
	-- The compiled region hangs off the Proto, not the closure, but a
	-- bare-upvalue callee is resolved through the closure that triggered the
	-- compile.  A second closure of the same proto resolves a different
	-- function, so its first run has to fail the check and stay correct.
	test.equal(out([[
		local function make(f)
			return function(n)
				local acc = 0
				for i = 1, n do acc = acc + f(i * 1.5) end
				return acc
			end
		end
		local a, b = make(math.floor), make(math.ceil)
		print(a(100000))   -- hot: compiles the region against floor
		local function ref(g)
			local s = 0
			for i = 1, 1000 do s = s + g(i * 1.5) end
			return s
		end
		print(b(1000) == ref(math.ceil), a(1000) == ref(math.floor))
	]]), "7500050000\ntrue\ttrue")
end)

test.it("an upvalue the body reassigns is never cached in the prologue", function()
	-- A SETUPV in the body is what makes a region unsealed: the prologue may
	-- not latch the callee, because the body itself can change it.
	test.equal(out([[
		local f
		local function loop(n)
			local acc = 0
			for i = 1, n do
				if i == 200 then f = math.ceil end
				acc = acc + f(i * 1.5)
			end
			return acc
		end
		local want = 0
		for i = 1, 400 do
			want = want + (i < 200 and math.floor(i * 1.5) or math.ceil(i * 1.5))
		end
		f = math.floor
		print(loop(400), want)
		f = math.floor
		print(loop(400) == want)
	]]), "120300\t120300\ntrue")
end)

-- ============================================================================
-- End-to-end: runtime calls (tables, globals, concat, strings)
--
-- GETTAB/SETTAB/NEWTAB/CONCAT/LEN compile to bare calls into the VM's jitRt*
-- helpers, whose addresses the jit.rt native publishes.
-- ============================================================================

test.it("compiled chunks read and write tables", function()
	test.equal(out([[
		local f = jit.compile('local t = ... t[1] = t[1] + 1 return t[1]')
		local t = { 41 }
		print(f(t), t[1], f.calls, f.bails)
	]]), "42\t42\t1\t0")
	-- Hash-part keys and string constants (t.x is LOADK "x" + GETTAB).
	test.equal(out([[
		local f = jit.compile('local t = ... t.x = t.x * 2 return t.x')
		print(f({ x = 21 }))
	]]), "42")
	-- NEWTAB and a field written then read.
	test.equal(p("f()", "local f = jit.compile('local t = {} t[2] = 19 t.x = 4 return t[2] + t.x')"), "23")
end)

test.it("compiled writes respect seal and freeze", function()
	-- The inline SETTAB fast path bails to the runtime helper for flagged
	-- tables, which enforces exactly like the interpreter: sealed tables
	-- keep their existing keys writable, frozen tables reject every store.
	test.equal(out([[
		local f = jit.compile('local t = ... t[1] = t[1] + 1 return t[1]')
		local s = table.seal({ 10 })
		print(f(s), s[1], f.bails)
	]]), "11\t11\t0")
	test.equal(out([[
		local f = jit.compile('local t = ... t[2] = 99 return 0')
		print(select(2, pcall(f, table.seal({ 1 }))))
	]]), "attempt to add a new field to a sealed table")
	test.equal(out([[
		local f = jit.compile('local t = ... t[1] = 99 return 0')
		print(select(2, pcall(f, table.freeze({ 1 }))))
	]]), "attempt to modify a frozen table")
end)

test.it("compiled chunks read and set globals", function()
	test.equal(out([[
		local f = jit.compile('g = (g or 40) + 1 return g')
		print(f(), f(), g, f.bails)
	]]), "41\t42\t42\t0")
end)

test.it("compiled concat produces strings", function()
	test.equal(out([[
		local f = jit.compile('local a = ... return a .. "!"')
		print(f('x'), f(41), f.bails)
	]]), "x!\t41!\t0")
	test.equal(p("f()", "local f = jit.compile('local s = \"a\" for i = 1, 3 do s = s .. i end return s')"), "a123")
end)

test.it("compiled len works on tables, strings and metamethods", function()
	test.equal(out([[
		local f = jit.compile('local t = ... return #t + #"abc"')
		print(f({ 1, 2, 3 }), f.bails)
	]]), "6\t0")
	-- __len runs exactly like in the interpreter.
	test.equal(out([[
		local f = jit.compile('local t = ... return #t')
		print(f(setmetatable({}, { __len = function() return 42 end })))
	]]), "42")
	-- A non-string/table errors exactly like the interpreter.
	test.equal(
		p("select(2, pcall(f, 5))", "local f = jit.compile('local a = ... return #a')"),
		"attempt to get length of a non-string/table value")
end)

test.it("compiled table access runs metamethods", function()
	test.equal(out([[
		local f = jit.compile('local t = ... return t.missing + t[1]')
		local t = setmetatable({ 10 }, { __index = function(t, k) return 32 end })
		print(f(t))
		local g = jit.compile('local t = ... t.new = 1 return 0')
		local log = {}
		local u = setmetatable({}, { __newindex = function(t, k, v) rawset(t, k, v * 2) end })
		g(u)
		print(u.new)
	]]), "42\n2")
end)

test.it("indexing a non-table errors exactly like the interpreter", function()
	test.equal(
		p("select(2, pcall(f, 5))", "local f = jit.compile('local a = ... return a.x')"),
		"attempt to index a non-table value")
	test.equal(
		p("select(2, pcall(f, {}))", "local f = jit.compile('local a = ... return a .. \"x\"')"),
		"attempt to concatenate a non-string value")
end)

test.it("compiled runtime calls survive garbage collections", function()
	test.equal(out([[
		local f = jit.compile('local t = ... return t.x .. t.y')
		local t = { x = 'a', y = 'b' }
		for i = 1, 2000 do local u = { i, i + 1 } end
		print(f(t))
	]]), "ab")
end)

test.it("a hot function with a table loop compiles itself", function()
	test.equal(out([[
		local function sum(t)
			local s = 0
			for i = 1, 100 do s = s + t[i] end
			return s
		end
		local t = {}
		for i = 1, 100 do t[i] = i end
		print(sum(t), jit.iscompiled(sum))
	]]), "5050\ttrue")
end)

-- ============================================================================
-- End-to-end: jit.watch (the compilation counter)
-- ============================================================================

test.it("jit.watch compiles after n calls and stays correct", function()
	test.equal(out([[
		local f = jit.watch('local a = ... return a * 2', 3)
		for i = 1, 10 do assert(f(i) == i * 2) end
		print(f(21))
	]]), "42")
end)

test.it("jit.watch keeps an uncompilable chunk interpreted", function()
	test.equal(out([[
		local f = jit.watch('local a = ... return #a', 1)
		print(f({1,2}), f({1,2,3}), f({}))
	]]), "2\t3\t0")
end)

-- ============================================================================
-- End-to-end: automatic hot compilation and jit.on/jit.off
-- ============================================================================

test.it("a hot for-loop compiles itself (on-stack replacement)", function()
	test.equal(out([[
		local function f()
			local s = 0
			for i = 1, 100 do s = s + i end
			return s
		end
		print(f(), jit.iscompiled(f))
	]]), "5050\ttrue")
end)

test.it("a hot parameterized recursive function compiles itself", function()
	test.equal(out([[
		local function fib(n)
			if n < 2 then return n end
			return fib(n - 1) + fib(n - 2)
		end
		print(fib(20), jit.iscompiled(fib))
	]]), "6765\ttrue")
end)

test.it("jit.off() keeps hot loops interpreted; jit.on() re-enables", function()
	test.equal(out([[
		local function f()
			local s = 0
			for i = 1, 100 do s = s + i end
			return s
		end
		jit.off()
		local a = f()
		local offCompiled = jit.iscompiled(f)
		jit.on()
		local b = f()
		print(a, b, offCompiled, jit.iscompiled(f))
	]]), "5050\t5050\tfalse\ttrue")
end)

test.it("jit.off(fn) permanently blacklists one function", function()
	test.equal(out([[
		local function f()
			local s = 0
			for i = 1, 100 do s = s + i end
			return s
		end
		jit.off(f)
		print(f(), jit.iscompiled(f))
		jit.on()
		print(f(), jit.iscompiled(f))
	]]), "5050\tfalse\n5050\tfalse")
end)

test.it("a guard failure inside a hot loop falls back exactly", function()
	test.equal(out([[
		local function f(x)
			local s = 0
			for i = 1, 100 do s = s + x end
			return s
		end
		print(f(2))
		print(pcall(f, "nope"))
	]]), "200\nfalse\tattempt to perform arithmetic on a non-number")
end)
