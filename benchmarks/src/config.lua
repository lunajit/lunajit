-- bench — paths, defaults, and the platform table.
--
-- Everything here is host code: it runs under the lde host (LuaJIT, Lua 5.1
-- semantics), never inside a measured child.  Keep it 5.1 compatible.

local M = {}

local function dirname(p)
	return (p:gsub("/+$", ""):match("^(.*)/[^/]*$")) or "."
end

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

local function getcwd()
	local pipe = io.popen("pwd")
	if pipe then
		local out = pipe:read("*a")
		pipe:close()
		out = out:gsub("%s+$", "")
		if out ~= "" then return out end
	end
	return (os.getenv and os.getenv("PWD")) or "."
end

local function absolute(path)
	if path:sub(1, 1) == "/" then return normalize(path) end
	return normalize(getcwd() .. "/" .. path)
end

local function exists(path)
	local f = io.open(path, "rb")
	if f then
		f:close()
		return true
	end
	return false
end

--- Finds the benchmarks package root and its source directory.
---
--- lde links the package into `<repo>/benchmarks/target/bench`, so the module
--- directory may be the source tree itself or a descendant of it.  Walk up
--- looking for the package manifest; the first ancestor with `lde.json` and a
--- `src` directory wins.
local function locate()
	local this = "?"
	if debug and debug.getinfo then
		local info = debug.getinfo(1, "S")
		if info and info.source then this = info.source:gsub("^@", "") end
	end
	this = normalize(this)
	local modules = dirname(this)
	local dir = modules
	for _ = 1, 5 do
		if exists(dir .. "/lde.json") then
			local src = dir .. "/src"
			if exists(src .. "/init.lua") then
				return absolute(dir), absolute(src), absolute(modules)
			end
		end
		if dir == "/" or dir == "." then break end
		dir = dirname(dir)
	end
	-- Fallback: src layout run in place.
	return absolute(dirname(modules)), absolute(modules), absolute(modules)
end

M.BENCH_ROOT, M.SRC, M.MODULES = locate()
M.REPO_ROOT = normalize(dirname(M.BENCH_ROOT))
M.CASES_DIR = M.SRC .. "/cases"
M.WEB_DIR = M.BENCH_ROOT .. "/web"
M.WEB_DATA = M.WEB_DIR .. "/data"
M.NATIVE_DIR = M.BENCH_ROOT .. "/native"
M.TARGET_DIR = M.BENCH_ROOT .. "/target"
M.FFI_SOURCE = M.NATIVE_DIR .. "/bench_ffi.c"
M.FFI_LIB = M.TARGET_DIR .. "/bench_ffi.so"
M.LDE = os.getenv and (os.getenv("LDE") or "lde") or "lde"
M.VM_PATH = normalize(M.REPO_ROOT .. "/vm/target/lj")

-- Measurement defaults.  A case may override target_ms/default_n/max_n.
M.DEFAULT_TARGET_MS = 100
M.DEFAULT_REPS = 9
M.DEFAULT_WARMUP = 2
M.DEFAULT_N = 1000
M.DEFAULT_MAX_N = 100000000
M.DEFAULT_TIMEOUT_S = 180
M.MAX_INDEX_RUNS = 200

M.UNITS = {
	iteration = true,
	call = true,
	op = true,
	value = true,
	byte = true,
	object = true,
}

M.SOURCE_TIERS = {
	portable51 = true,
	lj_native = true,
	ffi = true,
	lua54 = true,
}

--- Platforms in display order.  `kind` selects how a binary is found and how
--- static metrics are obtained; `env`/`args` are applied to every child.
M.PLATFORMS = {
	{
		id = "lj",
		label = "lj",
		kind = "lj",
		note = "lj (default tier)",
	},
	{
		id = "lj-rbo",
		label = "lj-rbo",
		kind = "lj",
		note = "lj with the RBO tier",
		env = { LJ_TIER = "1" },
	},
	{
		id = "lj-int",
		label = "lj-int",
		kind = "lj",
		note = "lj interpreter",
		env = { LJ_TIER = "0" },
	},
	{
		id = "luajit",
		label = "luajit",
		kind = "luajit",
		command = "luajit",
		note = "LuaJIT trace compiler",
	},
	{
		id = "luajit-int",
		label = "luajit-int",
		kind = "luajit",
		command = "luajit",
		args = { "-j", "off" },
		note = "LuaJIT interpreter",
	},
	{
		id = "lua",
		label = "lua",
		kind = "lua",
		command = "lua",
		note = "PUC Lua 5.4",
	},
}

function M.platform(id)
	for _, p in ipairs(M.PLATFORMS) do
		if p.id == id then return p end
	end
end

function M.platformIds()
	local ids = {}
	for _, p in ipairs(M.PLATFORMS) do ids[#ids + 1] = p.id end
	return ids
end

M.normalize = normalize
M.exists = exists

return M
