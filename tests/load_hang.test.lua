-- load() of src/compiler/expr.lua never returned: the compiler's
-- `for capturedReg in pairs(self.captured) do ... self.captured[capturedReg] = nil`
-- loop re-visited key 7 forever.
--
-- The table fast path for an array append did not consult the hash part.  A
-- sparse insert could leave the key live in the hash; the array part then grew
-- over the same key, and `next` returned it from the array and from the hash.
-- Deleting the current key cleared only the array slot, so the generic-for
-- reported the hash copy again on every iteration.
--
-- Both children run under `timeout`: before the fix the first case loops until
-- killed, and the second one stalls while compiling expr.lua.

local test = require("lde-test")
local vm   = require("tests.support.vm")
local process = require("process")

--- Runs a host-compiled chunk in the VM with a deadline.  Returns the exit
--- code, stdout and stderr; the caller decides whether 124 means a hang.
---@param src string
---@param seconds string
local function runWithDeadline(src, seconds)
	return process.exec("timeout", { seconds, vm.binary, "-" },
		{ stdin = vm.bytecode(src), env = vm.env() })
end

test.it("an array append does not keep the same key live in the hash part", function()
	local code, stdout, stderr = runWithDeadline([[
		-- `next` itself is the array-then-hash order; the wrapper keeps the
		-- compiler's ISNEXT specialization out of the picture, which is how
		-- the compiler's own pairs() loop ended up on the generic path.
		local function iter(t, k) return next(t, k) end
		local function clear(name, t)
			local n = 0
			for k in iter, t do
				t[k] = nil
				n = n + 1
				-- A live duplicate keeps `next` returning the same key; fail
				-- here instead of relying on the child's deadline.
				if n > 64 then error(name .. ": next() did not advance") end
			end
			print(name, n, next(t) == nil, #t)
		end

		-- The shape that hung the compiler: key 4 stays in the hash when the
		-- array part grows over it through the append fast path.
		local t = {}
		t[1] = true
		t[2] = true
		t[4] = true
		t[3] = true
		t[4] = true
		clear("append", t)

		-- A sparse field stored before SETLIST extends the array over it.
		clear("setlist", { [4] = true, true, true, true, true })

		-- A sparse key re-appended while the array grows through tabSet.
		local u = {}
		u[5] = true
		for i = 1, 4 do u[i] = true end
		u[5] = true
		clear("grow", u)

		-- A plain next() over the same sparse table must not report the key
		-- from the hash after every value was set to nil.
		local w = {}
		w[1] = true
		w[2] = true
		w[4] = true
		w[3] = true
		w[4] = true
		for i = 1, 40 do w[i] = nil end
		print("stale", next(w) ~= nil)
	]], "10")
	if code == 124 then error("the VM hung while clearing a sparse table") end
	if code ~= 0 then error("vm failed (exit " .. tostring(code) .. "): " .. tostring(stderr)) end
	test.equal((stdout or ""):gsub("\n$", ""),
		"append\t4\ttrue\t0\nsetlist\t4\ttrue\t0\ngrow\t5\ttrue\t0\nstale\tfalse")
end)

test.it("load() compiles every src/**/*.lua source", function()
	local code, stdout, stderr = process.exec("find", { "src", "-name", "*.lua" })
	test.truthy(code == 0, "find failed: " .. tostring(stderr))
	local files = {}
	for line in (stdout or ""):gmatch("[^\n]+") do files[#files + 1] = line end
	table.sort(files)
	test.truthy(#files > 20, "expected the lj sources, found " .. #files)

	process.exec("mkdir", { "-p", "target/modules" })
	local listPath = "target/modules/load_hang_files.txt"
	local list = assert(io.open(listPath, "w"))
	for _, file in ipairs(files) do list:write(file, "\n") end
	list:close()

	-- Keep the driver small and load expr.lua before the loop: the original
	-- hang depended on the compiler's own closeFrom loop entering its generic
	-- ITERC path, and the amount of code the driver compiles first changes
	-- when that happens.
	local driverPath = "target/modules/load_hang_selfhost.lua"
	local driver = assert(io.open(driverPath, "w"))
	driver:write([[
local list = assert(io.open("target/modules/load_hang_files.txt", "rb"))
local files = {}
for line in list:lines() do files[#files + 1] = line end
list:close()
local f = assert(io.open("src/compiler/expr.lua", "rb"))
local s = f:read("*a")
f:close()
assert(load(s, "=src/compiler/expr.lua"))
for i = 1, #files do
	local h = assert(io.open(files[i], "rb"))
	local src = h:read("*a")
	h:close()
	assert(load(src, "=" .. files[i]))
end
print(#files)
]])
	driver:close()

	local childCode, childOut, childErr = process.exec("timeout", { "30", vm.binary, driverPath },
		{ env = vm.env() })
	if childCode == 124 then error("load() hung on an lj source") end
	if childCode ~= 0 then
		error("load() failed (exit " .. tostring(childCode) .. "): " .. tostring(childErr))
	end
	test.equal((childOut or ""):gsub("\n$", ""), tostring(#files))
end)
