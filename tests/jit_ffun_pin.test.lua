-- Lifetime roots for the JIT's foreign calls (FIXES F4).
--
-- A compiled CALL through a bound foreign function bakes the FFun's address
-- and boxed Value into machine code, and the collector traces neither, so the
-- object must be rooted for as long as the code exists.  Globals are pinned by
-- bakedFns; an upvalue-resolved callee has no Lua value to key, so the VM pins
-- its address instead (jit._pinAt, vm/jit_natives.c).  The first test drops the
-- binding, forces collections, and recycles the FFun's size class: without the
-- pin the compiled slow path calls whatever object reused the block.
--
-- The second test is the region2 half of the same fix: gcMarkObj used to mark
-- proto->jit and proto->region but not proto->region2, so a second compiled
-- loop could lose its Jit cdata on a collection.  It compiles both regions,
-- churns the heap (including the Jit cdata's size class) and runs the loops
-- again.  Both tests run on the lj VM because they observe VM-only state.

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
-- An upvalue-resolved FFun outlives its binding
-- ============================================================================

test.it("an upvalue-resolved foreign call survives rebinding and collections", function()
	-- `hot` resolves libc.floor through its `libc` upvalue, so calls.lua bakes
	-- the FFun's raw address and boxed Value without a Lua-value root.  After
	-- the compile the table entry is cleared, so the only reference left is the
	-- pin.  The flush collection runs while the FFun is still reachable, so the
	-- next collection has almost no class-1 garbage except the FFun itself; the
	-- 17+-byte strings then allocate in exactly its size class (sizeof(Str) is
	-- 48, like an FFun with one argument) and recycle the block if it is dead.
	-- The slow path (a non-number argument) is what calls the baked callee.
	local code, stdout, stderr = run([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", { floor = ffi.fn({ ffi.f64 }, ffi.f64) })
		local function hot(x) return libc.floor(x) end
		for i = 1, 100 do hot(i + 0.5) end
		assert(jit.iscompiled(hot), "the hot foreign call must compile")
		for i = 1, 100000 do local t = {} end   -- flush the compiler's garbage
		libc.floor = nil
		libc = nil                              -- and drop the upvalue itself
		local keep = {}
		local pad = "xxxxxxxxxxxxxxxx"           -- class-1 strings, not class 2
		for i = 1, 40000 do
			local t = {}
			local n = tostring(i)
			keep[2 * i - 1] = n
			keep[2 * i] = n .. pad
		end
		print(hot(2.5))
		local ok, err = pcall(hot, "x")
		print(ok, err)
	]], { LJ_JIT_HOT = "8" })
	test.equal(code, 0, stderr)
	-- Before the fix the slow path called the recycled object and said
	-- "attempt to call a non-function value" (or crashed); the pinned FFun
	-- converts the argument like the interpreter does.
	test.equal(trim(stdout), "2\nfalse\tffi: a number argument expected")
end)

test.it("the pin native rejects missing and foreign addresses", function()
	-- The address comes from reflection, but a bad one must fail the pin, not
	-- crash the VM: the heap-list check only compares pointers.
	local code, stdout, stderr = run([[
		local ffi = require("ffi")
		jit.iscompiled(function() end)   -- load the bundle
		local reflect = package.loaded["lj.jit.reflect"]
		assert(type(reflect.pinAt) == "function", "the VM must publish the pin")
		print(reflect.pinAt(nil), reflect.pinAt(123),
			reflect.pinAt(ffi.cast(ffi.ptr, 16)))
	]])
	test.equal(code, 0, stderr)
	test.equal(trim(stdout), "false\tfalse\tfalse")
end)

-- ============================================================================
-- Two compiled regions survive collections
-- ============================================================================

test.it("a second compiled region survives collections", function()
	-- Two loops fill region@88 and region2@104; the churn collects and then
	-- allocates 5-double structs, whose cdata is the same size class as a Jit
	-- cdata (72 bytes).  A region2 that lost its only root would be recycled by
	-- one of them and the second loop would run a zeroed Jit struct.  The
	-- proto-slot mark is what makes the slot self-sufficient: exec.compiledFns
	-- happens to root compiled cdata today, but a host that drops the bundle
	-- after a chunk returns must not depend on that.  The sum and iscompiled
	-- check that both regions still run.
	local code, stdout, stderr = run([[
		local ffi = require("ffi")
		local function f()
			local a, b = 0, 0
			for i = 1, 300 do a = a + i end
			for i = 1, 300 do b = b + i end
			return a + b
		end
		local first = f()
		local proto = ffi.cast(ffi.ptr(ffi.u8),
			ffi.cast(ffi.ptr(ffi.u64), ffi.addr(f) + 16)[0])
		assert(proto[88 + 7] == 0xFF and proto[104 + 7] == 0xFF,
			"both loop slots must hold compiled code")
		local Five = ffi.struct({
			{ "a", ffi.f64 }, { "b", ffi.f64 }, { "c", ffi.f64 },
			{ "d", ffi.f64 }, { "e", ffi.f64 },
		})
		for i = 1, 100000 do local t = {} end
		for i = 1, 5000 do local x = Five() end
		print(first, f(), jit.iscompiled(f))
	]], { LJ_JIT_HOT = "56" })
	test.equal(code, 0, stderr)
	test.equal(trim(stdout), "90300\t90300\ttrue")
end)
