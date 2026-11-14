-- GC correctness: marking is iterative (a deep live graph must not run off the
-- C stack during the collection an allocation triggers), generational barriers
-- keep an old parent's young child alive, and the collector has a public
-- control surface (collectgarbage) that later suites use.
--
-- Every case runs on the lj VM through lde-test: the collector only exists
-- there, and the crash these tests guard against (P0-8) is a process signal, so
-- the exit code is the assertion.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

-- Graph sizes.  A stress build (-DLJ_GC_STRESS) collects before every
-- allocation, which makes marking a 100k-node graph O(n^2); the stress recipe
-- therefore runs this file with
--   LJ_GC_TEST_N=300 LJ_GC_TEST_TABLES=300
-- and exercises the same code paths on small graphs.
local NODES  = tonumber(os.getenv("LJ_GC_TEST_N")) or 100000
local TABLES = tonumber(os.getenv("LJ_GC_TEST_TABLES")) or 20000

--- Runs a chunk on the lj VM.
---@param src string
---@return number? code, string stdout, string stderr
local function run(src)
	local proto = compile(parse(lex(src, "<gc-test>"), "<gc-test>"))
	if not proto then error("compilation produced no chunk") end
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if not code then error("failed to spawn " .. VM .. ": " .. tostring(stderr)) end
	return code, stdout or "", stderr or ""
end

--- Runs a chunk that is expected to succeed and returns trimmed stdout.
---@param src string
---@return string
local function out(src)
	local code, stdout, stderr = run(src)
	if code ~= 0 then
		error("vm exited " .. code .. ": " .. stderr .. "\n" .. stdout)
	end
	return (stdout:gsub("\n$", ""))
end

-- ============================================================================
-- Iterative marking
-- ============================================================================

test.it("a 100k-node table chain is marked without recursing", function()
	-- chain() builds the list iteratively, so the collector runs (the default
	-- threshold is 64k objects) while most of the chain is live and the walk
	-- from the root is ~100k tables deep.  The recursive marker this replaces
	-- overflowed the C stack there and died with SIGSEGV, which no Lua error
	-- can catch; the explicit worklist makes depth irrelevant.
	test.equal(out(([==[
		local function chain(n)
			local head = {}
			local cur = head
			for _ = 2, n do
				local node = {}
				cur[1] = node
				cur = node
			end
			return head
		end

		local function length(head)
			local n = 0
			while head do
				n = n + 1
				head = head[1]
			end
			return n
		end

		local head = chain(%d)
		collectgarbage("collect")            -- explicit walk of the live chain
		assert(length(head) == %d, "the live chain lost nodes")
		head = nil

		-- The old chain is garbage; the next collection has to trace a fresh
		-- deep chain to its end while the old one is unreachable.
		local second = chain(%d)
		collectgarbage("collect")
		assert(length(second) == %d, "the second chain lost nodes")
		print("ok")
	]==]):format(NODES, NODES, NODES, NODES)), "ok")
end)

test.it("a wide table grows the worklist and keeps every child", function()
	-- A chain leaves one pending object at a time; a table with 100k children
	-- queues all of them before draining, which is the other shape the marking
	-- stack has to handle.
	test.equal(out(([==[
		local wide = {}
		for i = 1, %d do wide[i] = { i } end
		collectgarbage("collect")
		assert(#wide == %d, "array length changed: " .. #wide)
		for i = 1, %d do assert(wide[i][1] == i, "bad node at " .. i) end
		print("ok")
	]==]):format(NODES, NODES, NODES)), "ok")
end)

test.it("repeated collection never loses a reachable value", function()
	test.equal(out([==[
		local t = {}
		for i = 1, 200 do t[i] = "value-" .. i end
		setmetatable(t, { __index = function() return "fallback" end })
		for _ = 1, 500 do
			collectgarbage("collect")
			assert(t[1] == "value-1", "lost the first value")
			assert(t[200] == "value-200", "lost the last value")
			assert(t[201] == "fallback", "lost the metatable")
		end
		print("ok")
	]==]), "ok")
end)

-- ============================================================================
-- collectgarbage
-- ============================================================================

test.it("collectgarbage count tracks live data", function()
	-- Each measurement is taken inside a function that holds the batch, so
	-- the batch is live for the count and unreachable when the function
	-- returns.  The stress build collects before every allocation, which
	-- leaves dead C-stack words the conservative scan still accepts until a
	-- later call overwrites them; that is retention, not a leak, so the
	-- shrink half is skipped there.
	local shrink = os.getenv("LJ_GC_TEST_N") and "" or ([==[
		collectgarbage("collect")
		collectgarbage("collect")
		local after = collectgarbage("count")
		assert(after < grown, "count did not shrink after the tables died")
	]==])
	test.equal(out(([==[
		local function churn(n)
			local keep = {}
			for i = 1, n do keep[i] = { i } end
			return collectgarbage("count")
		end
		collectgarbage("collect")
		local mid = churn(%d)
		local grown = churn(%d)
		assert(type(grown) == "number", "count is not a number")
		assert(grown > mid, "count did not grow with live tables")
		%s
		print("ok")
	]==]):format(TABLES, TABLES * 2, shrink)), "ok")
end)

test.it("an old table keeps the young child stored into it", function()
	-- The generational barrier's contract: once `keep` is old, a store into it
	-- of a freshly allocated table must put `keep` in the remembered set.  A
	-- missing barrier lets a minor collection reclaim the child while `keep`
	-- still points at its reused slot, so the field read below sees garbage
	-- (or the run crashes).  One million children forces many automatic
	-- collections; the stress build uses LJ_GC_TEST_N to stay small.
	local churn = tonumber(os.getenv("LJ_GC_TEST_N")) or 1000000
	test.equal(out(([==[
		local keep = { "old" }
		collectgarbage("collect")     -- promote keep to the old generation
		for i = 1, %d do
			local child = { i, tag = "child" }
			keep[1] = child           -- old parent -> young child, every time
		end
		collectgarbage("collect")
		assert(type(keep[1]) == "table", "the old table lost its child")
		assert(keep[1][1] == %d, "the child's field was not preserved: " .. tostring(keep[1][1]))
		assert(keep[1].tag == "child", "the child's field was not preserved")
		print("ok")
	]==]):format(churn, churn)), "ok")
end)

test.it("collectgarbage options match the collector's capabilities", function()
	test.equal(out([==[
		assert(collectgarbage() == 0, "collect() did not return 0")
		assert(collectgarbage("collect") == 0, "collect did not return 0")
		assert(collectgarbage("step") == true, "step did not report a finished cycle")
		assert(collectgarbage("count") >= 0, "count is negative")

		-- The reference implementation's pause and stop knobs have no meaning
		-- for this collector, so they are rejected instead of ignored.
		local ok, err = pcall(collectgarbage, "stop")
		assert(not ok, "an unsupported option was accepted")
		assert(type(err) == "string" and err:find("collectgarbage"), "unexpected error: " .. tostring(err))
		ok, err = pcall(collectgarbage, {})
		assert(not ok, "a non-string option was accepted")
		print("ok")
	]==]), "ok")
end)

test.it("an interned string still matches its table key after a collection", function()
	-- The intern table is weak: it drops entries marking did not reach.  A
	-- lookup must still find an entry that lives behind a dropped one, or the
	-- same bytes would be interned twice and equal strings would compare
	-- unequal.
	test.equal(out([==[
		collectgarbage("collect")
		local a = "gc-intern-" .. tostring(7)
		local b = "gc-intern-" .. tostring(7)
		assert(a == b, "concatenation did not intern")
		local t = {}
		t[a] = "hit"
		collectgarbage("collect")
		assert(t[b] == "hit", "equal strings no longer match as table keys")
		assert(t["gc-intern-7"] == "hit", "the key was not interned")
		assert(a == "gc-intern-7", "interned strings compare unequal")
		print("ok")
	]==]), "ok")
end)

-- ============================================================================
-- Failure paths
-- ============================================================================

test.it("a collected chunk still reports the same values", function()
	-- A run that allocates, collects and returns a result exercises the sweep
	-- followed by a value the caller uses (the collector must not free the
	-- returned string or table).
	test.equal(out([==[
		local function build(n)
			local t = { name = "built", n = n }
			for i = 1, n do t[i] = "s" .. i end
			collectgarbage("collect")
			return t
		end
		local t = build(1000)
		assert(t.name == "built" and t.n == 1000 and t[1000] == "s1000")
		print("ok")
	]==]), "ok")
end)

test.it("errors through a __call handler leave the call path balanced", function()
	-- Invoking a table goes through the marshalling pool, which takes a nesting
	-- level that a throw skips releasing; pcall restores the depth.  The leaked
	-- levels were not observable from Lua, so this checks the visible half: after
	-- thousands of caught errors, ordinary __call invocations still work.
	test.equal(out([==[
		local obj = setmetatable({}, { __call = function(_, n) return n + 1 end })
		for i = 1, 2000 do
			assert(obj(i) == i + 1, "call " .. i .. " failed")
			local ok = pcall(function() return obj("not a number") end)
			assert(not ok, "arithmetic on a string did not raise")
		end
		assert(obj(41) == 42, "the call path broke after caught errors")
		print("ok")
	]==]), "ok")
end)

test.it("cdata reachable only through a closed upvalue survives collection", function()
	-- The returned closure is the only path to the cdata, so a collector that
	-- misses closed upvalues (or the oversized-object membership test) frees
	-- or finalizes a live object.  A finalizer queued for a live cdata cannot
	-- be disarmed: queueFinalizer clears cdata->fin and keeps its own copy, so
	-- `ffi.gc(cd, nil)` afterwards is a no-op for it and "BAD" would print.
	-- The missing "BAD" is therefore the proof that marking reached the object
	-- and it was never queued.
	test.equal(out([==[
		local ffi = require('ffi')
		local function mk(cdata)
			local p = ffi.gc(cdata, function() print('BAD') end)
			return function() return p end
		end
		local ptr = mk(ffi.cast(ffi.ptr(ffi.i32), 777))    -- class-sized cdata
		local big = mk(ffi.arraytype(ffi.u8, 512)())  -- oversized: the gcDirect path
		collectgarbage('collect')
		collectgarbage('collect')
		ffi.gc(ptr(), nil)
		ffi.gc(big(), nil)
		print(type(ptr()), type(big()))
	]==]), "cdata\tcdata")
end)
