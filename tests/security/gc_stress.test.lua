-- GC stress smoke: the same invariants as security/gc.test.lua, sized for a
-- build that collects before *every* allocation (-DLJ_GC_STRESS).  A 100k-node
-- graph turns into an O(n^2) mark there, so the deep cases live in
-- security/gc.test.lua and this file stays small.  It runs on both builds: on
-- the normal one it is just a fast subset, on the stress one it is the gate
-- that a collection at any allocation cannot lose a reachable value.
--
-- Run under stress with the VM rebuilt from the same sources and:
--   LJ_VM=vm/target/lj-gcstress lde test -- tests/security/gc_stress.test.lua

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

--- Runs a chunk on the lj VM.
---@param src string
---@return number? code, string stdout, string stderr
local function run(src)
	local proto = compile(parse(lex(src, "<gc-stress>"), "<gc-stress>"))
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

test.it("the command line compiles a source chunk", function()
	-- main() reads stdin as text, loads the compiler bundle and reads the
	-- resulting image.  The image's bytes are an interior pointer into a heap
	-- string; under stress the read itself allocates, so the string must be
	-- rooted or the bytes are freed mid-read ("truncated bytecode").
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = "print(1)\n" })
	if not code then error("failed to spawn " .. VM .. ": " .. tostring(stderr)) end
	test.equal(code, 0, "source chunk failed:\n" .. stderr)
	test.equal((stdout or ""):gsub("\n$", ""), "1")
end)

test.it("a deep chain is marked without recursing", function()
	test.equal(out([==[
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
		local head = chain(300)
		collectgarbage("collect")
		assert(length(head) == 300, "the chain lost nodes")
		head = nil
		local second = chain(300)
		collectgarbage("collect")
		assert(length(second) == 300, "the second chain lost nodes")
		print("ok")
	]==]), "ok")
end)

test.it("a wide table keeps every child", function()
	test.equal(out([==[
		local wide = {}
		for i = 1, 300 do wide[i] = { i } end
		collectgarbage("collect")
		for i = 1, 300 do assert(wide[i][1] == i, "bad node at " .. i) end
		print("ok")
	]==]), "ok")
end)

test.it("methods, metatables and strings survive many collections", function()
	test.equal(out([==[
		local Proto = {}
		Proto.__index = Proto
		function Proto:get(k) return self.data[k] end
		function Proto:set(k, v) self.data[k] = v end
		local objects = {}
		for i = 1, 30 do
			objects[i] = setmetatable({ data = { name = "obj-" .. i } }, Proto)
		end
		for round = 1, 20 do
			collectgarbage("collect")
			for i = 1, 30 do
				assert(objects[i]:get("name") == "obj-" .. i, "lost a method result")
			end
		end
		local key = "stress-" .. tostring(7)
		local t = { [key] = "hit" }
		collectgarbage("collect")
		assert(t["stress-7"] == "hit", "an interned key stopped matching")
		print("ok")
	]==]), "ok")
end)

test.it("closures, upvalues and varargs across a collection", function()
	test.equal(out([==[
		local function counter(start, ...)
			local n = start
			local rest = { ... }
			return function(step)
				n = n + step
				return n, rest
			end
		end
		local c = counter(10, "a", "b")
		collectgarbage("collect")
		local n, rest = c(3)
		assert(n == 13, "the upvalue lost its value")
		assert(rest[1] == "a" and rest[2] == "b", "varargs were lost")
		local ok = pcall(function() error("stress error") end)
		collectgarbage("collect")
		assert(not ok, "pcall did not report the error")
		assert(c(1) == 14, "the closure broke after an error")
		print("ok")
	]==]), "ok")
end)

test.it("a cdata reachable only through a closed upvalue is not finalized", function()
	-- A queued finalizer cannot be disarmed, so a live object that marking
	-- missed would still print BAD after ffi.gc(cd, nil).
	test.equal(out([==[
		local ffi = require('ffi')
		local function mk(cdata)
			local p = ffi.gc(cdata, function() print('BAD') end)
			return function() return p end
		end
		local ptr = mk(ffi.cast(ffi.ptr(ffi.i32), 777))
		local big = mk(ffi.arraytype(ffi.u8, 512)())
		collectgarbage('collect')
		collectgarbage('collect')
		ffi.gc(ptr(), nil)
		ffi.gc(big(), nil)
		print(type(ptr()), type(big()))
	]==]), "cdata\tcdata")
end)
