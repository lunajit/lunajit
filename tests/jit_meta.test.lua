-- The JIT's own bookkeeping: the compilation counter's threshold, the
-- compiled-slot probe (jit.iscompiled), and the profiler's compile-failure
-- list.  These run on the lj VM because they observe the VM's Proto slots
-- and the bundle the VM loads, not the host-side code generator.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

--- Runs a chunk on the lj VM.
---@param src string
---@param env? table<string, string>
---@return number? code, string stdout, string stderr
local function run(src, env)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	local code, stdout, stderr = process.exec(VM, { "-" }, {
		stdin = proto:bytecode(),
		env = env,
	})
	if not code then error("failed to spawn " .. VM .. ": " .. tostring(stderr)) end
	return code, stdout or "", stderr or ""
end

--- stdout without the trailing newline.
---@param s string
---@return string
local function trim(s) return (s:gsub("\n$", "")) end

-- ============================================================================
-- jit.watch: n means n calls, not n + 1
-- ============================================================================

test.it("jit.watch compiles on call n, not call n + 1", function()
	-- The wrapper is the only place the compile is observable, so count the
	-- calls that reach M.compile: 15 plain calls must make none, the 16th one
	-- must make one, and later calls reuse it.  The explicit-n case repeats
	-- the same count for n = 3; a decrement-then-test off-by-one passes the
	-- result checks but compiles one call late, which the counters catch.
	local code, stdout = run([[
		local real = jit.compile
		local attempts = 0
		jit.compile = function(...) attempts = attempts + 1 return real(...) end
		local f = jit.watch('local a = ... return a * 2')
		for i = 1, 15 do f(i) end
		local at15 = attempts
		local r16 = f(16)
		local at16 = attempts
		local r17 = f(17)
		local at17 = attempts
		local g = jit.watch('local a = ... return a + 1', 3)
		for i = 1, 2 do g(i) end
		local gat2 = attempts
		local gr3 = g(3)
		local gat3 = attempts
		print(at15, at16, at17, r16, r17)
		print(gat2, gat3, gr3)
	]])
	test.equal(code, 0)
	test.equal(trim(stdout), "0\t1\t1\t32\t34\n1\t2\t4")
end)

-- ============================================================================
-- jit.iscompiled: the second region slot
-- ============================================================================

test.it("jit.iscompiled sees a compiled second region", function()
	-- Two hot loops fill region@88 and region2@104.  The test then writes the
	-- FALSE Value over region@88, leaving only region2 as an object, which is
	-- exactly the state a first-region compile failure leaves behind: the VM
	-- blacklists slot 1 and puts the next compiled region in slot 2.
	-- iscompiled has to look at 104 as well or it reports false.
	local code, stdout, stderr = run([[
		local function f()
			local a, b = 0, 0
			for i = 1, 300 do a = a + i end
			for i = 1, 300 do b = b + i end
			return a + b
		end
		local sum = f()
		local both = jit.iscompiled(f)
		local ffi = require("ffi")
		local proto = ffi.cast(ffi.ptr(ffi.u8),
			ffi.cast(ffi.ptr(ffi.u64), ffi.addr(f) + 16)[0])
		assert(proto[80 + 7] ~= 0xFF, "the whole function must not be compiled")
		assert(proto[88 + 7] == 0xFF and proto[104 + 7] == 0xFF,
			"both region slots must hold compiled code")
		-- FALSE is QNAN|2: 8,0,0,0,0,0,0xFC,0x7F (vm/value.h).
		proto[88], proto[89], proto[90], proto[91],
			proto[92], proto[93], proto[94], proto[95] = 2, 0, 0, 0, 0, 0, 0xFC, 0x7F
		print(sum, both, jit.iscompiled(f), proto[88 + 7], proto[104 + 7])
	]], { LJ_JIT_HOT = "56" })
	test.equal(code, 0, stderr)
	test.equal(trim(stdout), "90300\ttrue\ttrue\t127\t255")
end)

-- ============================================================================
-- The profiler's compile-failure list
-- ============================================================================

test.it("LJ_PROFILE lists each recorded compile failure once", function()
	-- A RETURN inside a numeric-for body cannot compile as a region ("returns
	-- inside a hot loop are not supported"), so the loop's back edge records a
	-- failure and falls back to the whole-function compiler.  The VM tries
	-- both region slots, so two entries are recorded.  The duplicate profiler
	-- bridge used to point jit._failures at a second, empty table, which made
	-- this list and the report's section vanish.
	local code, stdout, stderr = run([[
		local function f(x)
			local s = 0
			for i = 1, 300 do
				if i == x then return s end
				s = s + i
			end
			return s
		end
		print(f(1000), jit.iscompiled(f))
		print("failures", #jit._failures)
	]], { LJ_PROFILE = "1", LJ_JIT_HOT = "56" })
	test.equal(code, 0, stderr)
	local result, count = stdout:match("^(%d+)\ttrue\nfailures\t(%d+)")
	test.equal(result, "45150")
	test.truthy(tonumber(count) and tonumber(count) > 0,
		"the compile failures were recorded: " .. stdout)
	-- The VM's report reads the same table, so the section has to appear and
	-- print the recorded entries exactly once each.
	test.truthy(stderr:match("nyi / compile failures"), "no failure section:\n" .. stderr)
	local printed = 0
	for _ in stderr:gmatch("returns inside a hot loop are not supported") do
		printed = printed + 1
	end
	test.equal(printed, tonumber(count))
end)
