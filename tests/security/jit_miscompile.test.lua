-- Compiled-code guard failure must not replay the effects of a completed call.
--
-- A whole-function compile runs its first `N` calls in the interpreter and
-- then enters machine code.  When a guard inside that machine code fails, the
-- generated code returns JIT_BAIL and the VM runs the interpreted closure
-- (`vm/jitcall.c:callJit`, `vm/call.c`).  That fallback restarts the function
-- from its first op, so every effect the machine code already performed is
-- performed a second time.
--
-- This is reachable from valid source with no JIT-specific API:
--
--   local fresh = libc.realloc(state.pointer, grown)
--   state.pointer = fresh                 -- skipped by the guard?
--   if fresh == nil then error("oom") end -- EQK on a cdata bails
--
-- The cdata comparison in `src/jit/emit/ops_control.lua` (emitEqK) takes the
-- `bailIf("je")` path, so the CALL to realloc has already run when the bail
-- restarts the function in the interpreter.  The second realloc gets the
-- pointer the first one freed: `double free or corruption`.  The same shape
-- makes any post-call store observable twice (`state.n = state.n + 1`
-- between the CALL and a guard), and any later failing guard does it too, not
-- just `== nil`.
--
-- The interpreter runs this bytecode correctly, so the compiler output is
-- valid; the fix belongs in the JIT's guard protocol (a bail must resume at
-- the guard's op, or the compile must refuse to bail after a side effect).
-- An inline foreign call also drops its callee-fetch chain; a bail before the
-- call must leave the baked FFun in the register the resumed CALL reads, so
-- the machine frame and the interpreted frame are identical (the putRange
-- case below).  Finally, a compiled callee must truncate a fixed return to the
-- caller's wanted count just as run() does: an extra result writes past the
-- caller's result slot and clobbers an earlier register (the gsub/CONCAT
-- case).  These cases pin interpreter equivalence, so they fail on the
-- bug and pass once bails are side-effect-safe.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string  ljbc image
local function bytecode(src)
	local proto = compile(parse(lex(src, "<jit_miscompile>"), "<jit_miscompile>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

--- Runs a chunk on the VM.  The deadline turns a corrupt-heap abort or a
--- replay loop into a test failure instead of a suite hang.
---@param src string
---@param env table<string, string>
---@return number code
---@return string stdout
---@return string stderr
local function run(src, env)
	local code, stdout, stderr = process.exec("timeout", { "5", VM, "-" },
		{ stdin = bytecode(src), env = env })
	return code, ((stdout or ""):gsub("\n$", "")), stderr or ""
end

-- Machine code is x86-64 only, and the no-JIT build keeps the same `jit`
-- table with `iscompiled` returning false.  Probe the VM rather than the host
-- so LJ_VM may name a cross or interpreter-only binary.
local jitAvailable = (function()
	local code, stdout = run([[
		local function f(x) return x + 1 end
		for i = 1, 3 do f(i) end
		print(jit.iscompiled(f))
	]], { LJ_JIT_HOT = "1" })
	return code == 0 and stdout == "true"
end)()

local it = test.skipIf(not jitAvailable)

--- Runs the same chunk interpreted and compiled.  The compiled run must
--- finish cleanly (no signal, no timeout), must have executed machine code
--- (the profile report proves the JIT did not silently stay interpreted), and
--- must print exactly what the interpreter printed.
---@param src string
---@param want? string  expected interpreter stdout, when it is worth pinning
local function both(src, want)
	local icode, iout, ierr = run(src, { LJ_NOJIT = "1" })
	test.truthy(icode ~= nil, "interpreter run died from a signal: " .. ierr)
	test.equal(icode, 0, "interpreter run failed (exit " .. tostring(icode) .. "): " .. ierr)
	test.truthy(iout ~= "", "the chunk printed nothing")
	if want then test.equal(iout, want) end

	local jcode, jout, jerr = run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
	test.truthy(jcode ~= nil, "compiled run died from a signal: " .. jerr)
	test.equal(jcode, 0, "compiled run failed (exit " .. tostring(jcode) .. "): " .. jerr)
	test.truthy(
		jerr:match("machine%-code calls: [1-9]") or jerr:match("regions compiled: [1-9]"),
		"the JIT did not run machine code; stderr:\n" .. jerr)
	test.equal(jout, iout, "compiled output differs from the interpreter")
end

-- ============================================================================
-- The reported shape: realloc growth under a `fresh == nil` guard
-- ============================================================================

it("realloc growth keeps the pointer the call returned", function()
	-- A doubling reserve, the growth path of the hardened string buffer.
	-- Once compiled, the EQK on the fresh ffi pointer bails after executing
	-- realloc; the bail replays the function and the second realloc receives
	-- the block the first one freed.
	both([[
		local ffi = require("ffi")
		local libc = ffi.lib("c", {
			malloc  = ffi.fn({ ffi.u64 }, ffi.ptr),
			realloc = ffi.fn({ ffi.ptr, ffi.u64 }, ffi.ptr),
			free    = ffi.fn({ ffi.ptr }, ffi.void),
			memcpy  = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.ptr),
		})

		local function newState(size)
			local pointer = libc.malloc(size)
			if pointer == nil then error("out of memory") end
			return {
				pointer = pointer,
				address = tonumber(ffi.u64(pointer)),
				capacity = size,
				length = 0,
			}
		end

		local function reserve(state, count)
			if state.capacity - state.length >= count then return end
			local grown = state.capacity * 2
			while grown < state.length + count do grown = grown * 2 end
			local fresh = libc.realloc(state.pointer, grown)
			if fresh == nil then error("out of memory") end
			state.pointer = fresh
			state.address = tonumber(ffi.u64(fresh))
			state.capacity = grown
		end

		local function put(state, text)
			local count = #text
			reserve(state, count)
			libc.memcpy(state.address + state.length, text, count)
			state.length = state.length + count
		end

		local state = newState(1)
		for i = 1, 10 do put(state, "yyyy") end
		print(state.length, state.capacity)
	]], "40\t64")
end)

it("a store between a completed call and the nil guard happens once", function()
	-- Minimal shape: the only call is `ffi.cast`, the side effect is a plain
	-- table store, and the guard is the cdata `== nil` that makes emitEqK
	-- bail.  Interpreter 10; the buggy whole-function compile replays the
	-- call and the store for each compiled invocation.
	both([[
		local ffi = require("ffi")
		local state = { n = 0 }
		local function once(state)
			local pointer = ffi.cast(ffi.ptr, 4096)
			state.n = state.n + 1
			if pointer == nil then return -1 end
			return state.n
		end
		for i = 1, 10 do once(state) end
		print(state.n)
	]], "10")
end)

it("an inlined foreign call survives a bail before the call", function()
	-- `appendRange` fetches `libc.memcpy` through an upvalue and the inline
	-- call bakes it, so the JIT drops the fetch chain.  A cdata `+` guard just
	-- before the call bails; the resumed interpreter reaches the CALL and must
	-- find the callee in its register, not a stale value.  The old resume left
	-- it stale and the interpreter read a garbage operation count ("reserve
	-- count out of bounds"); the materialized baked FFun keeps the buffer
	-- appendable.
	local src = [[
		local b = string.buffer.new(1)
		for i = 1, 100 do b:putRange("abcdef", 2, 4) end
		print(b:len(), b:tostring())
	]]
	both(src)
	local _, iout = run(src, { LJ_NOJIT = "1" })
	test.truthy(iout:sub(1, 4) == "300\t", "buffer growth must append 300 bytes")
	test.equal(#iout, 304)
end)

it("a call returning more values than wanted does not clobber the caller", function()
	-- `gsub` returns two values; only the string is wanted as a CONCAT
	-- operand.  A compiled callee's fixed RET must truncate to the caller's
	-- want exactly as run() does.  Without the truncation the extra result
	-- overwrote the caller's earlier register (R[a-1]) and the second CONCAT
	-- produced `0"` instead of `""`.
	both([[
		local function a(v) return '"' .. v:gsub("x","y") .. '"' end
		local function b(v) return '"' .. string.gsub(v,"x","y") .. '"' end
		local n = 0
		for i = 1, 100 do
			if a("") == '""' then n = n + 1 end
			if b("") == '""' then n = n + 1 end
		end
		print(n, a(""), b(""), a("x"), b("x"))
	]], '200\t""\t""\t"y"\t"y"')
end)

it("a null pointer cdata still compares equal to nil", function()
	-- Pins the semantics a guard fix must preserve: `cdataCompare` treats a
	-- zero-address pointer as nil, while every other cdata is unequal.  A
	-- shortcut that folds "cdata == nil" to false would make the first value
	-- wrong, so this case must keep passing under the real fix.
	both([[
		local ffi = require("ffi")
		local nullp = ffi.cast(ffi.ptr, 0)
		local nonnull = ffi.cast(ffi.ptr, 4096)

		local function eqNil(value) return value == nil end

		local a, b, c, d = false, false, false, false
		for i = 1, 10 do
			a = eqNil(nullp)
			b = eqNil(nonnull)
			c = nullp == nil
			d = nonnull == nil
		end
		print(a, b, c, d, rawequal(nullp, nil))
	]], "true\tfalse\ttrue\tfalse\tfalse")
end)

it("any guard after a call replays the call, not just the nil compare", function()
	-- The bail protocol, not the EQK emitter, is the defect: a non-numeric
	-- operand to + takes the numeric guard's bail path after `ffi.cast` has
	-- run, and the interpreted fallback runs the call and the store again.
	both([[
		local ffi = require("ffi")
		local state = { n = 0 }
		local function add(state, value)
			local pointer = ffi.cast(ffi.ptr, 4096)
			state.n = state.n + 1
			return value + 1
		end
		for i = 1, 10 do pcall(add, state, {}) end
		print(state.n)
	]], "10")
end)
