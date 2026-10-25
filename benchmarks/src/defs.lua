-- bench — benchmark definitions for the lj benchmark suite.
--
-- Each benchmark is one `src/benchmarks/<name>.lua` file whose *body* is the
-- workload: the leading comment block is stripped and the rest is wrapped in a
-- function taking `n`, so the file stays a runnable program
-- (`lj src/benchmarks/fib.lua`) while the harness can call it repeatedly.
--
-- The list lives here rather than being discovered by globbing so that the
-- output order is stable and so several Lua implementations (which cannot all
-- list a directory) agree on it.  `discover` widens it if files are added
-- without a list update.

local M = {}

--- Benchmarks in display order: cheapest-to-understand first, and the two
--- that are known to be pathological for the JIT last.
M.NAMES = { "fib", "loops", "closures", "methods", "strings", "tables", "type" }

--- One-line description per benchmark, printed by `list`.
M.NOTES = {
	fib = "recursive Fibonacci: Lua->Lua call overhead",
	loops = "tight arithmetic loop: double arithmetic vs integer specialisation",
	closures = "closure creation, upvalues, allocation",
	methods = "metatable __index chains, method calls, table allocation",
	strings = "string building: intern, concat, table.concat, gmatch",
	tables = "table fill/read with hash growth and GC pressure",
	type = "type() dispatch: native call cost inside a hot loop",
}

--- The names of the benchmark files present, in `NAMES` order first and any
--- extra files appended alphabetically.
---@param dir string  directory holding the benchmarks
---@param names? string[]
---@return string[]
function M.discover(dir, names)
	local seen, out = {}, {}
	for _, n in ipairs(names or M.NAMES) do
		if not seen[n] then
			local f = io.open(dir .. "/" .. n .. ".lua", "r")
			if f then
				f:close()
				seen[n] = true
				out[#out + 1] = n
			end
		end
	end
	local pipe = io.popen and io.popen("ls " .. dir .. "/*.lua 2>/dev/null")
	if pipe then
		for line in pipe:lines() do
			local n = line:match("([^/]+)%.lua$")
			if n and not seen[n] then
				seen[n] = true
				out[#out + 1] = n
			end
		end
		pipe:close()
	end
	return out
end

--- The workload source of one benchmark, with its leading comment block
--- stripped: only the run of comment lines at the very start of the file is
--- removed, so a comment later in the body never truncates the code.
---@param dir string
---@param name string
---@return string|nil source
---@return string|nil err
function M.body(dir, name)
	local f, err = io.open(dir .. "/" .. name .. ".lua", "rb")
	if not f then return nil, err end
	local src = f:read("*a")
	f:close()
	-- Walk whole lines from the top while they are comments.  Stopping at the
	-- first line that is not one keeps the body byte-for-byte intact after the
	-- header.
	local pos = 1
	while true do
		local nl = src:find("\n", pos, true)
		local line = src:sub(pos, (nl and nl - 1) or #src)
		if line:sub(1, 2) ~= "--" then break end
		if not nl then return src end
		pos = nl + 1
	end
	if pos == 1 then return src end
	local rest = src:sub(pos)
	if not rest:find("%S") then return src end
	return rest
end

--- The benchmark body wrapped in `function(n) ... end`, for `load`.
---@param dir string
---@param name string
---@return string|nil chunk
---@return string|nil err
function M.source(dir, name)
	local src, err = M.body(dir, name)
	if not src then return nil, err end
	return "return function(n)\nfor _ = 1, n do do\n" .. src .. "\nend end\nend", nil
end

return M
