-- Shared test helpers: compile source with the host compiler and run the
-- resulting ljb4 image on the lj VM that `just build` produces.
--
-- The tiering environment of the outer run is passed through to the child VM,
-- so `LJ_TIER=0 lde test` exercises every test at tier 0 without each test
-- having to know about it.
---
---@module "tests.support.vm"

local compile = require("lj.compiler")
local process = require("process")

local VM = os.getenv("LJ_VM") or "vm/target/lj"

--- Variables the VM reads at start-up; inherited from the outer run.
local PASS_THROUGH = { "LJ_TIER", "LJ_HOT", "LJ_HOT2", "LJ_JITLOG" }

local vm = {}

--- The VM binary tests should spawn (tests that exec scripts directly).
vm.binary = VM

--- The child process environment: the tiering knobs plus `extra`.
---@param extra? table<string, string>
---@return table<string, string>
local function childEnv(extra)
	local env = {}
	for _, name in ipairs(PASS_THROUGH) do
		local value = os.getenv(name)
		if value then env[name] = value end
	end
	for name, value in pairs(extra or {}) do env[name] = value end
	return env
end

--- The environment a child VM should get, for tests that spawn it themselves
--- (deadline wrappers, script files).
---@param extra? table<string, string>
---@return table<string, string>
function vm.env(extra)
	return childEnv(extra)
end

--- Compiles `src` and returns the Proto.
---@param src string
---@param name? string
function vm.compile(src, name)
	return compile(src, name or "<test>")
end

--- Compiles `src` to an ljb4 image.
---@param src string
---@param name? string
---@return string
function vm.bytecode(src, name)
	return compile(src, name or "<test>"):bytecode()
end

--- Runs a raw ljb4 image.
---@param image string
---@param env? table<string, string>
---@return number code, string stdout, string stderr
function vm.exec(image, env)
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = image, env = childEnv(env) })
	if not code then error("failed to spawn " .. VM .. ": " .. tostring(stderr)) end
	return code, stdout or "", stderr or ""
end

--- Compiles and runs `src`.
---@param src string
---@param env? table<string, string>
---@return number code, string stdout, string stderr
function vm.run(src, env)
	-- Tests written before this helper passed a prelude chunk as the second
	-- argument; accept that spelling here too.
	if type(env) == "string" then src, env = env .. src, nil end
	return vm.exec(vm.bytecode(src), env)
end

--- stdout of a program that must succeed, minus the trailing newline.
---@param src string
---@param env? table<string, string>
---@return string
function vm.out(src, env)
	-- Tests written before this helper passed a prelude chunk as the second
	-- argument; accept that spelling.
	if type(env) == "string" then src, env = env .. src, nil end
	local code, stdout, stderr = vm.run(src, env)
	if code ~= 0 then error(stderr) end
	return (stdout:gsub("\n$", ""))
end

--- Runs `expr` through print() so multiple results are visible.  A multi-line
--- body is already a chunk and runs as-is.
---@param expr string
---@param prelude? string
---@return string
function vm.p(expr, prelude)
	if expr:find("\n", 1, true) then return vm.out((prelude or "") .. expr) end
	return vm.out((prelude or "") .. " print(" .. expr .. ")")
end

--- The program's first return value, coerced back into a Lua value.  Strings
--- that look like numbers or literals come back as those; use out() when the
--- distinction matters.
---@param src string
---@param env? table<string, string>
---@return any
function vm.eval(src, env)
	local s = vm.out(src, env)
	if s == "" or s == "nil" then return nil end
	if s == "true" then return true end
	if s == "false" then return false end
	return tonumber(s) or s
end

--- stderr of a program that must fail at runtime.
---@param src string
---@param env? table<string, string>
---@return string
function vm.runtimeError(src, env)
	local code, _, stderr = vm.run(src, env)
	if code == 0 then error("expected a runtime error, but the program succeeded") end
	return stderr
end

--- The message of a program that must fail at compile time.
---@param src string
---@return string
function vm.compileError(src)
	local ok, err = pcall(compile, src, "<test>")
	if ok then error("expected a compile error, but compilation succeeded") end
	return tostring(err)
end

return vm
