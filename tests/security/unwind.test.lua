-- P0-5 / P0-9: a protected call must not leave the VM in a state that
-- outlives the frames it abandoned.
--
-- Two failure modes share one cause: throwValue() longjmps over run()'s and
-- generated code's epilogues.  (P0-5) An open upvalue points into the
-- abandoned frame's slots; pcall lowers stackTop over them, the collector stops
-- marking them, and the next allocation reuse turns the closure's `x` into a
-- freed table or a number.  (P0-9) A chain that re-enters through call() --
-- metamethods, pcall itself, callback natives -- grows the C stack without
-- consuming a visible frame, so the interpreter's frame budget cannot stop it
-- and the process dies with SIGSEGV.
--
-- These cases run on the interpreter and with the JIT hot, because a compiled
-- frame keeps its upvalue list in the machine frame and needs the same unwind.
-- Every child has a deadline: the old bugs were signals, which no Lua error
-- can catch and which would otherwise hang the suite.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<unwind>"), "<unwind>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- Runs a chunk in a child VM with a deadline.
---@param src string
---@param env? table<string, string>
---@return integer code
---@return string stdout
---@return string stderr
local function run(src, env)
	local e = {}
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec("timeout", { "30", VM, "-" }, {
		stdin = bytecode(src),
		env = e,
	})
	return code or -1, ((stdout or ""):gsub("\n$", "")), stderr or ""
end

--- Interpreter first, then the JIT with a low hot threshold so the functions in
--- these cases really compile.  A signal is a non-zero exit, so the exit code
--- is the "no crash" assertion.
---@param src string
---@param want string
local function both(src, want)
	local code, out, err = run(src, { LJ_NOJIT = "1" })
	test.equal(code, 0, "interpreter died (exit " .. code .. "):\n" .. err)
	test.equal(out, want, "interpreter output; stderr:\n" .. err)
	code, out, err = run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
	test.equal(code, 0, "JIT died (exit " .. code .. "):\n" .. err)
	test.equal(out, want, "JIT output; stderr:\n" .. err)
end

-- ============================================================================
-- P0-5: open upvalues across a pcall error
-- ============================================================================

test.it("an upvalue escaped through a pcall error keeps its value", function()
	both([[
		local saved
		local function mk()
			local x = { mark = "alive" }
			saved = function() return x end
			error("boom")
		end
		for i = 1, 200 do pcall(mk) end
		-- Reuse the abandoned register slots and collect the frame they held.
		local junk
		for i = 1, 500000 do junk = { i } end
		collectgarbage("collect")
		local v = saved()
		print(type(v), type(v) == "table" and v.mark or "n/a")
	]], "table\talive")
end)

test.it("a compiled frame's open upvalue list is closed on unwind", function()
	-- The JIT half runs with LJ_JIT_HOT=1, so mk crosses the threshold on its
	-- first call and this is a machine frame that errors out from under its
	-- epilogue; the registry in vm/closure.c must close the list.  (Do not
	-- call the internal jit._hot directly here: it bypasses the VM's
	-- jitCompiling bookkeeping, and with a hot threshold of 1 the compiler
	-- helpers then try to auto-compile themselves.)
	both([[
		local saved
		local function mk()
			local x = { mark = "alive" }
			saved = function() return x end
			error("boom")
		end
		for i = 1, 300 do pcall(mk) end
		local junk
		for i = 1, 500000 do junk = { i } end
		collectgarbage("collect")
		local v = saved()
		print(type(v), type(v) == "table" and v.mark or "n/a")
	]], "table\talive")
end)

test.it("a caught error does not break a surviving shared upvalue", function()
	both([[
		local n = 0
		local function bump()
			local ok = pcall(function() error("inner") end)
			n = n + 1
			return ok
		end
		for i = 1, 100 do bump() end
		print(n)
	]], "100")
end)

test.it("pcall restores the scratch pool after many errors", function()
	-- A longjmp skips every scratchLeave between the throw and pcall.  If the
	-- pool's depth ratcheted, the shared slabs would eventually run out or the
	-- depth would grow without bound; exercise it, then run code that needs a
	-- scratch buffer (a native call through call()) and an ordinary allocation.
	both([[
		for i = 1, 2000 do
			pcall(function() error({ i }) end)
		end
		local function f(x) return string.format("%d", x) end
		local ok, v = pcall(f, 7)
		print(ok, v, f(9))
	]], "true\t7\t9")
end)

test.it("a pcall error inside a nested inline frame keeps outer locals", function()
	both([[
		local a, b = 10, 20
		local function inner()
			local c = 30
			local ok = pcall(function() error("x") end)
			return ok, a + b + c
		end
		local ok, sum = inner()
		print(ok, sum, a, b)
	]], "false\t60\t10\t20")
end)

-- ============================================================================
-- P0-9: C-mediated recursion is bounded and catchable
-- ============================================================================

test.it("deep pcall nesting reaches the frame budget without a signal", function()
	-- Each level nests one more call()/run() pair, which the C-call guard now
	-- bounds.  The exact limit is not part of the contract: a clean catchable
	-- failure is.
	local code, out, err = run([[
		local function nest(n)
			if n == 0 then return 0 end
			local ok, r = pcall(nest, n - 1)
			if not ok then error(r) end
			return r + 1
		end
		print(nest(200))
		local ok, err = pcall(nest, 100000)
		print(ok, err)
	]], { LJ_NOJIT = "1" })
	test.equal(code, 0, err)
	test.equal(out, "200\nfalse\tstack overflow")
end)
