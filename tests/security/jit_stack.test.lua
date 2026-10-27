-- P0-7 / P0-10: compiled recursion and the parser must fail catchably, never
-- by running off the C stack.
--
-- Compiled calls recurse on the C stack (callJit/jitRtCall/jitTryRun), which the
-- interpreter's stackTop budget did not see: `pcall(f, 100000)` died with
-- SIGSEGV while the interpreter returned `false stack overflow`.  Each compiled
-- whole-function frame now reserves Value slots proportional to its machine
-- frame, so the shared budget stops the recursion before the C stack red zone
-- and pcall catches the error like any other.
--
-- The parser is recursive too, and a JIT-compiled compiler turns each syntax
-- level into a C frame.  An explicit structural depth limit keeps pathological
-- source (30 000 nested parentheses, unary chains, blocks) a clean Lua error in
-- both modes, while ordinary nesting keeps compiling.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<jit_stack>"), "<jit_stack>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

---@param src string
---@param env table<string, string>
---@return number code, string stdout, string stderr
local function run(src, env)
	local code, stdout, stderr = process.exec("timeout", { "20", VM, "-" },
		{ stdin = bytecode(src), env = env })
	return code, ((stdout or ""):gsub("\n$", "")), stderr or ""
end

-- Probe the VM for a JIT build; the same tests still pin the interpreter.
local jitAvailable = (function()
	local code, stdout = run([[
		local function f(x) return x + 1 end
		for i = 1, 3 do f(i) end
		print(jit.iscompiled(f))
	]], { LJ_JIT_HOT = "1" })
	return code == 0 and stdout == "true"
end)()

--- Runs a chunk both ways and requires identical, clean output.  The compiled
--- run must exit normally (no signal, no timeout); when `machine` is set it
--- must also have executed machine code.
---@param src string
---@param want? string
---@param machine? boolean
local function both(src, want, machine)
	local icode, iout, ierr = run(src, { LJ_NOJIT = "1" })
	test.truthy(icode ~= nil, "interpreter died from a signal: " .. ierr)
	test.equal(icode, 0, "interpreter failed (exit " .. tostring(icode) .. "): " .. ierr)
	if want then test.equal(iout, want) end

	local jcode, jout, jerr = run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
	test.truthy(jcode ~= nil, "compiled run died from a signal: " .. jerr)
	test.equal(jcode, 0, "compiled run failed (exit " .. tostring(jcode) .. "): " .. jerr)
	if machine and jitAvailable then
		test.truthy(
			jerr:match("machine%-code calls: [1-9]") or jerr:match("regions compiled: [1-9]"),
			"the JIT did not run machine code; stderr:\n" .. jerr)
	end
	test.equal(jout, iout, "compiled output differs from the interpreter")
end

local it = test.it

-- ============================================================================
-- P0-7: compiled recursion
-- ============================================================================

it("compiled recursion is a catchable stack overflow, not a signal", function()
	both([[
		local function f(n)
			if n == 0 then return 0 end
			return 1 + f(n - 1)
		end
		local ok, err = pcall(f, 100000)
		print(ok, err)
	]], "false\tstack overflow", true)
end)

it("mutually recursive compiled functions are catchable too", function()
	both([[
		local f, g
		function f(n) if n == 0 then return 0 end return g(n - 1) + 1 end
		function g(n) if n == 0 then return 0 end return f(n - 1) + 1 end
		local ok, err = pcall(f, 100000)
		print(ok, err)
	]], "false\tstack overflow", true)
end)

it("a valid recursion depth still matches the interpreter", function()
	both([[
		local function sum(n)
			if n == 0 then return 0 end
			return n + sum(n - 1)
		end
		print(sum(3000))
	]], "4501500", true)
end)

it("the stack budget is restored after a caught overflow", function()
	-- The compiled frames reserve stackTop slots; pcall's restore must release
	-- them, or every later call would run with a permanently reduced budget.
	both([[
		local function f(n)
			if n == 0 then return 0 end
			return 1 + f(n - 1)
		end
		local ok, err = pcall(f, 100000)
		print(ok, err)
		local function small(n)
			if n == 0 then return 0 end
			return 1 + small(n - 1)
		end
		print(small(100))
		local total = 0
		for i = 1, 1000 do total = total + small(3) end
		print(total)
	]], "false\tstack overflow\n100\n3000", true)
end)

-- ============================================================================
-- P0-10: parser depth
-- ============================================================================

it("30000 nested parentheses are a clean compile error", function()
	both([[
		local source = "return " .. string.rep("(", 30000) .. "1" .. string.rep(")", 30000)
		local f, err = loadstring(source)
		print(f == nil, type(err) == "string" and err:match("too many nested levels") ~= nil)
		local good = assert(loadstring("return " .. string.rep("(", 40) .. "1" .. string.rep(")", 40)))
		print(good())
	]], "true\ttrue\n1")
end)

it("a 30000-deep unary chain is rejected cleanly", function()
	both([[
		local f, err = loadstring("return " .. string.rep("not ", 30000) .. "true")
		print(f == nil, type(err) == "string")
	]])
end)

it("5000 nested blocks are rejected cleanly and ordinary blocks still compile", function()
	both([[
		local nested = string.rep("do ", 5000) .. "local x = 1 " .. string.rep("end ", 5000)
		local f, err = loadstring(nested)
		print(f == nil, type(err) == "string")
		local g = assert(loadstring("do do do local x = 7 return x end end end"))
		print(g())
	]], "true\ttrue\n7")
end)

it("deep but valid table and call nesting keeps its output", function()
	-- The limit must be far above real code: 60 nested tables and calls are
	-- well inside it and must compile to the same result as the interpreter.
	both([[
		local source = "return "
			.. string.rep("{", 60) .. "7" .. string.rep("}", 60)
		local f = assert(loadstring(source))
		local value = f()
		for i = 1, 60 do value = value[1] end
		print(value)
	]], "7")
end)
