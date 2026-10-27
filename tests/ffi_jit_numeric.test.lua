-- Exact 64-bit FFI values through the JIT's inline foreign-call path.
--
-- An inlined foreign call invokes the target from generated code, so an
-- F_I64/F_U64 return arrives as a raw 64-bit general-purpose register.  It
-- has to be boxed as an exact cdata of the builtin i64/u64 type: converting
-- it to a Lua number rounds away every bit above 2^53.  These cases pin the
-- value, not the instruction sequence -- the same chunk runs interpreted and
-- hot -- and the 64-bit results are compared as cdata payloads, never through
-- tonumber(), which is the one explicitly lossy conversion.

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

--- Runs a chunk and returns stdout (minus the final newline) plus stderr.
---@param src string
---@param env? table<string, string>
---@return string stdout
---@return string stderr
local function run(src, env)
	local code, stdout, stderr = process.exec(VM, { "-" }, {
		stdin = bytecode(src),
		env = env or {},
	})
	if code ~= 0 then error("vm failed: " .. (stderr or "")) end
	return ((stdout or ""):gsub("\n$", "")), stderr or ""
end

--- The interpreter alone, with the JIT disabled by the VM's own knob.
---@param src string
---@return string
local function runInterp(src)
	return (run(src, { LJ_NOJIT = "1" }))
end

--- The JIT, with a low hot threshold and the profile report that proves
--- machine code actually ran.  The LJ_NOJIT key must be absent entirely: the
--- VM treats any value, even "", as interpreter-only.
---@param src string
---@return string stdout
---@return string stderr
local function runJit(src)
	return run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
end

-- The JIT is x86-64 only in this tree.  The wasm target links no JIT, and the
-- inline FFI call path does not exist there, so skip rather than assert a
-- capability the build cannot have.  Probe the VM, not the build host: LJ_VM
-- may name a cross binary.
local vmArch = (function()
	local ok, value = pcall(function()
		return (run([[local ffi = require('ffi') print(ffi.arch)]], {}))
	end)
	if not ok or type(value) ~= "string" then return nil end
	return value
end)()
local x64It = test.skipIf(vmArch ~= "x86_64")

-- Both references have payload 0x8000000000000001: bit 63 set, low bit set.
-- A double can hold the magnitude but not the low bit, so the old cvtsi2sd
-- return path lost it.  strtoull exercises F_U64 and strtoll F_I64 (whose
-- two's-complement payload for -9223372036854775807 is the same bytes).
local INT64_SRC = [[
	local ffi = require("ffi")
	local libc = ffi.lib("c", {
		strtoull = ffi.fn({ ffi.str, ffi.ptr, ffi.i32 }, ffi.u64),
		strtoll  = ffi.fn({ ffi.str, ffi.ptr, ffi.i32 }, ffi.i64),
		memcmp   = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.i32),
	})

	-- A cdata's payload is inline at the same offset the JIT's reflector
	-- uses.  Comparing the eight payload bytes is exact: unlike cdata ==
	-- through a double coercion or tonumber(), a lost low bit cannot hide.
	local function payload(v)
		return ffi.addr(v) + 32
	end

	local function bytesAre(v, b0, b1, b2, b3, b4, b5, b6, b7)
		local p = ffi.cast(ffi.ptr(ffi.u8), payload(v))
		return p[0] == b0 and p[1] == b1 and p[2] == b2 and p[3] == b3
			and p[4] == b4 and p[5] == b5 and p[6] == b6 and p[7] == b7
	end

	local U = "9223372036854775809"        -- u64: 2^63 + 1
	local I = "-9223372036854775807"       -- i64: -2^63 + 1

	-- The interpreted/helper call is an exact reference: callForeign boxes
	-- an F_I64/F_U64 return with the raw payload.
	local wantU, wantI = libc.strtoull(U, nil, 10), libc.strtoll(I, nil, 10)

	local function spinU(n, s)
		local r
		for i = 1, n do
			r = libc.strtoull(s, nil, 10)
		end
		return r
	end

	local function spinI(n, s)
		local r
		for i = 1, n do
			r = libc.strtoll(s, nil, 10)
		end
		return r
	end

	local gotU, gotI = spinU(20000, U), spinI(20000, I)
	print(type(gotU), type(gotI), type(wantU), type(wantI),
		bytesAre(gotU, 1, 0, 0, 0, 0, 0, 0, 0x80),
		bytesAre(gotI, 1, 0, 0, 0, 0, 0, 0, 0x80),
		libc.memcmp(payload(gotU), payload(wantU), 8) == 0
			and libc.memcmp(payload(gotI), payload(wantI), 8) == 0)
]]

-- Ordinary narrow-int and double signatures must keep their number results
-- and their inline behavior; only the 64-bit kinds change representation.
local SCALAR_SRC = [[
	local ffi = require("ffi")
	local libc = ffi.lib("c", {
		toupper = ffi.fn({ ffi.i32 }, ffi.i32),
		floor   = ffi.fn({ ffi.f64 }, ffi.f64),
	})
	local function spin(n)
		local i, d = 0, 0.0
		for k = 1, n do
			i = i + libc.toupper(97)
			d = d + libc.floor(k * 1.5)
		end
		return i, d
	end
	local i, d = spin(20000)
	print(type(i), type(d), i == 1300000, d == 300010000)
]]

--- The profile report's jit section, when present, lists a `call` counter for
--- any generated-code round trip through jitRtCall.  A statically resolved
--- inline foreign call makes none, whatever the register class.
---@param stderr string
---@return string? count
local function genericCalls(stderr)
	return stderr:match("\n%s+call%s+(%d+)")
end

x64It("hot i64/u64-returning foreign calls keep all 64 bits", function()
	local stdout, stderr = runJit(INT64_SRC)
	test.equal(stdout, "cdata\tcdata\tcdata\tcdata\ttrue\ttrue\ttrue")
	test.truthy(
		stderr:match("machine%-code calls: [1-9]")
			or stderr:match("regions compiled: [1-9]"),
		"the JIT did not compile or run any machine code; stderr:\n" .. stderr)
	-- The profile's aggregate `call` counter also includes ordinary compiled
	-- Lua calls and startup; it cannot prove this specific FFI site inlined.
	-- Exactness plus the existing "every signature inlines" case cover that.
end)

x64It("the same i64/u64 calls are exact with the JIT off", function()
	test.equal(runInterp(INT64_SRC),
		"cdata\tcdata\tcdata\tcdata\ttrue\ttrue\ttrue")
end)

x64It("int32 and double calls keep working in a hot loop", function()
	local interpreted = runInterp(SCALAR_SRC)
	test.equal(interpreted, "number\tnumber\ttrue\ttrue")
	local compiled, stderr = runJit(SCALAR_SRC)
	test.equal(compiled, interpreted)
	test.truthy(
		stderr:match("machine%-code calls: [1-9]")
			or stderr:match("regions compiled: [1-9]"),
		"the JIT did not compile or run any machine code; stderr:\n" .. stderr)
end)
