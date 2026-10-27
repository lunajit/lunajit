-- P0-6: a compiled loop region must not write stale registers over slots that a
-- callee mutated through an open upvalue.
--
-- A region copies the whole interpreter frame into its machine frame on entry
-- and writes every slot back on exit.  A local captured by a closure created
-- earlier in the same frame is an open upvalue whose slot still names the
-- interpreter register; a callee that writes it (or a closure created inside
-- the loop and escaped) updates the frame, and the region's stale copy used to
-- overwrite the update:
--
--   local m = 0
--   local function g() m = m + 1 end
--   for i = 1, 300 do g() end
--   print(m)                          -- 57 with the region, 300 interpreted
--
-- The fix has two halves: the hot trigger refuses a region for a frame with
-- open upvalues (the whole function is compiled instead, whose machine frame is
-- the upvalue's home), and a region prologue re-checks at every entry because
-- the same proto can be called again with a different captured state (CLOSURE
-- is refused inside a region, so the captured set cannot change while one owns
-- the loop).  These cases pin the interpreter-visible result and the absence of
-- dropped or replayed side effects.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<jit_writeback>"), "<jit_writeback>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

---@param src string
---@param env table<string, string>
---@return number code, string stdout, string stderr
local function run(src, env)
	local code, stdout, stderr = process.exec("timeout", { "10", VM, "-" },
		{ stdin = bytecode(src), env = env })
	return code, ((stdout or ""):gsub("\n$", "")), stderr or ""
end

-- Probe the VM, not the host: LJ_VM may name an interpreter-only binary.
local jitAvailable = (function()
	local code, stdout = run([[
		local function f(x) return x + 1 end
		for i = 1, 3 do f(i) end
		print(jit.iscompiled(f))
	]], { LJ_JIT_HOT = "1" })
	return code == 0 and stdout == "true"
end)()

local it = test.skipIf(not jitAvailable)

--- Runs the chunk in the interpreter and in machine code.  Both must exit
--- cleanly; the compiled run must actually have executed machine code, and its
--- output must match the interpreter byte for byte.
---@param src string
---@param want? string  expected interpreter stdout
local function both(src, want)
	local icode, iout, ierr = run(src, { LJ_NOJIT = "1" })
	test.equal(icode, 0, "interpreter failed (exit " .. tostring(icode) .. "): " .. ierr)
	if want then test.equal(iout, want) end

	local jcode, jout, jerr = run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
	test.equal(jcode, 0, "compiled run failed (exit " .. tostring(jcode) .. "): " .. jerr)
	test.truthy(
		jerr:match("machine%-code calls: [1-9]") or jerr:match("regions compiled: [1-9]"),
		"the JIT did not run machine code; stderr:\n" .. jerr)
	test.equal(jout, iout, "compiled output differs from the interpreter")
end

-- ============================================================================
-- The reported program
-- ============================================================================

it("a region does not write a stale copy over an upvalue write", function()
	both([[
		local m = 0
		local function g() m = m + 1 end
		for i = 1, 300 do g() end
		print(m)
	]], "300")
end)

it("a callee write and a region-local write interleave in program order", function()
	both([[
		local m = 0
		local calls = 0
		local function g() m = m + 1; calls = calls + 1 end
		for i = 1, 300 do
			g()
			m = m + 1000
			g()
		end
		print(m, calls)
	]], "300600\t600")
end)

it("a second closure over the same local sees every increment", function()
	-- The alias is read through a different closure, not the one the loop
	-- calls, so a dropped write shows up as a wrong read, not just a wrong
	-- final value.
	both([[
		local m = 0
		local function inc() m = m + 1 end
		local function get() return m end
		for i = 1, 300 do inc() end
		local seen = get()
		print(m, seen, m == seen)
	]], "300\t300\ttrue")
end)

it("jit.off(driver) still runs the loop correctly", function()
	both([[
		local m = 0
		local function g() m = m + 1 end
		local function driver()
			for i = 1, 300 do g() end
		end
		jit.off(driver)
		driver()
		print(m)
	]], "300")
end)

it("a closed upvalue does not block the region", function()
	-- The inner scope closes the upvalue before the loop; the loop then owns
	-- the register with no aliasing left, and the region may run.
	both([[
		local m = 0
		do
			local function g() m = m + 1 end
			m = m + 1
		end
		m = 0
		for i = 1, 300 do m = m + 1 end
		print(m)
	]], "300")
end)

-- ============================================================================
-- Captured state that appears only on a later invocation
-- ============================================================================

it("a region compiled for an uncaptured call bails when a later call captures the slot", function()
	-- The first call creates no upvalue over `m`, so the region compiles.  The
	-- second call takes the other branch and does capture `m`, so the region
	-- prologue must refuse the stale write-back and let the interpreter run.
	both([[
		local function driver(flag)
			local m = 0
			local g
			if flag then
				g = function() m = m + 1 end
			else
				g = function() return 0 end
			end
			for i = 1, 300 do g() end
			return m
		end
		print(driver(false), driver(true))
	]], "0\t300")
end)

it("a region-compiled helper survives the image jit.compile path", function()
	-- The image path loads the JIT bundle before jit.compile compiles the inner
	-- source, so the compiler's own loops can become regions.  The region
	-- prologue captured check and the exit refresh are C calls: the first used
	-- to leave its XMM clobber visible to the bail flush, and the second used to
	-- clobber rax (the region continuation pc).  Both produced interpreter
	-- re-entry crashes, seen as a SIGSEGV on `return type(v)`.
	local code, out, err = run([[
		local f = jit.compile("local v = ... return type(v)")
		print(f(1), f("x"), f(nil), f({}))
	]], { LJ_PROFILE = "1" })
	test.equal(code, 0, "jit.compile image path crashed (exit " .. tostring(code) .. "): " .. err)
	test.equal(out, "number\tstring\tnil\ttable")
end)

it("both region slots stay correct when the loop is entered repeatedly", function()
	-- Two hot loops in one proto fill both region slots; each call re-enters
	-- them with a frame whose captured set the compiler could not know.
	both([[
		local function driver(flag)
			local m = 0
			local g
			if flag then g = function() m = m + 1 end
			else g = function() return 0 end end
			for i = 1, 120 do g() end
			local n = 0
			for i = 1, 120 do n = n + i end
			return m + n
		end
		print(driver(false), driver(true), driver(false), driver(true))
	]], "7260\t7380\t7260\t7380")
end)
