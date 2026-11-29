-- The trace backend (src/trace/asm.lua) and its x86-64 encoder integration.
--
-- Every case builds IR by hand (the way a recorder would), assembles it, and
-- executes the machine code in tests/support/mcrun.c.  mcrun prints the exit
-- number, the live snapshot slots it decoded from the snapshot blob, and the
-- final stack: that is how a trace's exit and exit restore are observed.
local test = require("lde-test")
local IR = require("lj.trace.ir")
local fold = require("lj.trace.opt.fold")
local asm = require("lj.trace.asm")

local T, OP = IR.T, IR.OP
local TWO32 = 4294967296

-- ------------------------------------------------------------- mcrun build

local function shell(command)
	local pipe = io.popen(command)
	if not pipe then return nil end
	local output = pipe:read("*a")
	pipe:close()
	return output
end

local function fileMtime(path)
	local out = shell("stat -c %Y " .. path .. " 2>/dev/null")
	if not out then return nil end
	return tonumber(out:match("%d+"))
end

local function fileSize(path)
	local out = shell("stat -c %s " .. path .. " 2>/dev/null")
	if not out then return nil end
	return tonumber(out:match("%d+"))
end

local MCRUN
local LAYOUT
local BUILD_ERROR
do
	local src = "tests/support/mcrun.c"
	local mtime = fileMtime(src)
	local size = fileSize(src)
	if mtime and size then
		local exe = string.format("%s/lj-mcrun-%d-%d",
			os.getenv("TMPDIR") or "/tmp", size, mtime)
		local present = shell("test -x " .. exe .. " && echo yes")
		local clang = shell("command -v clang 2>/dev/null")
		if (not present or not present:find("yes")) and clang
			and clang ~= "" then
			shell("clang -O1 -no-pie -o " .. exe .. " " .. src
				.. " -lm 2>/tmp/lj-mcrun-build.log")
			present = shell("test -x " .. exe .. " && echo yes")
			if not present or not present:find("yes") then
				-- macOS ld spells it -no_pie.
				shell("clang -O1 -Wl,-no_pie -o " .. exe .. " " .. src
					.. " -lm 2>/tmp/lj-mcrun-build.log")
				present = shell("test -x " .. exe .. " && echo yes")
			end
		end
		if present and present:find("yes") then
			MCRUN = exe
			local text = shell(exe .. " --layout")
			if text then
				local ok, layout = pcall(load(text))
				if ok and layout then LAYOUT = layout end
			end
		else
			BUILD_ERROR = shell("cat /tmp/lj-mcrun-build.log 2>/dev/null")
		end
	end
end

local mcReady = test.skipIf(MCRUN == nil)
local cases = 0
local uname = shell("uname -s") or ""
if not MCRUN and BUILD_ERROR and uname:find("Linux") then
	-- A toolchain is present but the driver did not build: never skip silently.
	test.it("the mcrun driver builds", function()
		error("mcrun build failed:\n" .. tostring(BUILD_ERROR))
	end)
end

-- --------------------------------------------------------------- utilities

local function hex(hi, lo) return string.format("0x%08x%08x", hi, lo) end

--- A boxed Value for a number.
local function vnum(x)
	local hi, lo = IR.numbits(x)
	return hex(hi, lo)
end

--- A boxed Value for an object at a (small) address.
local function vobj(addr)
	local lo = addr % TWO32
	local hi = 0xFFFC0000 + (addr - lo) / TWO32
	return hex(hi, lo)
end

local function newTrace()
	local J = IR.new()
	J.snap = {}
	return J
end

local function ctx()
	return {
		layout = LAYOUT,
		exitState = LAYOUT.exitState,
		exitHandler = LAYOUT.exitHandler,
		helpers = LAYOUT.helpers,
	}
end

local function le32(v)
	local out = {}
	for k = 1, 4 do
		local lo = v % 256
		out[k] = string.char(lo)
		v = (v - lo) / 256
	end
	return table.concat(out)
end

--- Write the code, sidecars and input; run mcrun; return parsed output.
local function execute(out, input)
	cases = cases + 1
	local base = os.tmpname() .. "-" .. cases
	local f = assert(io.open(base .. ".code", "wb"))
	f:write(out.code)
	f:close()
	local s = assert(io.open(base .. ".code.snap", "wb"))
	for _, w in ipairs(out.snap) do
		s:write(le32(w % TWO32))
	end
	s:close()
	local c = assert(io.open(base .. ".code.con", "w"))
	for _, bits in ipairs(out.consts64) do
		local h = "0x"
		for i = 8, 1, -1 do h = h .. string.format("%02x", bits:byte(i)) end
		c:write(h, "\n")
	end
	c:close()
	local inp = assert(io.open(base .. ".in", "w"))
	for _, v in ipairs(input or {}) do inp:write(v, "\n") end
	inp:close()
	local text = shell(MCRUN .. " " .. base .. ".code " .. base .. ".in") or ""
	os.remove(base .. ".code")
	os.remove(base .. ".code.snap")
	os.remove(base .. ".code.con")
	os.remove(base .. ".in")
	local result = { snap = {}, stack = {}, arr = {} }
	for line in text:gmatch("[^\n]+") do
		local key, a, b = line:match("^(%a+) (%d+) (0x%x+)$")
		if key == "snap" then
			result.snap[tonumber(a)] = b
		elseif key == "stack" then
			result.stack[tonumber(a)] = b
		elseif key == "arr" then
			result.arr[tonumber(a)] = b
		else
			result.exit = line:match("^exit (%d+)$") and tonumber(line:match("^exit (%d+)$"))
				or result.exit
			result.ret = line:match("^ret (%d+)$") and tonumber(line:match("^ret (%d+)$"))
				or result.ret
			if line:match("^upval ") then result.upval = line:match("0x%x+") end
			result.barriers = tonumber(line:match("^barriers (%d+)$")) or result.barriers
			result.bumps = tonumber(line:match("^bumps (%d+)$")) or result.bumps
		end
	end
	return result, text
end

--- Assemble or fail the test with the backend's reason.
local function assemble(J)
	local out, why = asm.assemble(J, ctx())
	if not out then error("assemble: " .. tostring(why)) end
	return out
end

local function snap(J, pc, entries)
	return J:snapshot(pc, entries or {}, {})
end

local function guard(J, ref, sn)
	J.snap[ref] = sn
end

-- ============================================================ arithmetic

mcReady("an arithmetic loop sums 1..N and exits with the loop values", function()
	local J = newTrace()
	local si = J:emit("SLOAD", T.INT + IR.GUARD, 0, 0)
	local ssum = J:emit("SLOAD", T.INT + IR.GUARD, 1, 0)
	guard(J, si, snap(J, 0))
	guard(J, ssum, snap(J, 1))
	J:emit("LOOP")
	local phis = J:emit("PHI", T.INT, ssum, 0)
	local phii = J:emit("PHI", T.INT, si, 0)
	local newi = fold(J, "ADD", T.INT, phii, J:kint(1))
	-- Test before adding the new index, so the exit restores i=6 and the sum
	-- of 1..5.
	local g = J:emit("LE", T.INT + IR.GUARD, newi, J:kint(5))
	local exitSn = snap(J, 2, { { 0, newi }, { 1, phis } })
	guard(J, g, exitSn)
	local newsum = fold(J, "ADD", T.INT, phis, newi)
	J.b[phis] = newsum
	J.b[phii] = newi
	local out = assemble(J)
	test.truthy(out.loop, "loop offset")
	local r = execute(out, { vnum(0), vnum(0) })
	test.equal(r.exit, exitSn - 1)
	test.equal(r.snap[0], vnum(6))
	test.equal(r.snap[1], vnum(15))
	test.equal(r.stack[0], vnum(6))
end)

mcReady("guarded loads exit on the failing snapshot", function()
	local J = newTrace()
	local a = J:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
	local s1 = snap(J, 0)
	guard(J, a, s1)
	local b = J:emit("SLOAD", T.NUM + IR.GUARD, 1, 0)
	local s2 = snap(J, 1, { { 0, a } })
	guard(J, b, s2)
	local sum = fold(J, "ADD", T.NUM, a, b)
	local g = J:emit("LT", T.INT + IR.GUARD, sum, J:knum(0))
	local s3 = snap(J, 2, { { 0, sum } })
	guard(J, g, s3)
	local out = assemble(J)
	-- slot 1 is nil, so the second SLOAD guard fails.
	local r = execute(out, { vnum(1.5), hex(0x7FFC0000, 1) })
	test.equal(r.exit, s2 - 1)
	test.equal(r.snap[0], vnum(1.5))
end)

mcReady("PRI snapshot entries round-trip nil, false and true", function()
	local J = newTrace()
	local a = J:emit("SLOAD", T.INT + IR.GUARD, 0, 0)
	guard(J, a, snap(J, 0))
	-- The entry word is slot << 16 | kind << 12 | loc, with kind 1 (PRI) and
	-- loc 0 nil / 1 false / 2 true.
	local sn = snap(J, 1, {
		{ 1, J:kpri(T.NIL) },
		{ 2, J:kpri(T.FALSE) },
		{ 3, J:kpri(T.TRUE) },
	})
	local g = J:emit("LT", T.INT + IR.GUARD, a, J:kint(0))
	guard(J, g, sn)
	local out = assemble(J)
	local r = execute(out, { vnum(1) })
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[1], hex(0x7FFC0000, 1))
	test.equal(r.snap[2], hex(0x7FFC0000, 2))
	test.equal(r.snap[3], hex(0x7FFC0000, 3))
end)

mcReady("an ordered comparison with a NaN exits", function()
	local J = newTrace()
	local a = J:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
	local s1 = snap(J, 0)
	guard(J, a, s1)
	local b = J:emit("SLOAD", T.NUM + IR.GUARD, 1, 0)
	local s2 = snap(J, 1)
	guard(J, b, s2)
	local g = J:emit("LT", T.INT + IR.GUARD, a, b)
	local s3 = snap(J, 2, { { 0, a }, { 1, b } })
	guard(J, g, s3)
	local out = assemble(J)
	local r = execute(out, { vnum(1), hex(0x7FF80000, 0) })
	test.equal(r.exit, s3 - 1)
	test.equal(r.snap[0], vnum(1))
	test.equal(r.snap[1], hex(0x7FF80000, 0))
end)

mcReady("twenty live numbers spill and still sum correctly", function()
	local J = newTrace()
	local refs = {}
	local input = {}
	local total = 0
	for i = 0, 19 do
		local v = i + 1
		local r = J:emit("SLOAD", T.NUM + IR.GUARD, i, 0)
		local s = snap(J, i)
		guard(J, r, s)
		refs[i] = r
		input[i + 1] = vnum(v)
		total = total + v
	end
	local sum = refs[0]
	for i = 1, 19 do
		sum = fold(J, "ADD", T.NUM, sum, refs[i])
	end
	local g = J:emit("LT", T.INT + IR.GUARD, sum, J:knum(0))
	-- refs[0] has no register yet at the guard (its SLOAD is earlier in IR),
	-- so this snapshot entry is a spill slot.
	local sn = snap(J, 99, { { 0, sum }, { 1, refs[0] } })
	guard(J, g, sn)
	local out = assemble(J)
	local r = execute(out, input)
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(total))
	test.equal(r.snap[1], vnum(1))
end)

mcReady("int overflow exits through the overflow guard", function()
	local J = newTrace()
	local a = J:emit("SLOAD", T.INT + IR.GUARD, 0, 0)
	guard(J, a, snap(J, 0))
	local ov = J:emit("ADDOV", T.INT + IR.GUARD, a, J:kint(1))
	local sn = snap(J, 1, { { 0, a } })
	guard(J, ov, sn)
	local out = assemble(J)
	local r = execute(out, { vnum(2147483647) })
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(2147483647))
end)

mcReady("an array load/add/store loop updates the fake table", function()
	local J = newTrace()
	local tab = J:kgc(LAYOUT.fake_tab, T.TAB)
	local arr = J:emit("FLOAD", T.PTR, tab, asm.FIELD.ARR)
	J:emit("LOOP")
	local phii = J:emit("PHI", T.INT, J:kint(0), 0)
	local addr = fold(J, "AREF", T.PTR, arr, phii)
	local v = J:emit("ALOAD", T.NUM + IR.GUARD, addr, 0)
	guard(J, v, snap(J, 1))
	local nv = fold(J, "ADD", T.NUM, v, J:knum(1))
	J:emit("ASTORE", T.NIL, addr, nv)
	local newi = fold(J, "ADD", T.INT, phii, J:kint(1))
	J.b[phii] = newi
	local g = J:emit("LT", T.INT + IR.GUARD, newi, J:kint(3))
	local sn = snap(J, 2, { { 0, newi } })
	guard(J, g, sn)
	local out = assemble(J)
	local r = execute(out, {})
	test.equal(r.exit, sn - 1)
	test.equal(r.arr[0], vnum(11))
	test.equal(r.arr[1], vnum(21))
	test.equal(r.arr[2], vnum(31))
	test.equal(r.arr[3], vnum(40))
	test.equal(r.snap[0], vnum(3))
end)

mcReady("HREFK hits a node and misses on a different key", function()
	local J = newTrace()
	local tab = J:kgc(LAYOUT.fake_tab, T.TAB)
	local node = J:emit("FLOAD", T.PTR, tab, asm.FIELD.NODE)
	local kslot = J:kslot(J:knum(77), 2)
	local h = J:emit("HREFK", T.PTR, node, kslot)
	local s1 = snap(J, 0, {})
	guard(J, h, s1)
	local v = J:emit("HLOAD", T.NUM, h, 0)
	local g = J:emit("LT", T.INT + IR.GUARD, v, J:knum(0))
	local s2 = snap(J, 1, { { 0, v } })
	guard(J, g, s2)
	local hit = assemble(J)
	local r = execute(hit, {})
	test.equal(r.exit, s2 - 1)
	test.equal(r.snap[0], vnum(7.5))

	-- Same node slot, wrong key: the HREFK guard exits.
	local J2 = newTrace()
	local tab2 = J2:kgc(LAYOUT.fake_tab, T.TAB)
	local node2 = J2:emit("FLOAD", T.PTR, tab2, asm.FIELD.NODE)
	local kslot2 = J2:kslot(J2:knum(77), 3)
	local h2 = J2:emit("HREFK", T.PTR, node2, kslot2)
	local m1 = snap(J2, 0, {})
	guard(J2, h2, m1)
	local v2 = J2:emit("HLOAD", T.NUM, h2, 0)
	local g2 = J2:emit("LT", T.INT + IR.GUARD, v2, J2:knum(0))
	guard(J2, g2, snap(J2, 1, { { 0, v2 } }))
	local miss = assemble(J2)
	local r2 = execute(miss, {})
	test.equal(r2.exit, m1 - 1)
end)

mcReady("PHIs swap a and b at the loop back edge", function()
	local J = newTrace()
	J:emit("LOOP")
	local pa = J:emit("PHI", T.INT, J:kint(1), 0)
	local pb = J:emit("PHI", T.INT, J:kint(2), 0)
	local pi = J:emit("PHI", T.INT, J:kint(0), 0)
	J.b[pa] = pb
	J.b[pb] = pa
	local newi = fold(J, "ADD", T.INT, pi, J:kint(1))
	J.b[pi] = newi
	local g = J:emit("LT", T.INT + IR.GUARD, newi, J:kint(4))
	local sn = snap(J, 0, { { 0, pa }, { 1, pb }, { 2, newi } })
	guard(J, g, sn)
	local out = assemble(J)
	local r = execute(out, {})
	test.equal(r.exit, sn - 1)
	-- Three completed back-edge swaps, so a=2 and b=1 at the failing guard.
	test.equal(r.snap[0], vnum(2))
	test.equal(r.snap[1], vnum(1))
	test.equal(r.snap[2], vnum(4))
end)

mcReady("CALLN calls the pow helper with two arguments", function()
	local J = newTrace()
	local call = J:emit("CALLN", T.NUM, J:knum(2), J:knum(3))
	J.helper = { [call] = "pow" }
	local g = J:emit("LT", T.INT + IR.GUARD, call, J:knum(0))
	local sn = snap(J, 0, { { 0, call } })
	guard(J, g, sn)
	local out = assemble(J)
	local r = execute(out, {})
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(8))
end)

mcReady("integer bit operations and shifts", function()
	local J = newTrace()
	local a = J:emit("SLOAD", T.INT + IR.GUARD, 0, 0)
	local b = J:emit("SLOAD", T.INT + IR.GUARD, 1, 0)
	guard(J, a, snap(J, 0))
	guard(J, b, snap(J, 1))
	local x = fold(J, "BSHL", T.INT, a, J:kint(2))
	local y = fold(J, "BSHR", T.INT, b, J:kint(1))
	local z = fold(J, "BXOR", T.INT, x, y)
	local w = fold(J, "BAND", T.INT, z, J:kint(255))
	local v = fold(J, "BOR", T.INT, w, J:kint(2))
	local n = fold(J, "BNOT", T.INT, v)
	-- Variable shift count goes through cl.
	local sh = fold(J, "BSHL", T.INT, n, b)
	local t = fold(J, "BSAR", T.INT, sh, J:kint(2))
	local m = fold(J, "MUL", T.INT, t, J:kint(2))
	local sub = fold(J, "SUB", T.INT, m, t) -- t
	local add = fold(J, "ADD", T.INT, sub, J:kint(0))
	local g = J:emit("EQ", T.INT + IR.GUARD, add, J:kint(-88))
	guard(J, g, snap(J, 2))
	local g2 = J:emit("LT", T.INT + IR.GUARD, add, J:kint(-1000))
	local sn = snap(J, 3, { { 0, add } })
	guard(J, g2, sn)
	local out = assemble(J)
	local r = execute(out, { vnum(10), vnum(3) })
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(-88))
end)

mcReady("numeric unary, min/max and fpm ops agree with Lua", function()
	local J = newTrace()
	local a = J:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
	local b = J:emit("SLOAD", T.NUM + IR.GUARD, 1, 0)
	guard(J, a, snap(J, 0))
	guard(J, b, snap(J, 1))
	local x, y = -2.7, 4.0
	local steps = {
		fold(J, "NEG", T.NUM, a),
		fold(J, "ABS", T.NUM, a),
		fold(J, "FPMATH", T.NUM, a, IR.FPM.FLOOR),
		fold(J, "FPMATH", T.NUM, b, IR.FPM.CEIL),
		fold(J, "FPMATH", T.NUM, b, IR.FPM.SQRT),
		fold(J, "MIN", T.NUM, a, b),
		fold(J, "MAX", T.NUM, a, b),
	}
	local values = {
		-x, math.abs(x), math.floor(x), math.ceil(y), math.sqrt(y),
		math.min(x, y), math.max(x, y),
	}
	local sum = steps[1]
	local expected = values[1]
	for i = 2, #steps do
		sum = fold(J, "ADD", T.NUM, sum, steps[i])
		expected = expected + values[i]
	end
	local g = J:emit("LT", T.INT + IR.GUARD, sum, J:knum(0))
	local sn = snap(J, 2, { { 0, sum } })
	guard(J, g, sn)
	local out = assemble(J)
	local r = execute(out, { vnum(x), vnum(y) })
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(expected))
end)

mcReady("CONV converts ints to doubles and guards narrowing", function()
	-- INT -> NUM
	local J = newTrace()
	local i = J:emit("SLOAD", T.INT + IR.GUARD, 0, 0)
	guard(J, i, snap(J, 0))
	local c = fold(J, "CONV", T.NUM, i, IR.convmode(T.INT, T.NUM))
	local g = J:emit("LT", T.INT + IR.GUARD, c, J:knum(0))
	local sn = snap(J, 1, { { 0, c } })
	guard(J, g, sn)
	local r = execute(assemble(J), { vnum(7) })
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(7))

	-- NUM -> INT of a fractional value must exit the guarded conversion.
	local J2 = newTrace()
	local n = J2:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
	guard(J2, n, snap(J2, 0))
	local c2 = J2:emit("CONV", T.INT + IR.GUARD, n, IR.convmode(T.NUM, T.INT))
	local sn2 = snap(J2, 1, { { 0, n } })
	guard(J2, c2, sn2)
	local r2 = execute(assemble(J2), { vnum(1.5) })
	test.equal(r2.exit, sn2 - 1)
	test.equal(r2.snap[0], vnum(1.5))

	-- ... and succeed for an integral value.
	local J3 = newTrace()
	local n3 = J3:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
	guard(J3, n3, snap(J3, 0))
	local c3 = J3:emit("CONV", T.INT + IR.GUARD, n3, IR.convmode(T.NUM, T.INT))
	guard(J3, c3, snap(J3, 1))
	local g3 = J3:emit("LT", T.INT + IR.GUARD, c3, J3:kint(0))
	local sn3 = snap(J3, 2, { { 0, c3 } })
	guard(J3, g3, sn3)
	local r3 = execute(assemble(J3), { vnum(3) })
	test.equal(r3.exit, sn3 - 1)
	test.equal(r3.snap[0], vnum(3))
end)

mcReady("materialized compares produce 0/1 including NaN", function()
	local function runWith(second)
		local J = newTrace()
		local a = J:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
		local b = J:emit("SLOAD", T.NUM + IR.GUARD, 1, 0)
		guard(J, a, snap(J, 0))
		guard(J, b, snap(J, 1))
		local lt = J:emit("LT", T.INT, a, b)
		local g = J:emit("GT", T.INT + IR.GUARD, lt, J:kint(5))
		local sn = snap(J, 2, { { 0, lt } })
		guard(J, g, sn)
		local r = execute(assemble(J), { vnum(1), second })
		return r, sn
	end
	local r, sn = runWith(vnum(2))
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(1))
	local r2, sn2 = runWith(hex(0x7FF80000, 0))
	test.equal(r2.exit, sn2 - 1)
	test.equal(r2.snap[0], vnum(0))
end)

mcReady("priority loads guard nil/false/true", function()
	local J = newTrace()
	local a = J:emit("SLOAD", T.NIL + IR.GUARD, 0, 0)
	guard(J, a, snap(J, 0))
	local b = J:emit("SLOAD", T.FALSE + IR.GUARD, 1, 0)
	guard(J, b, snap(J, 1))
	local out = assemble(J)
	local r = execute(out, { hex(0x7FFC0000, 1), vnum(1) })
	test.equal(r.exit, 1)
end)

mcReady("pointer loads and EQ against nil", function()
	local J = newTrace()
	local t = J:emit("SLOAD", T.TAB + IR.GUARD, 0, 0)
	guard(J, t, snap(J, 0))
	local g = J:emit("EQ", T.INT + IR.GUARD, t, J:kpri(T.NIL))
	local sn = snap(J, 1, { { 0, t } })
	guard(J, g, sn)
	local out = assemble(J)
	local input = vobj(LAYOUT.fake_tab)
	local r = execute(out, { input })
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], input)
end)

mcReady("FLOAD, ULOAD and HSTORE/HLOAD", function()
	local J = newTrace()
	local tab = J:kgc(LAYOUT.fake_tab, T.TAB)
	local asize = J:emit("FLOAD", T.INT, tab, asm.FIELD.ASIZE)
	local node = J:emit("FLOAD", T.PTR, tab, asm.FIELD.NODE)
	local up = J:emit("ULOAD", T.NUM, J:kgc(LAYOUT.fake_upval, T.CDATA), 0)
	local kslot = J:kslot(J:knum(0), 4)
	local h = J:emit("HREFK", T.PTR, node, kslot)
	guard(J, h, snap(J, 0))
	J:emit("HSTORE", T.NIL, h, J:knum(123))
	local back = J:emit("HLOAD", T.NUM, h, 0)
	local g = J:emit("LT", T.INT + IR.GUARD, back, J:knum(0))
	local sn = snap(J, 1, { { 0, asize }, { 1, up }, { 2, back } })
	guard(J, g, sn)
	local out = assemble(J)
	local r = execute(out, {})
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(8))
	test.equal(r.snap[1], vnum(42.5))
	test.equal(r.snap[2], vnum(123))
end)

mcReady("unsupported IR returns a nyi reason", function()
	local J = newTrace()
	-- Keep the value live (snapshotted), or the allocator never asks the
	-- backend to encode it.
	local m = J:emit("MOD", T.NUM, J:knum(5), J:knum(2))
	local g = J:emit("EQ", T.NUM + IR.GUARD, m, J:knum(0))
	local sn = snap(J, 0, { { 0, m } })
	guard(J, g, sn)
	local out, why = asm.assemble(J, ctx())
	test.equal(out, nil)
	test.equal(why, "nyi:MOD type")
end)

mcReady("INT MOD by a constant is exact floor-mod for every sign", function()
	local cases = { 3, 5, 7, 100, 1000 }
	local values = {
		-2147483647, -2147483646, -1001, -1000, -7, -3, -2, -1, 0, 1, 2, 3,
		7, 1000, 1001, 2147483646,
	}
	for _, d in ipairs(cases) do
		local J = newTrace()
		local x = J:emit("SLOAD", T.INT, 0, 0)
		local m = J:emit("MOD", T.INT, x, J:kint(d))
		-- Always-exit guard (m < d cannot be 2^31-1) so the snapshot decodes.
		local g = J:emit("EQ", T.INT + IR.GUARD, m, J:kint(2147483647))
		local sn = snap(J, 1, { { 0, x }, { 1, m } })
		guard(J, g, sn)
		local out = assemble(J)
		for _, v in ipairs(values) do
			local r = execute(out, { vnum(v) })
			test.equal(r.exit, sn - 1)
			local want = v % d
			if want < 0 then want = want + d end
			test.equal(r.snap[0], vnum(v))
			test.equal(r.snap[1], vnum(want))
		end
	end
end)

mcReady("snapshot frames carry their closure constant, pc and base", function()
	local J = newTrace()
	local a = J:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
	local closure = J:kgc(0x1234, T.FUNC)
	local sn = snap(J, 7, { { 0, a } })
	J.snaps[sn].frames = { { closure, 42, -1 } }
	guard(J, a, sn)
	local out = assemble(J)
	test.equal(out.snap[1], 7)
	test.equal(out.snap[2], 1)
	test.equal(out.snap[3], 1)
	test.equal(out.snap[4], 0) -- closure constant index
	test.equal(out.snap[5], 42)
	test.equal(out.snap[6], 4294967295) -- base offset -1 as uint32
	local kind = math.floor(out.snap[7] / 4096) % 16
	test.truthy(kind == 4 or kind == 7, "NUM entry")
	test.equal(out.consts[1], 0x1234)
	test.equal(#out.consts, 1)
end)

mcReady("ctx.addr resolves a non-numeric KGC constant", function()
	local obj = {}
	local J = newTrace()
	local tab = J:kgc(obj, T.TAB)
	local asize = J:emit("FLOAD", T.INT, tab, asm.FIELD.ASIZE)
	local g = J:emit("LT", T.INT + IR.GUARD, asize, J:kint(0))
	local sn = snap(J, 0, { { 0, asize } })
	guard(J, g, sn)
	local c = ctx()
	c.addr = function(o)
		if o == obj then return LAYOUT.fake_tab end
		return nil
	end
	local out = asm.assemble(J, c)
	test.truthy(out, "assembled with ctx.addr")
	local r = execute(out, {})
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(8))
end)

mcReady("a guard without a snapshot is rejected", function()
	local J = newTrace()
	J:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
	local out, why = asm.assemble(J, ctx())
	test.equal(out, nil)
	test.equal(why, "nyi:guard without snapshot")
end)

mcReady("a variable shift keeps a displaced rcx value intact", function()
	local J = newTrace()
	local refs = {}
	local total = 0
	for i = 0, 12 do
		local r = J:emit("SLOAD", T.INT + IR.GUARD, i, 0)
		guard(J, r, snap(J, i))
		refs[i] = r
		total = total + i + 1
	end
	local sum = refs[0]
	for i = 1, 12 do sum = fold(J, "ADD", T.INT, sum, refs[i]) end
	local sh = fold(J, "BSHL", T.INT, sum, refs[12])
	local g = J:emit("EQ", T.INT + IR.GUARD, sh, J:kint(0))
	-- Ordering the snapshot entries makes rcx hold refs[0] at the shift, so
	-- the variable-count path has to save, use cl and reload a live value.
	local sn = snap(J, 20, { { 0, sum }, { 1, refs[0] }, { 2, sh } })
	guard(J, g, sn)
	local out = assemble(J)
	local input = {}
	for i = 1, 13 do input[i] = vnum(i) end
	local r = execute(out, input)
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(91))
	test.equal(r.snap[1], vnum(1))
	test.equal(r.snap[2], vnum(91 * 8192))
end)

mcReady("a LOOP can only appear after its PHIs", function()
	local J = newTrace()
	J:emit("PHI", T.INT, J:kint(0), J:kint(0))
	J:emit("LOOP")
	local out, why = asm.assemble(J, ctx())
	test.equal(out, nil)
	test.equal(why, "nyi:PHI before LOOP")
end)

mcReady("array stores box objects and convert ints to doubles", function()
	local J = newTrace()
	local tab = J:kgc(LAYOUT.fake_tab, T.TAB)
	local arr = J:emit("FLOAD", T.PTR, tab, asm.FIELD.ARR)
	local a0 = fold(J, "AREF", T.PTR, arr, J:kint(0))
	local a1 = fold(J, "AREF", T.PTR, arr, J:kint(1))
	J:emit("ASTORE", T.NIL, a0, tab)
	J:emit("ASTORE", T.NIL, a1, J:kint(7))
	local g = J:emit("EQ", T.INT + IR.GUARD, J:kint(0), J:kint(1))
	guard(J, g, snap(J, 0))
	local out = assemble(J)
	local r = execute(out, {})
	test.equal(r.exit, 0)
	test.equal(r.arr[0], vobj(LAYOUT.fake_tab))
	test.equal(r.arr[1], vnum(7))
end)

mcReady("an object kind guard rejects an object of another kind", function()
	local J = newTrace()
	local t = J:emit("SLOAD", T.TAB + IR.GUARD, 0, 0)
	guard(J, t, snap(J, 0))
	local g = J:emit("LT", T.INT + IR.GUARD, J:kint(0), J:kint(1))
	guard(J, g, snap(J, 1))
	local out = assemble(J)
	-- fake_arr starts with the double 10.0, whose first byte is not O_TAB.
	local r = execute(out, { vobj(LAYOUT.fake_arr) })
	test.equal(r.exit, 0)
end)

mcReady("every numeric comparison guard follows Lua semantics", function()
	local function truth(name, a, b)
		if name == "LT" then return a < b end
		if name == "GE" then return a >= b end
		if name == "LE" then return a <= b end
		if name == "GT" then return a > b end
		if name == "EQ" then return a == b end
		if name == "NE" then return a ~= b end
		if name == "ULT" then return not (a >= b) end
		if name == "UGE" then return not (a < b) end
		if name == "ULE" then return not (a > b) end
		return not (a <= b) -- UGT / ABC
	end
	local names = { "LT", "GE", "LE", "GT", "EQ", "NE",
		"ULT", "UGE", "ULE", "UGT" }
	local pairsIN = { { 1, 2 }, { 2, 1 }, { 2, 2 }, { 0 / 0, 1 } }
	for _, name in ipairs(names) do
		for _, pair in ipairs(pairsIN) do
			local J = newTrace()
			local a = J:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
			local b = J:emit("SLOAD", T.NUM + IR.GUARD, 1, 0)
			guard(J, a, snap(J, 0))
			guard(J, b, snap(J, 1))
			local g = J:emit(name, T.INT + IR.GUARD, a, b)
			guard(J, g, snap(J, 2))
			local r = execute(assemble(J), { vnum(pair[1]), vnum(pair[2]) })
			local pass = truth(name, pair[1], pair[2])
			if pass then
				test.equal(r.exit, nil, name .. " should pass")
			else
				test.equal(r.exit, 2, name .. " should exit")
			end
		end
	end
end)

mcReady("every integer comparison guard follows Lua semantics", function()
	local function truth(name, a, b)
		local ua = a < 0 and a + TWO32 or a
		local ub = b < 0 and b + TWO32 or b
		if name == "LT" then return a < b end
		if name == "GE" then return a >= b end
		if name == "LE" then return a <= b end
		if name == "GT" then return a > b end
		if name == "EQ" then return a == b end
		if name == "NE" then return a ~= b end
		if name == "ULT" then return ua < ub end
		if name == "UGE" then return ua >= ub end
		if name == "ULE" then return ua <= ub end
		return ua > ub
	end
	local names = { "LT", "GE", "LE", "GT", "EQ", "NE",
		"ULT", "UGE", "ULE", "UGT" }
	local pairsIN = { { -1, 1 }, { 1, -1 }, { 2, 2 }, { 0, -1 } }
	for _, name in ipairs(names) do
		for _, pair in ipairs(pairsIN) do
			local J = newTrace()
			local a = J:emit("SLOAD", T.INT + IR.GUARD, 0, 0)
			local b = J:emit("SLOAD", T.INT + IR.GUARD, 1, 0)
			guard(J, a, snap(J, 0))
			guard(J, b, snap(J, 1))
			local g = J:emit(name, T.INT + IR.GUARD, a, b)
			guard(J, g, snap(J, 2))
			local r = execute(assemble(J), { vnum(pair[1]), vnum(pair[2]) })
			local pass = truth(name, pair[1], pair[2])
			if pass then
				test.equal(r.exit, nil, name .. " should pass")
			else
				test.equal(r.exit, 2, name .. " should exit")
			end
		end
	end
end)

mcReady("materialized comparisons yield 0/1 for every op", function()
	local names = { "LT", "GE", "LE", "GT", "EQ", "NE",
		"ULT", "UGE", "ULE", "UGT" }
	local function truthNum(name, a, b)
		if name == "LT" then return a < b end
		if name == "GE" then return a >= b end
		if name == "LE" then return a <= b end
		if name == "GT" then return a > b end
		if name == "EQ" then return a == b end
		if name == "NE" then return a ~= b end
		if name == "ULT" then return not (a >= b) end
		if name == "UGE" then return not (a < b) end
		if name == "ULE" then return not (a > b) end
		return not (a <= b)
	end
	local function truthInt(name, a, b)
		local ua = a < 0 and a + TWO32 or a
		local ub = b < 0 and b + TWO32 or b
		if name == "LT" then return a < b end
		if name == "GE" then return a >= b end
		if name == "LE" then return a <= b end
		if name == "GT" then return a > b end
		if name == "EQ" then return a == b end
		if name == "NE" then return a ~= b end
		if name == "ULT" then return ua < ub end
		if name == "UGE" then return ua >= ub end
		if name == "ULE" then return ua <= ub end
		return ua > ub
	end
	local function check(name, t, v0, v1, want)
		local J = newTrace()
		local a = J:emit("SLOAD", t + IR.GUARD, 0, 0)
		local b = J:emit("SLOAD", t + IR.GUARD, 1, 0)
		guard(J, a, snap(J, 0))
		guard(J, b, snap(J, 1))
		local c = J:emit(name, T.INT, a, b)
		local g = J:emit("EQ", T.INT + IR.GUARD, c, J:kint(99))
		local sn = snap(J, 2, { { 0, c } })
		guard(J, g, sn)
		local r = execute(assemble(J), { v0, v1 })
		test.equal(r.exit, sn - 1)
		test.equal(r.snap[0], vnum(want))
	end
	local pairsN = { { 1, 2 }, { 2, 1 }, { 2, 2 }, { 0 / 0, 1 } }
	for _, name in ipairs(names) do
		for _, p in ipairs(pairsN) do
			check(name, T.NUM, vnum(p[1]), vnum(p[2]),
				truthNum(name, p[1], p[2]) and 1 or 0)
		end
	end
	local pairsI = { { -1, 1 }, { 1, -1 }, { 2, 2 }, { 0, -1 } }
	for _, name in ipairs(names) do
		for _, p in ipairs(pairsI) do
			check(name, T.INT, vnum(p[1]), vnum(p[2]),
				truthInt(name, p[1], p[2]) and 1 or 0)
		end
	end
end)

mcReady("DIV, TRUNC, NEG/ABS of zero and MIN/MAX", function()
	local J = newTrace()
	local a = J:emit("SLOAD", T.NUM + IR.GUARD, 0, 0)
	local b = J:emit("SLOAD", T.NUM + IR.GUARD, 1, 0)
	local z = J:emit("SLOAD", T.NUM + IR.GUARD, 2, 0)
	guard(J, a, snap(J, 0))
	guard(J, b, snap(J, 1))
	guard(J, z, snap(J, 2))
	local div = fold(J, "DIV", T.NUM, a, b)
	local tr = fold(J, "FPMATH", T.NUM, a, IR.FPM.TRUNC)
	local mn = fold(J, "MIN", T.NUM, a, b)
	local mx = fold(J, "MAX", T.NUM, a, b)
	local nz = fold(J, "NEG", T.NUM, z)
	local az = fold(J, "ABS", T.NUM, nz)
	local g = J:emit("EQ", T.INT + IR.GUARD, J:kint(0), J:kint(1))
	local sn = snap(J, 9, { { 0, div }, { 1, tr }, { 2, mn }, { 3, mx },
		{ 4, nz }, { 5, az } })
	guard(J, g, sn)
	local r = execute(assemble(J), { vnum(-2.7), vnum(2), vnum(0) })
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(-2.7 / 2))
	test.equal(r.snap[1], vnum(-2))
	test.equal(r.snap[2], vnum(-2.7))
	test.equal(r.snap[3], vnum(2))
	test.equal(r.snap[4], "0x8000000000000000")
	test.equal(r.snap[5], "0x0000000000000000")
end)

-- Find the rel32 jmp back to the loop label; scan the bytes between the label
-- and that jmp for an [rsp]-relative memory operand (a spill access).
local function loopJump(code, loop)
	for i = 1, #code - 4 do
		if code:byte(i) == 0xE9 then
			local a, b, c, d = code:byte(i + 1, i + 4)
			local rel = a + b * 256 + c * 65536 + d * 16777216
			if rel >= 2147483648 then rel = rel - 4294967296 end
			if (i - 1) + 5 + rel == loop then return i - 1 end
		end
	end
end

local function rspAccess(code, from, to)
	for i = from + 1, to do
		local m = code:byte(i)
		if m and m % 8 == 4 and math.floor(m / 64) ~= 3 then
			if code:byte(i + 1) == 0x24 then
				local prev, prev2 = code:byte(i - 1), code:byte(i - 2)
				if prev == 0x8B or prev == 0x89 or prev == 0x8D
					or ((prev == 0x10 or prev == 0x11) and prev2 == 0x0F) then
					return true
				end
			end
		end
	end
	return false
end

mcReady("ten loop-carried values stay in registers with no spills", function()
	local J = newTrace()
	local numIn, intIn = {}, {}
	for i = 0, 5 do
		local r = J:emit("SLOAD", T.NUM + IR.GUARD, i, 0)
		guard(J, r, snap(J, i))
		numIn[i] = r
	end
	for i = 0, 3 do
		local r = J:emit("SLOAD", T.INT + IR.GUARD, 6 + i, 0)
		guard(J, r, snap(J, 10 + i))
		intIn[i] = r
	end
	J:emit("LOOP")
	local numPhi, intPhi = {}, {}
	for i = 0, 5 do numPhi[i] = J:emit("PHI", T.NUM, numIn[i], 0) end
	for i = 0, 3 do intPhi[i] = J:emit("PHI", T.INT, intIn[i], 0) end
	local numNew, intNew = {}, {}
	for i = 0, 5 do
		numNew[i] = fold(J, "ADD", T.NUM, numPhi[i], J:knum(2))
		J.b[numPhi[i]] = numNew[i]
	end
	for i = 0, 2 do
		intNew[i] = fold(J, "ADD", T.INT, intPhi[i], J:kint(3))
		J.b[intPhi[i]] = intNew[i]
	end
	local cnt = fold(J, "ADD", T.INT, intPhi[3], J:kint(1))
	J.b[intPhi[3]] = cnt
	local g = J:emit("LT", T.INT + IR.GUARD, cnt, J:kint(4))
	local entries = {}
	for i = 0, 5 do entries[#entries + 1] = { i, numNew[i] } end
	for i = 0, 2 do entries[#entries + 1] = { 6 + i, intNew[i] } end
	entries[#entries + 1] = { 9, cnt }
	local sn = snap(J, 100, entries)
	guard(J, g, sn)
	local out = assemble(J)
	test.truthy(out.loop, "loop offset")
	test.equal(out.slotops, 0, "no spill access anywhere in the trace")
	test.equal(out.evictions, 0)
	local stop = loopJump(out.code, out.loop)
	test.truthy(stop, "back edge found")
	test.falsy(rspAccess(out.code, out.loop, stop), "no [rsp] access in the loop")
	local r = execute(out, {
		vnum(1), vnum(2), vnum(3), vnum(4), vnum(5), vnum(6),
		vnum(10), vnum(20), vnum(30), vnum(0),
	})
	test.equal(r.exit, sn - 1)
	for i = 0, 5 do test.equal(r.snap[i], vnum(i + 1 + 8)) end
	test.equal(r.snap[6], vnum(22))
	test.equal(r.snap[7], vnum(32))
	test.equal(r.snap[8], vnum(42))
	test.equal(r.snap[9], vnum(4))
end)

mcReady("the farthest-next-use value is evicted and restored", function()
	local J = newTrace()
	local refs = {}
	for i = 0, 13 do
		local r = J:emit("SLOAD", T.NUM + IR.GUARD, i, 0)
		guard(J, r, snap(J, i))
		refs[i] = r
	end
	local tab = J:kgc(LAYOUT.fake_tab, T.TAB)
	local arr = J:emit("FLOAD", T.PTR, tab, asm.FIELD.ARR)
	local addr = fold(J, "AREF", T.PTR, arr, J:kint(0))
	local t = fold(J, "DIV", T.NUM, refs[0], refs[1])
	local t2 = fold(J, "ADD", T.NUM, t, J:knum(1))
	J:emit("ASTORE", T.NIL, addr, t2)
	local g = J:emit("EQ", T.INT + IR.GUARD, refs[0], J:knum(0))
	local entries = {}
	for i = 0, 13 do entries[#entries + 1] = { i, refs[i] } end
	local sn = snap(J, 20, entries)
	guard(J, g, sn)
	local out = assemble(J)
	test.truthy(out.evictions > 0, "eviction happened")
	test.truthy(out.slotops > 0, "restores emitted")
	local input = {}
	for i = 0, 13 do input[i + 1] = vnum(i + 1) end
	local r = execute(out, input)
	test.equal(r.exit, sn - 1)
	for i = 0, 13 do test.equal(r.snap[i], vnum(i + 1)) end
	test.equal(r.arr[0], vnum(1.5))
end)

mcReady("CARG chains pass six integers and eight floats", function()
	local J = newTrace()
	local tr = 0
	for i = 1, 6 do tr = J:emit("CARG", T.NIL, tr, J:kint(i)) end
	for i = 0, 7 do tr = J:emit("CARG", T.NIL, tr, J:knum(i + 0.5)) end
	local call = J:emit("CALLN", T.NUM, tr, 0)
	J.helper = { [call] = "mixed" }
	local g = J:emit("LT", T.INT + IR.GUARD, call, J:knum(0))
	local sn = snap(J, 0, { { 0, call } })
	guard(J, g, sn)
	local r = execute(assemble(J), {})
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(21 + 32))
end)

mcReady("CALLL and CALLS run helpers for their side effects", function()
	local J = newTrace()
	local tr1 = J:emit("CARG", T.NIL, 0, J:kint(3))
	local c1 = J:emit("CALLL", T.NIL, tr1, 0)
	local tr2 = J:emit("CARG", T.NIL, 0, J:kint(4))
	local c2 = J:emit("CALLS", T.NIL, tr2, 0)
	J.helper = { [c1] = "bump", [c2] = "bump" }
	local r = execute(assemble(J), {})
	test.equal(r.bumps, 7)
end)

mcReady("TNEW, TDUP and SNEW call their constructors", function()
	local J = newTrace()
	local tab = J:emit("TNEW", T.TAB, 3, 4)
	local asize = J:emit("FLOAD", T.INT, tab, asm.FIELD.ASIZE)
	local hmask = J:emit("FLOAD", T.INT, tab, asm.FIELD.HMASK)
	local dup = J:emit("TDUP", T.TAB, J:kgc(LAYOUT.fake_tab, T.TAB), 0)
	local dasize = J:emit("FLOAD", T.INT, dup, asm.FIELD.ASIZE)
	local str = J:emit("SNEW", T.STR, J:kptr(LAYOUT.fake_arr), J:kint(5))
	local slen = J:emit("FLOAD", T.INT, str, asm.FIELD.LEN)
	local g = J:emit("EQ", T.INT + IR.GUARD, J:kint(0), J:kint(1))
	local sn = snap(J, 0, { { 0, asize }, { 1, hmask }, { 2, dasize },
		{ 3, slen } })
	guard(J, g, sn)
	local r = execute(assemble(J), {})
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(3))
	test.equal(r.snap[1], vnum(15))
	test.equal(r.snap[2], vnum(8))
	test.equal(r.snap[3], vnum(5))
end)

mcReady("TBAR calls the barrier only for an old table", function()
	local function run(addr)
		local J = newTrace()
		J:emit("TBAR", T.NIL, J:kgc(addr, T.TAB), 0)
		return execute(assemble(J), {})
	end
	local old = run(LAYOUT.fake_tab_old)
	test.equal(old.barriers, 1)
	local young = run(LAYOUT.fake_tab)
	test.equal(young.barriers, 0)
end)

mcReady("CALLN loads register and slot arguments into the ABI", function()
	local J = newTrace()
	local args = {}
	for i = 0, 5 do
		local r = J:emit("SLOAD", T.INT + IR.GUARD, i, 0)
		guard(J, r, snap(J, i))
		args[#args + 1] = r
	end
	for i = 0, 7 do
		local r = J:emit("SLOAD", T.NUM + IR.GUARD, 6 + i, 0)
		guard(J, r, snap(J, 10 + i))
		args[#args + 1] = r
	end
	local tr = 0
	for _, r in ipairs(args) do tr = J:emit("CARG", T.NIL, tr, r) end
	local call = J:emit("CALLN", T.NUM, tr, 0)
	J.helper = { [call] = "mixed" }
	local g = J:emit("LT", T.INT + IR.GUARD, call, J:knum(0))
	local sn = snap(J, 50, { { 0, call } })
	guard(J, g, sn)
	local input = {}
	for i = 1, 6 do input[#input + 1] = vnum(i) end
	for i = 0, 7 do input[#input + 1] = vnum(i + 0.5) end
	local r = execute(assemble(J), input)
	test.equal(r.exit, sn - 1)
	test.equal(r.snap[0], vnum(53))
end)

mcReady("more loop-carried numbers than registers spill correctly", function()
	local J = newTrace()
	J:emit("LOOP")
	local ps = {}
	for i = 0, 15 do ps[i] = J:emit("PHI", T.NUM, J:knum(i), 0) end
	local cnt = J:emit("PHI", T.INT, J:kint(0), 0)
	local news = {}
	for i = 0, 15 do
		news[i] = fold(J, "ADD", T.NUM, ps[i], J:knum(1))
		J.b[ps[i]] = news[i]
	end
	local ncnt = fold(J, "ADD", T.INT, cnt, J:kint(1))
	J.b[cnt] = ncnt
	local g = J:emit("LT", T.INT + IR.GUARD, ncnt, J:kint(3))
	local entries = {}
	for i = 0, 15 do entries[#entries + 1] = { i, news[i] } end
	entries[#entries + 1] = { 16, ncnt }
	local sn = snap(J, 0, entries)
	guard(J, g, sn)
	local out = assemble(J)
	test.truthy(out.slotops > 0, "pressure spills")
	local r = execute(out, {})
	test.equal(r.exit, sn - 1)
	for i = 0, 15 do test.equal(r.snap[i], vnum(i + 3)) end
	test.equal(r.snap[16], vnum(3))
end)
