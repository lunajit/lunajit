-- bench — static bytecode metrics.
--
-- These are compile-time properties of the exact generated body, not executed
-- counts.  Each runtime exposes a different tool, and any of them can be
-- missing: unavailable metrics are JSON null, never zero.
--
--   lj       `lde run -- dis <file>` (repo compiler/disassembler)
--   lua      `luac -l` (5.4 listing)
--   luajit   `jit.util.funcinfo(bench).bytecodes`

local config = require("bench.config")
local json = require("bench.json")

local M = {}

local function shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function readFile(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local s = f:read("*a")
	f:close()
	return s
end

local function writeFile(path, content)
	local f, err = io.open(path, "wb")
	if not f then return nil, err end
	f:write(content)
	f:close()
	return true
end

local function hash(s)
	local h = 5381
	for i = 1, #s do
		h = (h * 33 + s:byte(i)) % 4294967296
	end
	return string.format("%08x", h)
end

--- Runs `cmd` with stdout/stderr redirected to files; returns stdout, stderr,
--- exit code.
local function capture(cmd, tmpdir, tag)
	local out = tmpdir .. "/" .. tag .. ".out"
	local err = tmpdir .. "/" .. tag .. ".err"
	local code = tmpdir .. "/" .. tag .. ".code"
	local full = cmd .. " >" .. shq(out) .. " 2>" .. shq(err)
		.. "; printf '%s' $? > " .. shq(code)
	local pipe = io.popen(full)
	if not pipe then return nil, "cannot spawn", 127 end
	pipe:close()
	local stdout = readFile(out) or ""
	local stderr = readFile(err) or ""
	local status = tonumber((readFile(code) or ""):match("^%s*(%d+)")) or 127
	os.remove(out)
	os.remove(err)
	os.remove(code)
	return stdout, stderr, status
end

local function countOps(text, pattern)
	local n = 0
	for line in (text or ""):gmatch("[^\n]+") do
		if line:match(pattern) then n = n + 1 end
	end
	return n
end

local function emptyStatic()
	return {
		bytecode_ops = json.null,
		bytecode_bytes = json.null,
		mcode_insns = json.null,
		mcode_bytes = json.null,
	}
end

local function measureLj(file, ctx)
	local stdout, stderr, status = capture(
		"cd " .. shq(config.REPO_ROOT) .. " && " .. shq(config.LDE) .. " run -- dis " .. shq(file),
		ctx.tmpdir, "dis")
	if status ~= 0 then
		return nil, (stderr or ""):gsub("%s+", " "):sub(1, 200)
	end
	-- Instruction lines: "<index> <MNEMONIC> ..."
	local ops = countOps(stdout, "^%s*%d+%s+%u")
	if ops == 0 then return nil, "dis produced no instructions" end
	local s = emptyStatic()
	s.bytecode_ops = ops
	return s
end

local function measureLua(file, ctx)
	local stdout, stderr, status = capture("luac -p -l " .. shq(file), ctx.tmpdir, "luac")
	if status ~= 0 then
		return nil, (stderr or ""):gsub("%s+", " "):sub(1, 200)
	end
	local ops = countOps(stdout, "^%s*%d+%s+%[")
	if ops == 0 then ops = countOps(stdout, "^%s*%d+%s+%u") end
	if ops == 0 then return nil, "luac produced no instructions" end
	local s = emptyStatic()
	s.bytecode_ops = ops
	return s
end

local function measureLuajit(file, ctx, exe, args)
	local inspector = ctx.tmpdir .. "/inspect-" .. hash(file) .. ".lua"
	local src = table.concat({
		"local util = require('jit.util')",
		"local f = assert(loadfile(" .. string.format("%q", file) .. "))",
		"local bench = f()",
		"local info = util.funcinfo(bench)",
		"print('OPS\\t' .. tostring(info and info.bytecodes))",
	}, "\n")
	local ok, err = writeFile(inspector, src)
	if not ok then return nil, err end
	local argv = {
		"env",
		"BENCH_ROOT=" .. shq(config.REPO_ROOT),
	}
	if config.exists(config.FFI_LIB) then
		argv[#argv + 1] = "BENCH_FFI_LIB=" .. shq(config.FFI_LIB)
	end
	argv[#argv + 1] = shq(exe)
	for _, a in ipairs(args or {}) do argv[#argv + 1] = shq(a) end
	argv[#argv + 1] = shq(inspector)
	local stdout, stderr, status = capture(table.concat(argv, " "), ctx.tmpdir, "funcinfo")
	if status ~= 0 then
		return nil, (stderr or ""):gsub("%s+", " "):sub(1, 200)
	end
	local ops = tonumber((stdout or ""):match("OPS\t([%d]+)"))
	if not ops then return nil, "funcinfo produced no bytecode count" end
	local s = emptyStatic()
	s.bytecode_ops = ops
	return s
end

--- Measures static metrics for one resolved body.  `platform` has id/kind/exe
--- and args; `body` is the module source.  Returns a static table (with nulls
--- for unavailable metrics) and an optional note.
function M.measure(platform, body, ctx)
	local s = emptyStatic()
	local file = ctx.tmpdir .. "/static-" .. hash(platform.id .. "\0" .. body) .. ".lua"
	local ok, err = writeFile(file, body)
	if not ok then return s, "static: " .. tostring(err) end
	local result, note
	if platform.kind == "lj" then
		result, note = measureLj(file, ctx)
	elseif platform.kind == "lua" then
		result, note = measureLua(file, ctx)
	elseif platform.kind == "luajit" then
		result, note = measureLuajit(file, ctx, platform.exe, platform.args)
	end
	if result then
		-- Preserve unavailable fields as null.
		for _, key in ipairs({ "bytecode_ops", "bytecode_bytes", "mcode_insns", "mcode_bytes" }) do
			if result[key] ~= nil then s[key] = result[key] end
		end
	end
	return s, note
end

return M
