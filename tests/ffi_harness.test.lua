-- The differential harness and the native ABI fixture.
--
-- Most cases here test the harness itself with injected runners, so the
-- pass/fail/known/skip state machine is exercised even when LuaJIT is absent.
-- The one real differential case is skipped cleanly on a machine without
-- `luajit`.
--
-- The fixture cases load tests/ffi/native/libffi_fixture.so when it has been
-- built (`just ffi-fixture`, which `just ffi-validate` runs first) and skip
-- with an explanatory name otherwise.  They are regression smoke tests for the
-- paths that already exist; features from later FFI phases (stack arguments,
-- callbacks, by-value aggregates) are not encoded as failures here.

local test = require("lde-test")

local function loadHarness()
	local candidates = {
		"tests/ffi/diff_harness.lua",
		"./tests/ffi/diff_harness.lua",
	}
	local lastError
	for _, path in ipairs(candidates) do
		local chunk, err = loadfile(path)
		if chunk then return chunk() end
		lastError = err
	end
	error("cannot load tests/ffi/diff_harness.lua: " .. tostring(lastError))
end

local harness = loadHarness()

-- ---------------------------------------------------------------- helpers

local function repoDir()
	local pwd = os.getenv("PWD")
	if pwd and pwd:sub(1, 1) == "/" then return pwd end
	local pipe = io.popen("pwd")
	if pipe then
		local out = pipe:read("*a") or ""
		pipe:close()
		out = out:gsub("%s+$", "")
		if out ~= "" then return out end
	end
	return "."
end

local ROOT = repoDir()

-- lde-test sets LJ_VM to the VM binary but may run the test file from a
-- different cwd; derive the repository root from that path as well.
local VM_ROOT = (os.getenv("LJ_VM") or ""):match("^(.*)/vm/target/[^/]+$")

local function findFixture()
	-- Build the list by appending: ipairs stops at the first nil, and the env
	-- override is normally unset.
	local candidates = {}
	local function add(path)
		if path then candidates[#candidates + 1] = path end
	end
	add(os.getenv("LJ_FFI_FIXTURE"))
	for _, dir in ipairs({ "tests/ffi/native", ROOT .. "/tests/ffi/native",
	                       VM_ROOT and (VM_ROOT .. "/tests/ffi/native") or nil }) do
		add(dir .. "/libffi_fixture.so")
		add(dir .. "/libffi_fixture.dylib")
		add(dir .. "/ffi_fixture.so")
		add(dir .. "/ffi_fixture.dll")
	end
	for _, path in ipairs(candidates) do
		local f = io.open(path, "rb")
		if f then
			f:close()
			return path
		end
	end
	return nil
end

local FIXTURE = findFixture()
local fixtureTests = test.skipIf(not FIXTURE)

--- A runner that always reports the same successful stdout.
local function fakeRunner(output)
	return function()
		return {
			ok = true,
			code = 0,
			category = "ok",
			stdout = output,
			stderr = "",
		}
	end
end

--- Runs a fixture chunk on the lj VM and returns stdout without the final
--- newline, failing the test with the guest's stderr on a nonzero exit.
local function ljOut(source, jit)
	local result = harness.runLj(source, {
		jit = jit,
		env = { LJ_FFI_FIXTURE = FIXTURE },
		name = "<fixture>",
	})
	if not result.ok then
		error("lj VM failed (" .. tostring(result.code) .. "): "
			.. tostring(result.stderr), 2)
	end
	return (result.stdout:gsub("\n$", ""))
end

-- ---------------------------------------------------------------- harness

test.it("harness: identical runs pass", function()
	local results, summary = harness.cases({
		{ name = "same", source = "print('ok')" },
	}, {
		runLj = fakeRunner("ok"),
		runLuaJit = fakeRunner("ok"),
	})
	test.equal(results[1].status, "pass")
	test.equal(summary.pass, 1)
	test.equal(summary.fail, 0)
end)

test.it("harness: different output fails with a reason", function()
	local results = harness.cases({
		{ name = "different", source = "print('ok')" },
	}, {
		runLj = fakeRunner("left"),
		runLuaJit = fakeRunner("right"),
	})
	test.equal(results[1].status, "fail")
	test.truthy(results[1].reason and results[1].reason:find("stdout differs", 1, true))
end)

test.it("harness: a known divergence is recorded as known", function()
	local results = harness.cases({
		{
			name = "known",
			source = "print('ok')",
			known_divergence = "documented reason",
		},
	}, {
		runLj = fakeRunner("left"),
		runLuaJit = fakeRunner("right"),
	})
	test.equal(results[1].status, "known")
	test.equal(results[1].reason, "documented reason")
end)

test.it("harness: a known divergence that disappears is a failure", function()
	local results = harness.cases({
		{ name = "stale", source = "print('ok')", known_divergence = true },
	}, {
		runLj = fakeRunner("same"),
		runLuaJit = fakeRunner("same"),
	})
	test.equal(results[1].status, "fail")
	test.truthy(results[1].reason:find("no longer reproduces", 1, true))
end)

test.it("harness: skipped cases do not run either side", function()
	local invoked = false
	local results = harness.cases({
		{ name = "skipped", source = "print('ok')", skip = "not implemented yet" },
	}, {
		runLj = function() invoked = true end,
		runLuaJit = function() invoked = true end,
	})
	test.equal(results[1].status, "skip")
	test.equal(results[1].reason, "not implemented yet")
	test.falsy(invoked)
end)

test.it("harness: unavailable LuaJIT skips instead of failing", function()
	local results = harness.cases({
		{ name = "unavailable", source = "print('ok')" },
	}, {
		available = false,
		runLj = fakeRunner("left"),
		runLuaJit = fakeRunner("right"),
	})
	test.equal(results[1].status, "skip")
	test.truthy(results[1].reason:find("LuaJIT", 1, true))
end)

test.it("harness: errors compare by category, not by wording", function()
	local same = harness.compare(
		{ ok = false, category = "syntax", stdout = "", stderr = "lj: unexpected symbol" },
		{ ok = false, category = "syntax", stdout = "", stderr = "luajit: syntax error" })
	test.truthy(same)
	local different = harness.compare(
		{ ok = false, category = "syntax", stdout = "", stderr = "" },
		{ ok = false, category = "type", stdout = "", stderr = "" })
	test.falsy(different)
end)

test.it("harness: pointer addresses normalize but ordinary hex does not", function()
	test.equal(harness.normalize("ptr 0x7fff12345678 here"), "ptr 0xADDR here")
	test.equal(harness.normalize("small 0x10 and 0xbeef"),
		"small 0x10 and 0xbeef")
	test.equal(harness.normalize("file /tmp/lua_abc123"), "file <TMP>")
end)

test.it("harness: error categories cover syntax, symbol and type errors", function()
	test.equal(harness.errorCategory("x:1: unexpected symbol near '+'"), "syntax")
	test.equal(harness.errorCategory("ffi: symbol 'nope' not found"), "symbol")
	test.equal(harness.errorCategory("ffi: cannot convert number to struct"), "type")
	test.equal(harness.errorCategory("some other failure"), "runtime")
end)

test.it("harness: jit/both mode runs each case twice", function()
	local results = harness.cases({
		{ name = "modes", source = "print('ok')" },
	}, {
		jit = "both",
		runLj = fakeRunner("ok"),
		runLuaJit = fakeRunner("ok"),
	})
	test.equal(#results, 2)
	test.equal(results[1].mode, "jit")
	test.equal(results[2].mode, "int")
	test.equal(results[1].status, "pass")
	test.equal(results[2].status, "pass")
end)

test.it("harness: a real chunk matches LuaJIT", function()
	local results = harness.cases({
		{
			name = "arith",
			source = [[
				print((1 + 2) * 3, 7 / 2, ("ab"):rep(3), 10 % 3)
			]],
		},
	}, { jit = "both" })
	-- LuaJIT is optional in CI; both results must be either pass or skip.
	for _, entry in ipairs(results) do
		test.truthy(entry.status == "pass" or entry.status == "skip",
			"unexpected harness status: " .. tostring(entry.status))
		if harness.available() then
			test.equal(entry.status, "pass")
		end
	end
end)

-- ---------------------------------------------------------------- fixture

fixtureTests("native fixture: scalar, struct and pointer calls (run `just ffi-fixture` to enable)", function()
	local source = [[
		local ffi = require('ffi')
		local path = assert(os.getenv('LJ_FFI_FIXTURE'))
		local B = ffi.lib(path, {
			fx_add_i32 = ffi.fn({ ffi.i32, ffi.i32 }, ffi.i32),
			fx_add_f64 = ffi.fn({ ffi.f64, ffi.f64 }, ffi.f64),
			fx_u64_echo = ffi.fn({ ffi.u64 }, ffi.u64),
			fx_add_u64 = ffi.fn({ ffi.u64, ffi.u64 }, ffi.u64),
			fx_i64_echo = ffi.fn({ ffi.i64 }, ffi.i64),
			fx_point_sum = ffi.fn({ ffi.ptr }, ffi.f64),
			fx_point_dot = ffi.fn({ ffi.ptr, ffi.ptr }, ffi.f64),
			fx_rect_area = ffi.fn({ ffi.ptr }, ffi.f64),
			fx_null_ptr = ffi.fn({}, ffi.ptr),
			fx_apply_u64 = ffi.fn({ ffi.ptr, ffi.u64, ffi.u64 }, ffi.u64),
			fx_parse_u64 = ffi.fn({ ffi.str }, ffi.u64),
		})

		local Point = ffi.struct({ { 'x', ffi.f64 }, { 'y', ffi.f64 }, { 'z', ffi.f64 } })
		local Rect = ffi.struct({ { 'w', ffi.f64 }, { 'h', ffi.f64 } })
		local p = Point({ x = 1.5, y = 2.5, z = 3 })
		local q = Point({ x = 2, y = 0, z = 1 })

		print(B.fx_add_i32(20, 22))
		print(B.fx_add_f64(1.5, 2.25))
		print(B.fx_u64_echo(42))
		print(B.fx_add_u64(40, 2))
		print(B.fx_i64_echo(-7))
		print(B.fx_point_sum(p))
		print(B.fx_point_dot(p, q))
		print(B.fx_rect_area(Rect({ w = 2.5, h = 4 })))
		print(B.fx_parse_u64('123456789'))
		print(B.fx_apply_u64(nil, 1, 2))
		print(select('#', B.fx_null_ptr()))
	]]

	local expected = table.concat({
		"42",
		"3.75",
		"42",
		"42",
		"-7",
		"7",
		"6",
		"10",
		"123456789",
		"0",
		"1",
	}, "\n")

	test.equal(ljOut(source, false), expected)
	test.equal(ljOut(source, true), expected)
end)
