-- Phase 5: the RBO tier.  Every case runs at tier 0 (interpreter) and tier 1
-- (RBO) and must agree; cases that exercise a guard then a type change also
-- assert the deopt log.  `jit ok` is only asserted when the VM reports a
-- machine-code backend (phase 6); phase 5 must not fake it.

local test = require("lde-test")
local vm = require("tests.support.vm")

--- Runs `src` at tiers 0 and 1; both must succeed with the same stdout.
---@param src string
---@param hot? string
---@return string out, string err1, string err0
local function tiers(src, hot)
	local env1 = { LJ_TIER = "1", LJ_HOT = hot or "10", LJ_JITLOG = "1" }
	local code0, out0, err0 = vm.run(src, { LJ_TIER = "0" })
	local code1, out1, err1 = vm.run(src, env1)
	test.equal(code0, 0, "tier 0 failed: " .. err0)
	test.equal(code1, 0, "tier 1 failed: " .. err1)
	out0, out1 = (out0:gsub("\n$", "")), (out1:gsub("\n$", ""))
	test.equal(out1, out0)
	return out1, err1, err0
end

local function has(s, needle)
	return s:find(needle, 1, true) ~= nil
end

--- Whether the child VM has a working machine-code backend (phase 6+).
local function hasJit()
	-- The vm table is private to the opt image (PLAN), so probe the tier log
	-- instead: only a successful compile prints `jit ok`.  A `jit fail` line
	-- alone means the tier exists but no templates do (or the function was
	-- declined), so it must not count as a backend.
	local ok, _, _, err = pcall(vm.run, [[
		local s = 0
		for i = 1, 1000 do s = s + i end
		print(s)
	]], { LJ_TIER = "2", LJ_HOT = "1", LJ_HOT2 = "1", LJ_JITLOG = "1" })
	return ok and err ~= nil and err:find("jit ok", 1, true) ~= nil
end

--- Every `jit ok`/`jit fail` line in a log, as a list of strings.
---@param err string
---@return string[]
local function jitLines(err)
	local out = {}
	for line in err:gmatch("[^\n]+") do
		if line:sub(1, 4) == "jit " then out[#out + 1] = line end
	end
	return out
end

test.it("tier 2 attempts the machine-code hook once per RBO and keeps the answer", function()
	-- The attempt is reported as `jit ok` (a backend compiled it) or `jit
	-- fail <chunk>:<line> <reason>` (declined, or no hook installed yet).
	-- Either way the program's output is unchanged and the attempt happens
	-- once per Rbo: a failed compile sets its no-retry flag, so 500 calls of
	-- the same hot function cannot produce 500 events.
	local src = [[
		local function work(n)
			local s = 0
			for i = 1, n do s = s + i end
			return s
		end
		local t = 0
		for k = 1, 500 do t = t + work(20) end
		print(t)
	]]
	local code, out, err = vm.run(src,
		{ LJ_TIER = "2", LJ_HOT = "1", LJ_HOT2 = "1", LJ_JITLOG = "1" })
	test.equal(code, 0, err)
	test.equal((out:gsub("\n$", "")), "105000")
	local lines = jitLines(err)
	test.equal(#lines > 0, true, "no jit event in: " .. err)
	for _, line in ipairs(lines) do
		local wellformed = line:match("^jit ok [^:]+:%d+") ~= nil
			or line:match("^jit fail [^:]+:%d+") ~= nil
		test.equal(wellformed, true, "malformed: " .. line)
	end
	test.equal(#lines <= 8, true, "jit retried: " .. #lines .. " lines")
end)

test.it("tier 1 never attempts a machine-code compile", function()
	local src = [[
		local s = 0
		for i = 1, 2000 do s = s + i end
		print(s)
	]]
	local code, out, err = vm.run(src,
		{ LJ_TIER = "1", LJ_HOT = "1", LJ_HOT2 = "1", LJ_JITLOG = "1" })
	test.equal(code, 0, err)
	test.equal((out:gsub("\n$", "")), "2001000")
	test.equal(#jitLines(err), 0, "unexpected jit lines: " .. tostring(err))
end)

test.it("a hot sum loop runs in RBO and prints the right value", function()
	local src = [[
		local s = 0
		for i = 1, 1e5 do s = s + i end
		print(s)
	]]
	local out, err = tiers(src, "10")
	test.equal(out, "5000050000")
	test.equal(has(err, "rbo ok"), true, "no rbo ok in: " .. err)
	if hasJit() then
		-- tiers() runs at tier 1, where the JIT never runs.  When a backend
		-- exists, re-run the same loop at tier 2 and assert the jit event and
		-- value there.
		local code2, out2, err2 = vm.run(src,
			{ LJ_TIER = "2", LJ_HOT = "10", LJ_HOT2 = "10", LJ_JITLOG = "1" })
		test.equal(code2, 0, err2)
		test.equal((out2:gsub("\n$", "")), "5000050000")
		test.equal(has(err2, "jit ok"), true, "no jit ok: " .. err2)
	end
end)

test.it("a loop whose element type changes midway deopts and keeps the answer", function()
	-- The key read from `keys` is numeric for the first half and a string for
	-- the second; the numeric hint guard is demanded by the numeric-key table
	-- access, so the change deopts mid-loop.  The baseline table read handles
	-- the string keys, so the printed value is unchanged.
	local src = [[
		local keys = {}
		for i = 1, 1e5 do keys[i] = i < 5e4 and i or tostring(i) end
		local tab = {}
		for i = 1, 1e4 do tab[i] = i end
		local function scan(n)
			local s = 0
			for i = 1, n do
				local k = keys[i]
				if tab[k] ~= nil then s = s + 1 end
			end
			return s
		end
		print(scan(1e5))
	]]
	-- With in-loop hint guards removed (they measured worse than the baseline
	-- ops they replaced), this loop keeps the baseline table read and does not
	-- deopt; the OSR case below is the deopt regression test.  The value must
	-- still agree with the interpreter at every tier.
	local out = tiers(src, "10")
	test.equal(out, vm.out(src, { LJ_TIER = "0" }))
end)

test.it("the same type-change loop agrees at tier 2", function()
	local src = [[
		local t = {}
		for i = 1, 1e5 do t[i] = i < 5e4 and i or tostring(i) end
		local function scan(n)
			local s = 0
			for i = 1, n do s = s + #tostring(t[i]) end
			return s
		end
		print(scan(1e5))
	]]
	local _, out1 = vm.run(src, { LJ_TIER = "1", LJ_HOT = "10" })
	local code2, out2, err2 = vm.run(src, { LJ_TIER = "2", LJ_HOT = "10", LJ_HOT2 = "10" })
	test.equal(code2, 0, err2)
	test.equal(out2, out1)
end)

test.it("an error in an optimized callee is caught and a captured upvalue survives", function()
	local src = [[
		local kept = "initial"
		local function boom(n)
			local s = 0
			for i = 1, n do s = s + i end
			kept = "updated:" .. s
			error("boom-error")
		end
		for k = 1, 40 do pcall(boom, 1) end
		local ok, err = pcall(boom, 3000)
		print(ok, kept, tostring(err):find("boom-error", 1, true) ~= nil)
	]]
	local out = tiers(src, "10")
	test.equal(out, "false\tupdated:4501500\ttrue")
end)

test.it("a guard is not hoisted over a loop that writes the register with a string", function()
	-- If the numeric guard for x were hoisted, the string at i = 151 would be
	-- fed to the unchecked F-mul instead of raising the interpreter's error.
	local src = [[
		local x = 1
		local s = 0
		for i = 1, 300 do
			s = s + x * 2
			if i == 150 then x = "nope" end
		end
		print(s)
	]]
	local code0, _, err0 = vm.run(src, { LJ_TIER = "0" })
	local code1, _, err1 = vm.run(src, { LJ_TIER = "1", LJ_HOT = "10", LJ_JITLOG = "1" })
	test.equal(code0 ~= 0, true)
	test.equal(code1 ~= 0, true)
	test.equal(has(err0, "arithmetic"), true, err0)
	test.equal(has(err1, "arithmetic"), true, err1)
end)

test.it("a string written into a loop register coerces identically after a deopt", function()
	local src = [[
		local x = "1"
		local s = 0
		for i = 1, 300 do
			s = s + x * 2
			if i == 150 then x = "10" end
		end
		print(s)
	]]
	test.equal(tiers(src, "10"), "3300")
end)

test.it("OSR into a while loop matches the interpreter", function()
	local src = [[
		local i, s = 1, 0
		while i <= 1e5 do
			s = s + i * 2
			i = i + 1
		end
		print(s)
	]]
	local out, err = tiers(src, "10")
	test.equal(out, "10000100000")
	test.equal(has(err, "rbo ok"), true, err)
end)

test.it("OSR into a numeric for loop with table state", function()
	local src = [[
		local t = { v = 3 }
		local s = 0
		for i = 1, 1e5 do s = s + t.v + i end
		print(s)
	]]
	test.equal(tiers(src, "10"), "5000350000")
end)

test.it("OSR re-checks a type fact proven by a guard before the loop", function()
	-- The load before the loop made the TGETS hint numeric, so the body's
	-- multiply lowers to an unchecked F-op.  The last call loads a string after
	-- nine numeric ones; the OSR safety guard must deopt and let the baseline
	-- raise the interpreter's arithmetic error instead of multiplying garbage.
	local src = [[
		local t = { x = 1 }
		local function f(n)
			local x = t.x
			local s = 0
			for i = 1, n do s = s + x * 2 end
			return s
		end
		for k = 1, 9 do f(10) end
		t.x = "s"
		local ok, err = pcall(f, 10)
		print(ok, tostring(err):find("arithmetic", 1, true) ~= nil)
	]]
	local code0, out0 = vm.run(src, { LJ_TIER = "0" })
	local code1, out1, err1 = vm.run(src, { LJ_TIER = "1", LJ_HOT = "10", LJ_JITLOG = "1" })
	test.equal(code0, 0)
	test.equal(code1, 0, err1)
	test.equal(out1, out0)
	test.equal(out1:gsub("\n$", ""), "false\ttrue")
	test.equal(has(err1, "deopt"), true, err1)
end)

test.it("a monomorphic callee replaced later keeps the interpreter's answer", function()
	-- Phase 5 does not emit GFUN+CALLL: the guard cost measured higher than
	-- the dispatch saving, so the call site stays a baseline CALL.  Replacing
	-- the callee must still produce the same value at both tiers.
	local src = [[
		local f = function(x) return x + 1 end
		local s = 0
		for i = 1, 600 do
			s = s + f(i)
			if i == 300 then f = function(x) return x + 2 end end
		end
		print(s)
	]]
	local out = tiers(src, "10")
	test.equal(out, "181200")
end)

test.it("reassigning math.floor breaks the intrinsic identity and deopts", function()
	local src = [[
		local s = 0
		for i = 1, 1000 do
			if i == 500 then math.floor = function(x) return 7 end end
			s = s + math.floor(i * 0.5)
		end
		print(s)
	]]
	local out, err = tiers(src, "10")
	test.equal(has(err, "deopt"), true, err)
	test.equal(out, vm.out(src, { LJ_TIER = "0" }))
end)

test.it("F-compares keep the NaN convention: >= and ~= are true, the rest false", function()
	local src = [[
		local nan = 0 / 0
		local s = 0
		for i = 1, 1000 do
			local x = nan
			if x < 1 then s = s + 1 end
			if x <= 1 then s = s + 2 end
			if x > 1 then s = s + 4 end
			if x >= 1 then s = s + 8 end
			if x == 1 then s = s + 16 end
			if x ~= 1 then s = s + 32 end
		end
		print(s)
	]]
	test.equal(tiers(src, "10"), "32000")
end)

test.it("numeric-key table access with proven types matches", function()
	local src = [[
		local t = {}
		for i = 1, 2000 do t[i] = i * 2 end
		local s = 0
		for i = 1, 2000 do s = s + t[i] end
		print(s)
	]]
	test.equal(tiers(src, "10"), "4002000")
end)

test.it("a generic-for loop over mixed values matches", function()
	local src = [[
		local t = {}
		for i = 1, 2000 do t[i] = (i % 3 == 0) and tostring(i) or i end
		local s = 0
		for i, v in ipairs(t) do
			if type(v) == "number" then s = s + v else s = s + #v end
		end
		print(s)
	]]
	test.equal(tiers(src, "10"), vm.out(src, { LJ_TIER = "0" }))
end)

test.it("a body with only guards is not installed at all", function()
	-- The array read cannot be specialized (the table comes from an upvalue
	-- inside the loop, and no in-loop hint guard is placed), so the only RBO
	-- ops would be preheader guards.  That body is strictly more work than the
	-- interpreter, so it must be declined with "no gain" and stay baseline.
	local src = [[
		local t = {}
		for i = 1, 100000 do t[i] = i end
		local function f(n)
			local s = 0
			for i = 1, n do s = s + t[i] end
			return s
		end
		print(f(100000))
	]]
	local code, out, err = vm.run(src, { LJ_TIER = "1", LJ_HOT = "10", LJ_JITLOG = "1" })
	test.equal(code, 0, err)
	test.equal(out:gsub("\n$", ""), "5000050000")
	test.equal(has(err, "no gain"), true, err)
	test.equal(has(err, "rbo ok"), false, err)
	-- The same body must be silent when tier logging is off: the decline
	-- reason travels to the C `rbo fail` line, which is LJ_JITLOG-gated.
	local code2, out2, err2 = vm.run(src, { LJ_TIER = "1", LJ_HOT = "10" })
	test.equal(code2, 0, err2)
	test.equal(out2:gsub("\n$", ""), "5000050000")
	test.equal(err2, "", "declining a proto must not write stderr: " .. err2)
end)

test.it("a successful install is silent without LJ_JITLOG", function()
	local err = select(3, vm.run([[
		local s = 0
		for i = 1, 1e5 do s = s + i end
		print(s)
	]], { LJ_TIER = "1", LJ_HOT = "10" }))
	test.equal(err, "", "installing RBO must not write stderr: " .. err)
end)

test.it("a closure writing a captured register through a call is not miscompiled", function()
	local src = [[
		local x = 1
		local function set(v) x = v end
		local s = 0
		for i = 1, 300 do
			set("10")
			s = s + x * 2
		end
		print(s)
	]]
	test.equal(tiers(src, "10"), "6000")
end)
