-- P0-9: a metamethod that re-enters the VM must fail with a catchable
-- "stack overflow", never a C-stack signal.
--
-- __index/__newindex/__call/__concat/__eq/__lt/__le are dispatched through
-- call1()/call(), and __tostring now is too (the C primitive owns the lookup,
-- so its recursive cases pass through the same guard).  Each such level adds a
-- C frame but no interpreter frame, so the frame budget cannot bound them; the
-- call()-depth counter does.  A regression here used to exit 139 (SIGSEGV),
-- which pcall cannot catch.
--
-- Both engines are exercised.  Under the JIT the metamethod closures compile
-- (LJ_JIT_HOT=1), which is the case that crashed: compiled calls do not touch
-- stackTop.  Child VMs have a deadline so a signal is a failure, not a hang.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

local function bytecode(src)
	local proto = compile(parse(lex(src, "<meta-depth>"), "<meta-depth>"))
	if not proto then error("compilation produced no chunk") end
	return proto:bytecode()
end

local function run(src, env)
	local e = {}
	for k, v in pairs(env or {}) do e[k] = v end
	local code, stdout, stderr = process.exec("timeout", { "30", VM, "-" }, {
		stdin = bytecode(src),
		env = e,
	})
	return code or -1, ((stdout or ""):gsub("\n$", "")), stderr or ""
end

local function both(src, want)
	local code, out, err = run(src, { LJ_NOJIT = "1" })
	test.equal(code, 0, "interpreter died (exit " .. code .. "):\n" .. err)
	test.equal(out, want, "interpreter output; stderr:\n" .. err)
	code, out, err = run(src, { LJ_JIT_HOT = "1", LJ_PROFILE = "1" })
	test.equal(code, 0, "JIT died (exit " .. code .. "):\n" .. err)
	test.equal(out, want, "JIT output; stderr:\n" .. err)
end

test.it("recursive __index is a catchable stack overflow", function()
	both([[
		local t = setmetatable({}, { __index = function(self, k) return self[k] end })
		print(pcall(function() return t.x end))
	]], "false\tstack overflow")
end)

test.it("recursive __newindex is a catchable stack overflow", function()
	both([[
		local t = setmetatable({}, { __newindex = function(self, k, v) self[k] = v end })
		print(pcall(function() t.x = 1 end))
	]], "false\tstack overflow")
end)

test.it("recursive __call is a catchable stack overflow", function()
	both([[
		local t = setmetatable({}, { __call = function(self) return self() end })
		print(pcall(function() return t() end))
	]], "false\tstack overflow")
end)

test.it("recursive __concat is a catchable stack overflow", function()
	both([[
		local t = setmetatable({}, { __concat = function(a, b) return a .. b end })
		print(pcall(function() return t .. t end))
	]], "false\tstack overflow")
end)

test.it("recursive comparison metamethods are catchable", function()
	both([[
		local mt = {}
		local function mk()
			return setmetatable({}, mt)
		end
		mt.__eq = function(a, b) return a == b end
		mt.__lt = function(a, b) return a < b end
		mt.__le = function(a, b) return a <= b end
		local a, b = mk(), mk()
		print(pcall(function() return a == b end))
		print(pcall(function() return a < b end))
		print(pcall(function() return a <= b end))
	]], "false\tstack overflow\nfalse\tstack overflow\nfalse\tstack overflow")
end)

test.it("recursive __tostring is a catchable stack overflow", function()
	both([[
		local t = setmetatable({}, { __tostring = function(self) return tostring(self) end })
		print(pcall(tostring, t))
	]], "false\tstack overflow")
end)

test.it("normal metamethods still work after the guard", function()
	both([[
		local base = { answer = 42 }
		local t = setmetatable({}, { __index = base })
		local calls = 0
		local c = setmetatable({}, { __call = function(self, x) calls = calls + 1 return x + 1 end })
		local s = setmetatable({}, { __tostring = function() return "S" end })
		local mt = {}
		mt.__add = function(x, y) return 99 end
		local a = setmetatable({}, mt)
		print(t.answer, c(41), calls, tostring(s), a + a)
	]], "42\t42\t1\tS\t99")
end)

test.it("a metamethod's own error is not replaced by the depth guard", function()
	both([[
		local t = setmetatable({}, { __index = function(self, k) error("inner-oracle") end })
		print(pcall(function() return t.x end))
	]], "false\tinner-oracle")
end)
