-- bench — the platform table: which Lua implementations to compare, and how to
-- start each one on `src/harness.lua`.
--
-- The harness is a Lua program that needs `require("bench.defs")`, so every VM
-- under test is started with LUA_PATH pointing at this package's target tree.
-- LUA_PATH is honoured by lj, LuaJIT and PUC Lua alike, which avoids pushing a
-- `package.path=...` one-liner through a shell.
--
-- Paths are derived from this file's own location rather than from the current
-- directory, because lde may run the package from anywhere.  lde links a
-- package's sources into <root>/target/<name> and runs the entry point from
-- there, so this file is <root>/target/<name>/platforms.lua and both the root
-- and the module tree fall out of that.

local M = {}

--- The Lua module name this package exposes its files as: `require("bench.defs")`
--- resolves against `<root>/target/?.lua`.
M.NAME = "bench"

local function dirname(p) return p:match("^(.*)/[^/]*$") or "." end

--- Lexically collapses "." and ".." segments.  Needed because lde hands out
--- paths containing "..", and a VM receives the path we give it as its script
--- argument: `.../benchmarks/../vm/target/lj` is a valid *path* but a useless
--- value for argv[1].
local function normalize(path)
	local absolute = path:sub(1, 1) == "/"
	local parts = {}
	for part in path:gmatch("[^/]+") do
		if part == ".." then
			if #parts > 0 and parts[#parts] ~= ".." then
				parts[#parts] = nil
			elseif not absolute then
				parts[#parts + 1] = part
			end
		elseif part ~= "." then
			parts[#parts + 1] = part
		end
	end
	return (absolute and "/" or "") .. table.concat(parts, "/")
end

--- <root>/target/bench/platforms.lua -> root, <root>/target/bench
local function locate()
	local this = debug and debug.getinfo and debug.getinfo(1, "S").source or "@?"
	local path = this:gsub("^@", "")
	local modules = dirname(path)
	local root = dirname(dirname(modules))
	local f = io.open(root .. "/lde.json", "rb")
	if f then
		f:close()
		return root, modules
	end
	-- Not the packaged layout (a checkout run straight from src/): the module
	-- directory is the one holding this file and the root is its parent.
	return dirname(modules), modules
end

M.ROOT, M.MODULES = locate()
M.ROOT, M.MODULES = normalize(M.ROOT), normalize(M.MODULES)

--- The package's source directory, where the benchmark files and the harness
--- script live.  In the packaged layout this is the real source tree one level
--- out of target/; it falls back to the module directory.  MODULES stays what
--- require() resolves against, because lde may copy rather than symlink.
M.SRC = M.MODULES
do
	local g = io.open(M.ROOT .. "/src/benchmarks/fib.lua", "rb")
	if g then
		g:close()
		M.SRC = M.ROOT .. "/src"
	end
end

--- The benchmarks directory.
M.BENCH_DIR = M.SRC .. "/benchmarks"

--- The harness script each VM is asked to run.
M.HARNESS = M.SRC .. "/harness.lua"

--- Platforms in display order.  Order matters: it is the column order.
M.PLATFORMS = {
	{ name = "lj", kind = "lj", label = "lj", note = "the JIT" },
	{ name = "lj-int", kind = "lj", label = "lj-int", note = "LJ_NOJIT=1", env = { LJ_NOJIT = "1" } },
	{ name = "luajit", kind = "luajit", label = "luajit", command = "luajit" },
	{ name = "luajit-int", kind = "luajit", label = "luajit-int", command = "luajit",
	  args = { "-j", "off" } },
	{ name = "lua", kind = "lua", label = "lua 5.4", command = "lua" },
}

function M.byName(name)
	for _, p in ipairs(M.PLATFORMS) do
		if p.name == name then return p end
	end
end

--- Resolves a platform's executable.  The lj interpreter is only ever taken
--- from this repository's build: it embeds its own stdlib/compiler/JIT images,
--- so a stale copy elsewhere would silently measure old bytecode.
---@return string|nil exe
---@return string|nil why
function M.resolve(p)
	if p.kind == "lj" then
		-- LJ_VM/LJ overrides the path, which is what the lj tree's own build
		-- uses to point this suite at the interpreter it just built.
		--
		-- The candidates are built with table.insert rather than as a literal,
		-- because ipairs stops at the first nil hole: an unset LJ_VM in
		-- position 1 would hide every path after it.
		local candidates = {}
		local override = os.getenv and (os.getenv("LJ_VM") or os.getenv("LJ"))
		if override then table.insert(candidates, override) end
		table.insert(candidates, normalize(M.ROOT .. "/../vm/target/lj"))
		table.insert(candidates, normalize(M.SRC .. "/../vm/target/lj"))
		table.insert(candidates, normalize(M.ROOT .. "/../../vm/target/lj"))
		for _, cand in ipairs(candidates) do
			local f = io.open(cand, "rb")
			if f then
				f:close()
				return cand
			end
		end
		return nil, "not built — run `just build` in the lj tree"
	end
	local f = io.open(p.command, "rb")
	if f then f:close() return p.command end
	local ok = os.execute("command -v " .. p.command .. " >/dev/null 2>&1")
	if ok == true or ok == 0 then return p.command end
	return nil, "not on PATH"
end

--- Single-quotes a word for /bin/sh.
local function shq(w)
	return "'" .. tostring(w):gsub("'", "'\\''") .. "'"
end

--- The full shell command that runs the harness under platform `p`.
---@param p table
---@param exe string
---@param dir string    benchmarks directory the harness should read
---@param n number
---@param reps number
---@param warmup number
---@return string
function M.commandline(p, exe, dir, n, reps, warmup, only)
	exe, dir = normalize(exe), normalize(dir)
	-- The module directory's *parent*: "bench.defs" -> <parent>/bench/defs.lua.
	local parent = dirname(M.MODULES)
	local luaPath = parent .. "/?.lua;" .. parent .. "/?/init.lua"
	if normalize(M.SRC) ~= normalize(M.MODULES) then
		-- Copied rather than symlinked: the harness script itself lives in the
		-- source tree, so let it find its siblings there too.
		luaPath = luaPath .. ";" .. M.SRC .. "/?.lua;" .. M.SRC .. "/?/init.lua"
	end
	-- Every assignment has to precede the executable name: `VAR=x cmd` sets
	-- the variable, `cmd VAR=x` passes it as an argument.  The config travels
	-- in the environment because script args are laid out differently by each
	-- VM (see harness.lua).
	local env = {
		"LUA_PATH=" .. shq(luaPath),
		"BENCH_DIR=" .. shq(dir),
		"BENCH_PLATFORM=" .. shq(p.name),
		"BENCH_N=" .. shq(n),
		"BENCH_REPS=" .. shq(reps),
		"BENCH_WARMUP=" .. shq(warmup),
	}
	-- A single benchmark by name, when the harness runs one per process so the
	-- memory a benchmark allocates is released before the next one starts.
	if only then env[#env + 1] = "BENCH_ONLY=" .. shq(only) end
	for k, v in pairs(p.env or {}) do
		env[#env + 1] = k .. "=" .. shq(v)
	end
	local words = env
	words[#words + 1] = shq(exe)
	for _, a in ipairs(p.args or {}) do words[#words + 1] = shq(a) end
	words[#words + 1] = shq(normalize(M.HARNESS))
	return table.concat(words, " ")
end

return M
