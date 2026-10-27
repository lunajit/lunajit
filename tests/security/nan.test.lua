-- P0-1: a NaN payload must never forge a Value.
--
-- Numbers are NaN-boxed: a quiet NaN whose mantissa top bits equal QNAN is a
-- tag, and the same pattern with SIGN set is a 48-bit object pointer that
-- type() dereferences.  strtod accepts nan(payload), so before canonicalisation
--   local n = tonumber("-nan(0x4000000000000)")
--   print(type(n))
-- was a SIGSEGV (exit 139), and the payload could be aimed at any address.
--
-- Every double that enters the Value domain is now canonicalised to
-- NUM_CANON_NAN (vm/value.h): string coercion, cdata loads and casts, foreign
-- returns (interpreter and inlined JIT), and the JIT's cdata element loads.  A
-- NaN is an ordinary Lua number everywhere -- type "number", unordered under
-- every comparison, "nan" when formatted -- in both engines, and no input here
-- can crash the VM.  The formatting path also avoids the undefined double->
-- int64 cast that NaN and infinity used to reach.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- Runs a chunk in a child VM.  A signal shows up as a non-zero exit code, so
--- every case starts by asserting `code == 0`: that is the "no crash" check.
---@param src string
---@param env? table<string, string>
---@return integer code
---@return string stdout minus the trailing newline
---@return string stderr
local function run(src, env)
	local e = {}
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec(VM, { "-" }, {
		stdin = bytecode(src),
		env = e,
	})
	return code, ((stdout or ""):gsub("\n$", "")), stderr or ""
end

--- Runs the chunk interpreted (LJ_NOJIT pins the interpreter) and hot
--- (LJ_JIT_HOT lowers the threshold so the loops compile), and checks both
--- against the same expected text.  Returns the JIT run's stderr, whose profile
--- section proves whether machine code ran.
---@param src string
---@param want string
---@return string  JIT stderr
local function both(src, want)
	local code, out, err = run(src, { LJ_NOJIT = "1" })
	test.equal(code, 0, "interpreter crashed:\n" .. err)
	test.equal(out, want, "interpreter output; stderr:\n" .. err)
	code, out, err = run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
	test.equal(code, 0, "JIT crashed:\n" .. err)
	test.equal(out, want, "JIT output; stderr:\n" .. err)
	return err
end

--- Whether this VM actually compiles hot loops.  An interpreter-only build
--- (LJ_HAS_JIT 0: `just build-nojit`, the stage-0 targets) reports no jit
--- section, so the P0 tests still run there; only the "machine code really
--- ran" check is skipped.  The full suite is JIT-shaped, but a security
--- regression should be checkable on both binaries.
local hasJit = (function()
	local code, _, err = run([[
		local function spin(n)
			local s = 0
			for i = 1, n do s = s + i end
			return s
		end
		print(spin(100), spin(100))
	]], { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
	return code == 0 and (err:match("regions compiled: [1-9]") ~= nil
		or err:match("machine%-code calls: [1-9]") ~= nil)
end)()

--- The profile report names compiled work once the JIT ran any.
---@param stderr string
local function assertMachineCode(stderr)
	if not hasJit then return end
	test.truthy(
		stderr:match("machine%-code calls: [1-9]")
			or stderr:match("regions compiled: [1-9]"),
		"the JIT did not compile or run any machine code; stderr:\n" .. stderr)
end

-- ============================================================================
-- The repro: one strtod payload, three ways out
-- ============================================================================

test.it("a negative payload NaN from tonumber is an ordinary number", function()
	both([[
		local n = tonumber("-nan(0x4000000000000)")
		print(type(n), tostring(n), n == n, n ~= n)
		print(type(n + 1), type(n * 2), type(-n), type(0 + n))
	]], "number\tnan\tfalse\ttrue\nnumber\tnumber\tnumber\tnumber")
end)

test.it("every NaN spelling strtod accepts is canonical", function()
	both([[
		local cases = {
			"nan", "-nan",
			"nan(0)", "nan(1)",
			"nan(0x4000000000000)", "-nan(0x4000000000000)",
			"nan(0x7ffffffffffff)", "-nan(0x7ffffffffffff)",
			"NAN(0x1)", "-NaN(0x2)",
		}
		local bad = 0
		for i = 1, #cases do
			local n = tonumber(cases[i])
			if n == nil or type(n) ~= "number" or n == n or tostring(n) ~= "nan" then
				bad = bad + 1
			end
			local a, b, c = n + 0, n * 2, -n
			if type(a) ~= "number" or a == a then bad = bad + 10 end
			if type(b) ~= "number" or b == b then bad = bad + 100 end
			if type(c) ~= "number" or c == c then bad = bad + 1000 end
		end
		print(bad)
	]], "0")
end)

test.it("a NaN table key is a clean error, not a dereference", function()
	both([[
		local ok, err = pcall(function()
			local t = {}
			t[tonumber("-nan(0x4000000000000)")] = 1
		end)
		print(ok, type(err), tostring(err):find("NaN", 1, true) ~= nil)
	]], "false\tstring\ttrue")
end)

-- ============================================================================
-- Formatting: NaN and infinities never reach an int64 cast
-- ============================================================================

test.it("NaN, infinities and signed zero format without UB", function()
	both([[
		local z = 0/0
		local s = tostring(z)
		print(type(z), z ~= z, s == "nan" or s == "-nan")
		print(tostring(1/0), tostring(-1/0), tostring(0.0), tostring(-0.0))
		print(tostring(z) == s, tostring(z + 1):match("nan") ~= nil)
	]], "number\ttrue\ttrue\ninf\t-inf\t0\t-0\ntrue\ttrue")
end)

-- ============================================================================
-- Arithmetic under the JIT
-- ============================================================================

test.it("a payload NaN survives compiled arithmetic as a number", function()
	local err = both([[
		local n = tonumber("-nan(0x4000000000000)")
		local function add1(x) return x + 1 end
		local function twice(x) return x * 2 end
		local r, s
		for i = 1, 2000 do
			r = add1(n)
			s = twice(n)
		end
		print(type(r), r ~= r, type(s), s ~= s, tostring(r), tostring(s))
	]], "number\ttrue\tnumber\ttrue\tnan\tnan")
	assertMachineCode(err)
end)

-- ============================================================================
-- FFI: construction, casts, struct fields and raw memory loads
-- ============================================================================

test.it("ffi construction and struct fields canonicalise NaN", function()
	both([[
		local ffi = require("ffi")
		local n = tonumber("-nan(0x4000000000000)")
		local d, f = ffi.f64(n), ffi.f32(n)
		local back = tonumber(d)
		print(type(d), type(f), type(back), back ~= back, tostring(back))
		local S = ffi.struct({ { "d", ffi.f64 }, { "x", ffi.f32 } })
		local s = S({ d = n, x = n })
		print(type(s.d), s.d ~= s.d, type(s.x), s.x ~= s.x, tostring(s.d))
	]], "cdata\tcdata\tnumber\ttrue\tnan\n"
		.. "number\ttrue\tnumber\ttrue\tnan")
end)

test.it("raw f64 and f32 loads replace object-tag bit patterns", function()
	local err = both([[
		local ffi = require("ffi")
		-- 0xFFFC000000000000: negative quiet NaN with the object-tag prefix and
		-- a null payload, so the forged pointer itself is NULL.
		local raw64 = string.char(0, 0, 0, 0, 0, 0, 0xFC, 0xFF)
		-- 0xFFE00000: an f32 NaN that widens to 0xFFFC000000000000.
		local raw32 = string.char(0, 0, 0xE0, 0xFF)
		local p64 = ffi.cast(ffi.ptr(ffi.f64), raw64)
		local p32 = ffi.cast(ffi.ptr(ffi.f32), raw32)
		local function readall()
			local a, b
			for i = 1, 200 do
				a = p64[0]
				b = p32[0]
			end
			return a, b
		end
		local a, b
		for k = 1, 10 do a, b = readall() end
		print(type(a), a ~= a, tostring(a), type(b), b ~= b, tostring(b))
	]], "number\ttrue\tnan\tnumber\ttrue\tnan")
	assertMachineCode(err)
end)

test.it("a NaN pointer index is a clean error, not a wild address", function()
	local err = both([[
		local ffi = require("ffi")
		local p = ffi.cast(ffi.ptr(ffi.u8), string.char(1, 2, 3))
		local q = ffi.cast(ffi.ptr(ffi.f64), string.char(0, 0, 0, 0, 0, 0, 0xF8, 0x3F))
		local function getnan(t) return t[0/0] end
		local ok1, e1 = pcall(getnan, p)
		local ok2, e2 = pcall(getnan, q)
		local ok3, e3 = pcall(function() p[1/0] = 9 end)
		local caught = 0
		for i = 1, 200 do
			if not pcall(getnan, p) then caught = caught + 1 end
		end
		print(ok1, type(e1), ok2, type(e2), ok3, type(e3), caught == 200)
	]], "false\tstring\tfalse\tstring\tfalse\tstring\ttrue")
	assertMachineCode(err)
end)

test.it("foreign f64 and f32 NaN returns are canonical in both engines", function()
	local err = both([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", {
			strtod = ffi.fn({ ffi.str, ffi.ptr }, ffi.f64),
			strtof = ffi.fn({ ffi.str, ffi.ptr }, ffi.f32),
		})
		local function spin(n)
			local a, b
			for i = 1, n do
				a = libc.strtod("-nan(0x4000000000000)", nil)
				b = libc.strtof("-nan(0x600000)", nil)
			end
			return a, b
		end
		local a, b
		for k = 1, 4 do a, b = spin(500) end
		print(type(a), a ~= a, tostring(a), type(b), b ~= b, tostring(b))
	]], "number\ttrue\tnan\tnumber\ttrue\tnan")
	assertMachineCode(err)
end)
