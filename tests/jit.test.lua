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
	-- a * 2 folds into MULK, so there is no separate constant LOADK.  The
	-- chunk-end RET after the explicit return is unreachable, and the compiler
	-- peephole (B1) drops it, leaving four ops.
	test.equal(#proto.ops, 4)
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

it("executes: EQ uses IEEE numeric equality", function()
	-- Numbers compare by value: signed zero is equal, NaN is not.
	local n, r = runBits("return 0 == -0.0")
	test.equal(n, 1)
	test.equal(r, TRUE_BOX)
	local n2, r2 = runBits("return 0/0 == 0/0")
	test.equal(n2, 1)
	test.equal(r2, FALSE_BOX)
	local n3, r3 = runBits("return nil == nil")
	test.equal(n3, 1)
	test.equal(r3, TRUE_BOX)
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

test.it("compiled comparisons produce Lua booleans", function()
	test.equal(p("f(1, 2)", "local f = jit.compile('local a, b = ... return a < b, a == b, not a')"), "true\tfalse\tfalse")
	-- Numeric EQ follows IEEE: signed zero is equal and nil equals itself.
	test.equal(p("f()", "local f = jit.compile('return 0 == -0.0, nil == nil')"), "true\ttrue")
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

test.it("the add/new/dot chain runs inside the region when inlined", function()
	-- The methods chain (analysis/luainline.lua, emit/luainline.lua): p:add(q)
	-- followed by :dot(q).  The guards are on the callee *protos* and every
	-- upvalue is read from the live closure, so the chain stays inlined even
	-- when the loop's function is called again and builds a fresh Point table
	-- and fresh closures of the same protos -- which is exactly how the
	-- benchmark harness wraps a chunk (`function(n) ... end`).
	--
	-- The profile is the observable: the generic path allocates one table per
	-- iteration (newtab) and enters jitRtCall, while the inlined path only
	-- allocates one table per loop run, when the region materializes the sunk
	-- constructor.  8 runs of 5000 iterations separate the two by orders of
	-- magnitude, and a region that fell back once per iteration would show it
	-- in `bails`.
	local src = [[
		local run = function(n)
			for _ = 1, n do
				local Point = {}
				Point.__index = Point
				function Point.new(x, y) return setmetatable({ x = x, y = y }, Point) end
				function Point:add(o) return Point.new(self.x + o.x, self.y + o.y) end
				function Point:dot(o) return self.x * o.x + self.y * o.y end
				local p, q = Point.new(1, 2), Point.new(3, 4)
				local acc = 0
				for i = 1, 5000 do acc = acc + p:add(q):dot(q) end
				print(acc)
			end
		end
		run(8)
	]]
	local image = bytecode(src)
	local function profiled(env)
		local code, stdout, stderr = process.exec(VM, { "-" }, {
			stdin = image, env = env,
		})
		test.equal(code, 0)
		test.equal(stdout, string.rep("180000\n", 8))
		return stderr or ""
	end

	local inline = profiled({ LJ_LUAINLINE = "1", LJ_PROFILE = "1" })
	test.includes(inline, "bails: 0")
	local newtab = tonumber(inline:match("newtab%s+(%d+)")) or 0
	local call = tonumber(inline:match("call%s+(%d+)")) or 0
	test.equal(call < 500, true)       -- no jitRtCall for the chain
	if os.getenv("LJ_NOLUAINLINESINK") == nil then
		-- With the sink on, one table per region run rather than per
		-- iteration.  (The no-sink variant is exercised below.)
		test.equal(newtab < 200, true)
	end

	-- The same source with the pass explicitly refused takes the generic
	-- path: one table allocation per iteration.  J4b/J7 already remove the
	-- constructor's helper round trip without inlining, so the table counter
	-- is the detector of the inlined code, not the call counter.
	local plain = profiled({ LJ_PROFILE = "1", LJ_NOLUAINLINE = "1" })
	local plainNewtab = tonumber(plain:match("newtab%s+(%d+)")) or 0
	test.equal(plainNewtab > 30000, true) -- one table per iteration
end)

test.it("J5 hoists the invariant add/new/dot chain into the region prologue", function()
	-- analysis/luainline.lua proves the receiver, the argument and every field
	-- the chain reads are loop-invariant: nothing in the region writes a table
	-- or runs Lua code, and the registers the chain reads are region-entry
	-- values.  emit/luainline.lua then evaluates the chain once, in the
	-- prologue, and the body keeps only the result load and the accumulator
	-- add.  LJ_LIDBG reports the decision; the second loop re-reads p's fields
	-- on its own entry, so a hoist that cached them across entries would print
	-- the wrong sum.
	local src = [[
		local function run(n)
			local Point = {}
			Point.__index = Point
			function Point.new(x, y) return setmetatable({ x = x, y = y }, Point) end
			function Point:add(o) return Point.new(self.x + o.x, self.y + o.y) end
			function Point:dot(o) return self.x * o.x + self.y * o.y end
			local p, q = Point.new(1, 2), Point.new(3, 4)
			local acc = 0
			for i = 1, n do acc = acc + p:add(q):dot(q) end
			p.x = 10
			for i = 1, n do acc = acc + p:add(q):dot(q) end
			return acc
		end
		print(run(5000))
		print(run(5000))
	]]
	local expected = "495000\n495000\n"     -- 36 per iteration, then 63
	local code, stdout, stderr = process.exec(VM, { "-" }, {
		stdin = bytecode(src), env = { LJ_LIDBG = "1", LJ_PROFILE = "1" },
	})
	test.equal(code, 0)
	test.equal(stdout, expected)
	test.includes(stderr, "licm=true")
	test.includes(stderr, "bails: 0")
	-- The per-iteration inliner stays the fallback and must agree.
	local code2, stdout2 = process.exec(VM, { "-" }, {
		stdin = bytecode(src), env = { LJ_NOLICM = "1" },
	})
	test.equal(code2, 0)
	test.equal(stdout2, expected)
end)

test.it("J5 leaves a chain the region can mutate on the per-iteration path", function()
	-- The hoist needs the chain's inputs to be loop-invariant.  A store to the
	-- receiver's field, and a call that might do one, both refuse it; the
	-- region then keeps the per-iteration inline chain (or the generic call),
	-- which must agree with the interpreter on every sum.
	local src = [[
		local function bump(t, v) t.x = v end
		local function run(n)
			local Point = {}
			Point.__index = Point
			function Point.new(x, y) return setmetatable({ x = x, y = y }, Point) end
			function Point:add(o) return Point.new(self.x + o.x, self.y + o.y) end
			function Point:dot(o) return self.x * o.x + self.y * o.y end
			local p, q = Point.new(1, 2), Point.new(3, 4)
			local acc = 0
			for i = 1, n do
				p.x = i % 7              -- a write to the receiver's field
				acc = acc + p:add(q):dot(q)
			end
			for i = 1, n do
				bump(p, i % 7)           -- a call that could write anything
				acc = acc + p:add(q):dot(q)
			end
			return acc
		end
		print(run(5000))
		print(run(5000))
	]]
	local expected = "419982\n419982\n"     -- 209991 per loop
	local code, stdout, stderr = process.exec(VM, { "-" }, {
		stdin = bytecode(src), env = { LJ_LIDBG = "1" },
	})
	test.equal(code, 0)
	test.equal(stdout, expected)
	test.includes(stderr, "licm=false")
	local code2, stdout2 = process.exec(VM, { "-" }, {
		stdin = bytecode(src), env = { LJ_NOLICM = "1" },
	})
	test.equal(code2, 0)
	test.equal(stdout2, expected)
end)

test.it("a rebound method or __index leaves the inline chain for the generic call", function()
	-- The inline body bakes each callee's *proto* and reads upvalues live, so
	-- a method replaced between two runs of the loop must fail its guard and
	-- make the region bail at the call, which re-runs the original ops.
	local src = [[
		local Point = {}
		Point.__index = Point
		function Point.new(x, y) return setmetatable({ x = x, y = y }, Point) end
		function Point:add(o) return Point.new(self.x + o.x, self.y + o.y) end
		function Point:dot(o) return self.x * o.x + self.y * o.y end
		local p, q = Point.new(1, 2), Point.new(3, 4)
		local function run(n)
			local acc = 0
			for i = 1, n do acc = acc + p:add(q):dot(q) end
			return acc
		end
		print(run(3000))                     -- compiles the region inlined
		Point.dot = function() return 1 end  -- a different proto
		print(run(3000))
		Point.dot = function(self, o) return self.x * o.x + self.y * o.y end
		print(run(3000))                     -- a fresh closure of dot's proto
		Point.__index = { dot = Point.dot, add = Point.add }
		print(run(3000))                     -- Point.__index is not Point
	]]
	local expected = "108000\n3000\n108000\n108000"
	test.equal(out(src), expected)
	local code, stdout = process.exec(VM, { "-" }, {
		stdin = bytecode(src), env = { LJ_LUAINLINE = "1" },
	})
	test.equal(code, 0)
	test.equal(stdout, expected .. "\n")
	-- Without the sink the constructor is materialized eagerly; both halves of
	-- the pass must agree on every result.
	local code2, stdout2 = process.exec(VM, { "-" }, {
		stdin = bytecode(src),
		env = { LJ_LUAINLINE = "1", LJ_NOLUAINLINESINK = "1" },
	})
	test.equal(code2, 0)
	test.equal(stdout2, expected .. "\n")
end)

test.it("a region bail reports the op to resume at, so nothing is re-run", function()
	-- The EQ op used to jump straight to the bail label without leaving a
	-- resume pc in rax.  In a region that meant the VM read whatever the last
	-- call had left there: a non-positive continuation made it assume the
	-- loop was done and re-run the iteration from the loop head, committing
	-- its side effects twice.  A cdata operand is what makes EQ bail.
	test.equal(out([[
		local p = ffi.cast(ffi.ptr, 4096)   -- non-null, so EQ must decide by value
		local n = 0
		for i = 1, 2000 do
			if p ~= nil then n = n + 1 end
		end
		print(n)
	]]), "2000")
	-- Same shape with a running sum, where a duplicated iteration shows up as
	-- a wrong number rather than a wrong count.
	test.equal(out([[
		local p = ffi.cast(ffi.ptr, 4096)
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

test.it("a folded comparison still leaves its boolean in the register", function()
	-- The JF behind a comparison folds into the comparison's flags, and the
	-- proof that licenses dropping the boolean outright (the strict one) wants
	-- the destination written and read once in the whole proto -- which
	-- register reuse defeats, so in a real loop the fold keeps the store
	-- instead.  This is what that has to get right: `small` is compared once
	-- and read by *two* ifs, so the second one sees the register the fold
	-- wrote.  Drop the store and f(5) comes back 52 rather than 22.
	test.equal(out([[
		local function f(n)
			local count = 0
			for i = 1, n do
				local small = i < 3
				if small then count = count + 1 end
				if small then count = count + 10 end
			end
			return count
		end
		print(f(200), f(1), f(5))
	]]), "22\t11\t22")
end)

test.it("a folded comparison keeps the NaN rule", function()
	-- A NaN comparison is false, and the fold branches on the flags, so `jp`
	-- has to come before the negated condition -- the same order the unfolded
	-- form gets by building the boolean first.
	test.equal(out([[
		local nan = 0 / 0
		local function g(n)
			local t, fl = 0, 0
			for i = 1, n do
				if nan < i then t = t + 1 else fl = fl + 1 end
			end
			return t, fl
		end
		-- Both results, one call each: a call that is not the last argument is
		-- truncated to one value, which would hide the count this checks.
		local t1, f1 = g(200)
		local t2, f2 = g(3)
		print(t1, f1, t2, f2)
	]]), "0\t200\t0\t3")
end)

test.it("a table that gains a metatable keeps the region honest", function()
	-- The region's prologue checks the object tag and the kind once, because
	-- those cannot change while the loop runs.  The flags and the metatable
	-- stay in each access, because Lua can change those -- and here the test
	-- installs one *between* two runs of an already-compiled loop, so the
	-- prologue's assumptions are a loop-entry old.  `t` is a parameter and
	-- not an upvalue on purpose: a table that arrives through an upvalue is
	-- re-loaded inside the region, so it is never a candidate and the proof
	-- would not be exercised at all.  The new keys must go
	-- through __newindex (each value lands ten times its own), the first run
	-- must be unaffected, and the loop must still be compiled afterwards: a
	-- guard that also demanded `meta == NULL` would bail on every entry from
	-- here on and blacklist a loop that used to run in machine code.
	test.equal(out([[
		local function loop(t, n)
			local s = 0
			for i = 9, n do
				t[i] = i
				s = s + t[i]
			end
			return s
		end
		local t = {}
		for i = 1, 8 do t[i] = i end
		local first = loop(t, 300)
		local compiled = jit.iscompiled(loop)
		setmetatable(t, { __newindex = function(tt, k, v) rawset(tt, k, v * 10) end })
		local second = loop(t, 400)
		print(first, compiled, second, t[301], t[400], jit.iscompiled(loop))
	]]), "45114\ttrue\t395614\t3010\t4000\ttrue")
end)

test.it("a table with a metatable from the start still compiles", function()
	-- The guard proves the tag and the kind, which every table has, metatable
	-- or not, so a loop that reads an object-oriented table stays in machine
	-- code.  __index answers every key, so the sum is the triangle number.
	test.equal(out([[
		local function sum(t, n)
			local s = 0
			for i = 1, n do s = s + t[i] end
			return s
		end
		local t = setmetatable({}, { __index = function(_, k) return k end })
		print(sum(t, 300), jit.iscompiled(sum), sum(t, 3))
	]]), "45150\ttrue\t6")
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

-- ============================================================================
-- Call results: order and padding
--
-- A callee writes result j to ret[j], ascending, but a generated frame stores
-- register r at a *lower* address the higher r is, so the caller's own slots
-- run backwards.  Handing a callee the caller's slot range as its result
-- buffer therefore reverses the results, and a caller that forgot to pad a
-- short result list left the previous value in the slot instead of nil.  Both
-- bugs only show once the caller is compiled, which is why they survived the
-- rest of this file: every one of these functions crossed the hot threshold.
-- ============================================================================

test.it("a hot function sees multi-result calls in order", function()
	test.equal(out([[
		local function three() return 10, 20, 30 end
		local function f()
			local a, b, c = three()
			return a * 10000 + b * 100 + c
		end
		local s = 0
		for _ = 1, 200 do s = s + f() end
		print(jit.iscompiled(f), s / 200)
	]]), "true\t102030")
end)

test.it("a hot function pads a short result list with nil, in order", function()
	test.equal(out([[
		local function one() return "X" end
		local function two() return "A", "B" end
		local function f()
			local a, b, c = one()
			local d, e, g = two()
			return tostring(a) .. "," .. tostring(b) .. "," .. tostring(c)
				.. "|" .. tostring(d) .. "," .. tostring(e) .. "," .. tostring(g)
		end
		local r
		for _ = 1, 200 do r = f() end
		print(jit.iscompiled(f), r)
	]]), "true\tX,nil,nil|A,B,nil")
end)

test.it("a multi-result call inside a hot loop keeps its order", function()
	test.equal(out([[
		local function three() return 10, 20, 30 end
		local acc = 0
		local function f()
			for _ = 1, 200 do
				local a, b, c = three()
				acc = acc + a * 10000 + b * 100 + c
			end
		end
		f()
		print(acc == 200 * 102030)
	]]), "true")
end)

test.it("a generic-for whose iterator returns no values stops", function()
	-- The iterator returns nothing once the list is exhausted.  A caller that
	-- does not pad the wanted result with nil sees the previous match -- or,
	-- here, the iterator's own closure -- and loops forever.
	test.equal(out([[
		local s = string.rep("ab,", 100)
		local n = 0
		for w in string.gmatch(s, "[^,]+") do n = n + #w end
		print(n)
	]]), "200")
end)

-- ============================================================================
-- Syntax the compiler takes and the JIT has to agree with the interpreter on
-- ============================================================================

test.it("type annotations are ignored by compiled and interpreted code", function()
	test.equal(out([[
		local x: number = 5
		local t: table<number, foo[]> = { 1, 2 }
		local bare: string
		bare = "s"
		local function f(n: number, m: map<string, list<number>>) return n + #m end
		print(x, t[1], bare, f(1, { 1, 2, 3 }))
		local function hot(n: number)
			local acc: number = 0
			for i: number = 1, n do acc = acc + i end
			return acc
		end
		print(hot(100), jit.iscompiled(hot))
	]]), "5\t1\ts\t4\n5050\ttrue")
end)

test.it("a table-argument call compiles like the parenthesised form", function()
	test.equal(out([[
		local function want(t) return t.x + t.y end
		local function hot(n)
			local acc = 0
			for i = 1, n do acc = acc + want { x = i, y = 1 } end
			return acc
		end
		print(hot(100), jit.iscompiled(hot))
		print(want{ x = 1, y = 2 })
	]]), "5150\ttrue\n3")
end)

test.it("a decorator wraps the function value", function()
	test.equal(out([[
		local function tag(fn) return function(...) return "[" .. tostring(fn(...)) .. "]" end end
		@tag
		local function f(v) return v end
		@tag
		@tag
		local function g(v) return v end
		local M = {}
		@tag
		function M.f(v) return v end
		@tag
		function M:m(v) return v end
		@tag
		function plain(v) return v end
		print(f(1), g(2), M.f(3), M:m(4), plain(5))
	]]), "[1]\t[[2]]\t[3]\t[4]\t[5]")
end)

test.it("a decorated function is compiled like any other", function()
	test.equal(out([[
		local function tag(fn) return fn end
		@tag
		local function hot(n)
			local acc = 0
			for i = 1, n do acc = acc + i end
			return acc
		end
		print(hot(100), jit.iscompiled(hot))
	]]), "5050\ttrue")
end)

test.it("a record literal and the table form produce identical values", function()
	test.equal(out([[
		local ffi = require("ffi")
		local P = ffi.struct({ { "x", ffi.f64 }, { "y", ffi.f64 } })
		local function viaRecord(n)
			local acc = 0.0
			for i = 1, n do
				local p = P { x = i, y = i * 0.5 }
				acc = acc + p.x + p.y
			end
			return acc
		end
		local function viaTable(n)
			local acc = 0.0
			for i = 1, n do
				local t = { x = i, y = i * 0.5 }
				local p = P(t)
				acc = acc + p.x + p.y
			end
			return acc
		end
		print(viaRecord(2000) == viaTable(2000), viaRecord(2000))
		print(jit.iscompiled(viaRecord), jit.iscompiled(viaTable))
	]]), "true\t3001500\ntrue\ttrue")
end)

test.it("a record literal for a non-ctype callee compiles correctly", function()
	test.equal(out([[
		local function want(t) return t.x * 10 + t.y end
		local function hot(n)
			local acc = 0
			for i = 1, n do acc = acc + want { x = 1, y = 2 } end
			return acc
		end
		print(hot(100), jit.iscompiled(hot))
	]]), "1200\ttrue")
end)

-- ============================================================================
-- Method lookup through __index
--
-- SELF inlines one level of `__index` when it is a table and the key is in
-- it.  Everything else -- no metatable, a *function* `__index`, a longer
-- chain, a non-table receiver -- has to reach the helper, and the only way to
-- know it does is to compare the whole shape space against the interpreter.
-- ============================================================================

test.it("a method reached through __index agrees with the interpreter", function()
	test.equal(out([[
		local T = {}
		T.__index = T
		function T.new(x) return setmetatable({ x = x }, T) end
		function T:get() return self.x end
		function T:twice() return self.x * 2 end
		local a = T.new(5)
		local acc = 0
		for _ = 1, 200 do acc = acc + a:get() + a:twice() end
		print(acc)
	]]), "3000")
end)

test.it("the shapes __index inlining must hand back to the helper", function()
	test.equal(out([[
		local function t(x) return type(x) end
		local T = {}
		T.__index = T
		T.get = function(self) return self.x end

		-- method stored in the receiver itself
		local own = setmetatable({ x = 9, get = T.get }, T)
		print("own", own:get())
		-- no metatable at all
		print("bare", ({ f = function() return 1 end }):f())
		-- __index is a function
		local fn = setmetatable({}, { __index = function(_, k)
			return function() return "fn:" .. k end
		end })
		print("fn", fn:name())
		-- two levels of __index
		local mid = { deep = function() return "deep" end }
		local two = setmetatable({}, { __index = setmetatable({}, { __index = mid }) })
		print("two", two:deep())
		-- a string receiver
		print("str", ("ab"):rep(2))
		-- a nil-valued key in the receiver
		local nilk = setmetatable({ m = nil }, T)
		nilk.x = 3
		print("nilk", nilk:get())
		-- an array-only receiver
		local arr = setmetatable({ x = 7 }, T)
		arr[1] = "a"
		print("arr", arr:get())
		-- a non-table __index
		print("bad", pcall(function()
			return setmetatable({}, { __index = 42 }):missing()
		end))
		-- enough methods to push the probe past one slot
		local Big, s = { __index = false }, 0
		Big.__index = Big
		for k = 1, 30 do Big["m" .. k] = function() return k end end
		local bg = setmetatable({}, Big)
		for k = 1, 30 do s = s + bg["m" .. k]() end
		print("big", s)
	]]), table.concat({
		"own\t9",
		"bare\t1",
		"fn\tfn:name",
		"two\tdeep",
		"str\tabab",
		"nilk\t3",
		"arr\t7",
		"bad\tfalse\tattempt to index a non-table value",
		"big\t465",
	}, "\n"))
end)

test.it("a method lookup in a hot loop keeps its identity", function()
	-- The inlined lookup reads the receiver's metatable; a receiver whose
	-- metatable changes between calls must not answer from a stale one.
	test.equal(out([[
		local A = { __index = { who = function() return "A" end } }
		local B = { __index = { who = function() return "B" end } }
		local o = setmetatable({}, A)
		local r = {}
		for i = 1, 200 do
			r[#r + 1] = o:who()
			if i == 100 then setmetatable(o, B) end
		end
		print(r[1], r[100], r[200])
	]]), "A\tA\tB")
end)

-- ============================================================================
-- The direct self-call
--
-- A static call wanting one result first compares the callee's proto with the
-- proto of the closure the frame is running as, and when they match it calls
-- its own entry point with `call rel32` instead of crossing the jitRtCall
-- helper (see the emitCall comment in src/jit/codegen.lua).
--
-- Two things have to hold for that to be right, and neither is visible from
-- the fast path alone: the compare must be true exactly when the callee is
-- this very machine code, and the callee must be given its *own* closure --
-- its upvalues, not the caller's.  The cases below are the shapes where a
-- wrong answer would still look like a working program.
-- ============================================================================

test.it("a self-call follows the closure when the upvalue is reassigned", function()
	-- The callee register holds whatever the upvalue holds now.  After the
	-- reassignment that is a different function, and the call has to reach it.
	test.equal(out([[
		local f
		f = function(n)
			if n < 2 then return n end
			local r = f(n - 1)
			f = function(k) return 100 + k end
			return r + f(n - 2)
		end
		print(f(6))
	]]), "511")
end)

test.it("a self-call through a global reaches the same code", function()
	-- Here the callee comes from the globals table rather than an upvalue, so
	-- the fast path is entered from a GETTAB, not a GETUPV.
	test.equal(out([[
		function grec(n)
			if n < 2 then return n end
			return grec(n - 1) + grec(n - 2)
		end
		local g = 0
		for i = 1, 60 do g = g + grec(12) end
		print(g, grec(12))
	]]), "8640\t144")
end)

test.it("a bailed self-call falls back with the interpreter's error", function()
	-- The callee's machine code can bail on an argument the fast path cannot
	-- know about.  It has to come back through the helper, which re-runs the
	-- frame in the interpreter -- and the error has to be the same one.
	test.equal(out([[
		local function acc(n, a)
			if n < 2 then return a end
			return acc(n - 1, a + n)
		end
		local t = 0
		for i = 1, 200 do t = t + acc(20, 0) end
		local ok, err = pcall(acc, 20, "s")
		print(t, ok, err)
	]]), "41800\tfalse\tattempt to perform arithmetic on a non-number")
end)

test.it("a self-call passes the callee its own upvalues", function()
	-- A and B are closures of one proto, so both match the proto compare and
	-- both take the fast path -- and while B is running, the call it makes is
	-- to A.  A is called with *its* k (10), not the running closure's (2),
	-- which is what B(5) = 42 against A(5) = 50 says: those two differ only if
	-- the callee was given the caller's closure.
	test.equal(out([[
		local holder = {}
		local mk = function(k)
			local function rec(n)
				if n < 2 then return k * n end
				return holder[1](n - 1) + rec(n - 2)
			end
			return rec
		end
		local A = mk(10)
		local B = mk(2)
		holder[1] = A
		local s = 0
		for _ = 1, 100 do s = s + B(5) end
		print(s, B(5), A(5))
	]]), "4200\t42\t50")
end)

-- ============================================================================
-- The setmetatable intrinsic (J4b).  A compiled CALL whose callee was just
-- fetched from the globals by the name `setmetatable` becomes the native's own
-- body -- two checks and a `meta` store -- instead of a jitRtCall round trip.
-- The guard is the callee Value, so anything else (a rebound global, a frozen
-- table, a metatable that is neither table nor nil) takes the generic path,
-- which owns the errors.
-- ============================================================================

test.it("a compiled setmetatable constructor builds the same objects", function()
	-- The loop drives Point.new past the hot threshold, so the constructor's
	-- own body is compiled code and its setmetatable is the intrinsic.
	test.equal(out([[
		local Point = {}
		Point.__index = Point
		function Point.new(x, y) return setmetatable({ x = x, y = y }, Point) end
		function Point:dot(o) return self.x * o.x + self.y * o.y end
		local p, q, acc = Point.new(1, 2), Point.new(3, 4), 0
		for i = 1, 5000 do acc = acc + Point.new(i, i):dot(q) end
		print(acc, getmetatable(p) == Point, p:dot(q))
	]]), "87517500\ttrue\t11")
end)

test.it("a compiled setmetatable stores the metatable and detaches on nil", function()
	test.equal(out([[
		local mt = {}
		local t = setmetatable({}, mt)
		for i = 1, 200 do
			setmetatable(t, mt)
		end
		local attached = getmetatable(t) == mt
		for i = 1, 200 do
			setmetatable(t, nil)
		end
		print(attached, getmetatable(t))
	]]), "true\tnil")
end)

test.it("a compiled setmetatable keeps the native's errors and raw semantics", function()
	-- A frozen subject, a non-table metatable and a non-table subject are all
	-- the native's rejections, and a sealed subject is accepted; none of them
	-- may consult __newindex, because setmetatable is raw.
	test.equal(out([[
		local mt = { __newindex = function() error("__newindex ran") end }
		local function ctor(t, m) return setmetatable(t, m) end
		for i = 1, 200 do ctor({}, mt) end
		local hits = 0
		local spy = { __newindex = function() hits = hits + 1 end }
		local target = {}
		for i = 1, 50 do ctor(target, spy) end
		print(hits, getmetatable(target) == spy)
		print(pcall(ctor, table.freeze({}), mt))
		print(pcall(ctor, {}, 42))
		print(pcall(ctor, 42, {}))
		print(getmetatable(ctor(table.seal({}), mt)) == mt)
	]]), ([[
0	true
false	attempt to set a metatable on a frozen table
false	metatable must be a table or nil
false	setmetatable expects a table
true
]]):gsub("\n$", ""))
end)

test.it("a rebound setmetatable global is honored by compiled code", function()
	test.equal(out([[
		local real = setmetatable
		local function ctor(t, m) return setmetatable(t, m) end
		for i = 1, 200 do ctor({}, {}) end
		setmetatable = function(a, b) return "rebound" end
		print(ctor({}, {}))
		setmetatable = real
		print(getmetatable(ctor({}, {})) ~= nil)
	]]), "rebound\ntrue")
end)

test.it("the setmetatable intrinsic removes the native call", function()
	-- The profile counts calls into jitRtCall.  With the intrinsic the hot
	-- loop's only remaining helper call is getmetatable's, so the count must
	-- roughly halve; LJ_NOMETAFAST=1 is the bisection knob and must restore
	-- the second call without changing the result.
	local function run(env)
		local code, stdout, stderr = process.exec(VM, { "-" }, {
			stdin = bytecode([[
				local mt = {}
				local t = {}
				for i = 1, 20000 do setmetatable(t, mt) end
				print(getmetatable(t) == mt)
			]]),
			env = env,
		})
		test.equal(code, 0)
		local both = (stdout or "") .. "\n" .. (stderr or "")
		return tonumber((both):match("    call +(%d+)") or "0"), (stdout or "")
	end
	local on, onOut = run({ LJ_PROFILE = "1" })
	local off, offOut = run({ LJ_PROFILE = "1", LJ_NOMETAFAST = "1" })
	test.equal(onOut:match("([^\n]*)\n"), "true")
	test.equal(offOut:match("([^\n]*)\n"), "true")
	-- Every hot iteration makes the one call in the loop body: none with the
	-- intrinsic, one per iteration without it.
	test.equal(on, 0, "intrinsic call count " .. on)
	test.equal(off > 19000, true, "knob call count " .. off)
end)

-- ============================================================================
-- The upvalue-resolved direct call (J3b)
--
-- `function Point:add(o) return Point.new(...) end` compiles to
-- `GETUPV Point; GETFIELD new; CALL`, in a whole-function compile with no SELF
-- and no live frame.  The pass resolves the field through the compiled
-- closure's upvalue and bakes the callee's Proto as the guard, then calls that
-- proto's machine code directly.  The dynamic-result form -- the one a tail
-- return compiles to, `CALL a,b,0; RET a,0` -- forwards this frame's own result
-- slot and nres instead of marshalling results back, so the callee's result
-- count passes through unchanged.  LJ_NODEVIRT2=1 is the bisection knob.
-- ============================================================================

test.it("the upvalue-resolved constructor call removes the helper round trip", function()
	local src = [[
		local Point = {}
		Point.__index = Point
		function Point.new(x, y) return setmetatable({ x = x, y = y }, Point) end
		function Point:add(o) return Point.new(self.x + o.x, self.y + o.y) end
		function Point:dot(o) return self.x * o.x + self.y * o.y end
		local p, q = Point.new(1, 2), Point.new(3, 4)
		local acc = 0
		for i = 1, 20000 do acc = acc + p:add(q):dot(q) end
		print(acc)
	]]
	local function run(env)
		local code, stdout, stderr = process.exec(VM, { "-" }, {
			stdin = bytecode(src),
			env = env,
		})
		test.equal(code, 0)
		local both = (stdout or "") .. "\n" .. (stderr or "")
		return tonumber((both):match("    call +(%d+)") or "0"), (stdout or "")
	end
	local on, onOut = run({ LJ_PROFILE = "1" })
	-- Disable the inliner too: it also covers this chain and would otherwise
	-- hide the constructor's generic call, making the knob's negative control
	-- vacuous.
	local off, offOut = run({ LJ_PROFILE = "1", LJ_NODEVIRT2 = "1", LJ_NOLUAINLINE = "1" })
	test.equal(onOut:match("([^\n]*)\n"), "720000")
	test.equal(offOut:match("([^\n]*)\n"), "720000")
	-- The constructor was the one call the region still made through
	-- jitRtCall; the knob has to put it back without changing the answer.
	test.equal(on, 0, "direct constructor call count " .. on)
	test.equal(off > 19000, true, "knob call count " .. off)
end)

test.it("the forwarded tail return passes every result through", function()
	-- The constructor returns two values, so `return T.new(...)` must return
	-- two, and the truncation is the caller's nres -- 2 in the loop, 1 in the
	-- single-result assignment, -1 in the print-like multi-value call.
	test.equal(out([[
		local T = {}
		T.__index = T
		function T.new(a, b) return setmetatable({ a = a, b = b }, T), a + b end
		function T:pair(o) return T.new(self.a + o.a, self.b + o.b) end
		local x, y = T.new(1, 2), T.new(10, 20)
		local a, b
		for i = 1, 3000 do a, b = x:pair(y) end
		local only = x:pair(y)
		print(a.a, a.b, b, only.a, only.b, select("#", x:pair(y)))
	]]), "11\t22\t33\t11\t22\t2")
end)

test.it("a rebound constructor field is honored by the direct call", function()
	-- The guard is the callee's Proto, so a rebound field with a different
	-- body falls back to the generic path and its answer.
	test.equal(out([[
		local T = {}
		T.__index = T
		function T.new(a) return setmetatable({ a = a }, T) end
		function T:mk(o) return T.new(self.a + o.a) end
		local x, y = T.new(1), T.new(2)
		local s = 0
		for i = 1, 3000 do s = s + x:mk(y).a end
		local still = getmetatable(x) == T
		T.new = function(a) return "rebound:" .. a end
		print(s, x:mk(y), still)
	]]), "9000\trebound:3\ttrue")
end)

test.it("an open upvalue closes before the forwarded tail return", function()
	-- The forwarded call returns from this frame without running the RET op,
	-- so the close has to happen on that path too: `g` outlives `f` and must
	-- see the last iteration's x.  (The argument is a register, not a call, so
	-- the CALL has a fixed arity -- the shape the direct call covers.)
	test.equal(out([[
		local Box = {}
		Box.__index = Box
		function Box.new(v) return setmetatable({ v = v }, Box) end
		local saved
		local function f(k)
			local x = k * 2
			local g = function() return x end
			saved = g
			return Box.new(x)
		end
		local function drive(n)
			local last
			for i = 1, n do last = f(i) end
			return last
		end
		local last = drive(3000)
		print(last.v, saved())
	]]), "6000\t6000")
end)

test.it("jit.off after a forwarded constructor still agrees", function()
	test.equal(out([[
		local T = {}
		T.__index = T
		function T.new(a) return setmetatable({ a = a }, T) end
		function T:mk(o) return T.new(self.a + o.a) end
		local x, y = T.new(1), T.new(2)
		local s = 0
		for i = 1, 3000 do s = s + x:mk(y).a end
		jit.off()
		for i = 1, 1000 do s = s + x:mk(y).a end
		jit.on()
		for i = 1, 1000 do s = s + x:mk(y).a end
		print(s)
	]]), "15000")
end)

test.it("the direct call passes the callee its own upvalues", function()
	-- A and B are closures of one proto, so both match the Proto compare.  B
	-- is installed after `call` was compiled; the fast path must still hand
	-- the callee *its* closure (B's tag), which is what "Ax", "By" says: an
	-- implementation that baked the compile-time closure would answer "Ay".
	test.equal(out([[
		local T = { new = function() return "unset" end }
		local function make(tag)
			return function(v) return tag .. v end
		end
		T.new = make("A")
		local function call(v) return T.new(v) end
		local s = ""
		for i = 1, 3000 do s = s .. call("x") end
		T.new = make("B")
		local after = call("y")
		T.new = tostring    -- not a Lua closure: the guard must refuse it
		print(s:sub(1, 4), after, select("#", call("z")), call("q"))
	]]), "AxAx\tBy\t1\tq")
end)

test.it("the direct call marshals args like jitRtCall", function()
	-- A fixed-arity site can hand the callee fewer or more arguments than it
	-- declares, and a vararg callee takes them as they come; the direct call
	-- must not change any of that.
	test.equal(out([[
		local T = {}
		T.new = function(a, b) return a, b end
		local function one(x) return T.new(x) end
		local function three(x, y, z) return T.new(x, y, z) end
		local a, b
		for i = 1, 3000 do a, b = one(1) end
		local c, d = three(1, 2, 3)
		local V = {}
		V.new = function(...) return ... end
		local function two(x, y) return V.new(x, y) end
		local x, y
		for i = 1, 3000 do x, y = two(1, 2) end
		print(a, b, c, d, x, y, select("#", two(1, 2, 3)))
	]]), "1\tnil\t1\t2\t1\t2\t2")
end)

test.it("a bailed forwarded call falls back with the interpreter's error", function()
	-- The callee's machine code can bail on an argument the guard cannot know
	-- about; the fast path has to come back through the helper, which re-runs
	-- the call in the interpreter with the same error.
	test.equal(out([[
		local T = {}
		T.new = function(a) return a + 1 end
		local function f(x) return T.new(x) end
		local s = 0
		for i = 1, 3000 do s = s + f(i) end
		local ok, err = pcall(f, "s")
		print(s, ok, err)
	]]), "4504500\tfalse\tattempt to perform arithmetic on a non-number")
end)
