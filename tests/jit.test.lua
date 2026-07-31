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
	test.equal(#proto.ops, 6)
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
		return jitm._compileProto(jitm._decode(bytecode("for i = 1, 10 do end")))
	end)
	test.falsy(ok)
	test.includes(err, "jit: unsupported op")
end)

test.it("rejects non-number constants", function()
	local ok, err = pcall(function()
		return jitm._compileProto(jitm._decode(bytecode("return 'x'"))
		)
	end)
	test.falsy(ok)
	test.includes(err, "jit: non-number constants")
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

local NIL_BOX = 0x7FFC000000000001ULL   -- the NaN-boxed nil

--- Compiles `src` with the jit and calls the code with the given numbers.
--- Returns the result count and the first two results.
local function run(src, ...)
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
	local dout = ffi.cast("double*", ret)
	return n, dout[0], dout[1]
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

it("executes: a non-number argument bails out with -1", function()
	local proto = jitm._decode(bytecode("local a = ... return a * 2"))
	local code, consts = jitm._compileProto(proto)
	local p = ffi.C.mmap(nil, 4096, 3, 0x22, -1, 0)
	ffi.copy(p, code, #code)
	ffi.C.mprotect(p, 4096, 5)
	local fn = ffi.cast("jitfn_t", p)
	local args = ffi.new("uint64_t[1]", NIL_BOX)
	local ret = ffi.new("uint64_t[1]")
	test.equal(fn(args, 1, ret, nil), -1)
	-- Fewer arguments than the vararg wants also bails.
	test.equal(fn(args, 0, ret, nil), -1)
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

test.it("jit.compile rejects chunks outside the supported subset", function()
	test.includes(p("select(2, pcall(jit.compile, 'for i = 1, 10 do end'))"), "jit: unsupported op")
	test.includes(p("select(2, pcall(jit.compile, 'return {}'))"), "jit: unsupported op")
	test.includes(p("select(2, pcall(jit.compile, 'return ...'))"), "jit: dynamic varargs")
	test.includes(p("select(2, pcall(jit.compile, 'return \"x\"'))"), "jit: non-number constants")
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
