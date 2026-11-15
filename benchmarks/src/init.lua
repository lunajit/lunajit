-- bench — command-line entry point for the benchmark runner.
--
--     lde -C ./benchmarks run -- --list
--     lde -C ./benchmarks run -- --quick --platforms lj,lua
--     lde -C ./benchmarks run -- --only tables/unpack --perf
--
-- This file contains CLI and file writing only; case discovery is in
-- catalog.lua, measurement in runner.lua, and presentation in report.lua.

local config = require("bench.config")
local catalog = require("bench.catalog")
local platforms = require("bench.platforms")
local runner = require("bench.runner")
local report = require("bench.report")
local json = require("bench.json")

local BOLD, DIM, RESET = "\27[1m", "\27[2m", "\27[0m"
if os.getenv and os.getenv("NO_COLOR") ~= nil then BOLD, DIM, RESET = "", "", "" end

local function fail(msg)
	io.stderr:write("bench: " .. msg .. "\n")
	os.exit(2)
end

local function splitList(value)
	local out = {}
	for item in tostring(value):gmatch("[^,%s]+") do out[#out + 1] = item end
	return out
end

local function nowIso()
	return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function mkdirp(dir)
	os.execute("mkdir -p " .. "'" .. dir:gsub("'", "'\\''") .. "'")
end

local function usage()
	print([[
bench — measure lj, LuaJIT, and Lua 5.4 on a catalog of fine-grained cases.

usage: lde -C ./benchmarks run -- [options]

  --list                 list discovered cases and platforms, then exit
  --quick                only cases tagged "quick" (or "smoke")
  --full                 the whole catalog (default)
  --only <prefix>        restrict to matching case ids; repeatable and
                         comma-separated (e.g. --only tables/unpack,arith)
  --platforms <ids>      comma-separated: lj, lj-rbo, lj-int, luajit, luajit-int, lua
  --reps <n>             measured runs per cell (default 9)
  --warmup <n>           discarded warm-up runs per cell (default 2)
  --target-ms <ms>       calibration target per measured run (default: case)
  --perf / --no-perf     run perf stat instructions:u/cycles:u (default off)
  --record / --no-record write benchmarks/web/data (default record)
  --help, -h             this text

  gate <run.json>       score a recorded run instead of measuring (see
                         benchmarks/src/gate.lua): --base, --target, --groups,
                         --only-portable51, --exempt, --max-geomean,
                         --max-variant, --min-frac-under

Cases live in benchmarks/src/cases/<group>/<name>.lua and return metadata
plus one or more variants; see benchmarks/CONTRACT.md.

Platforms:]] .. " " .. table.concat(config.platformIds(), ", ") .. "\n")
end

local function parseArgs(argv)
	local opts = {
		list = false,
		quick = false,
		only = {},
		platforms = nil,
		reps = config.DEFAULT_REPS,
		warmup = config.DEFAULT_WARMUP,
		target_ms = nil,
		perf = false,
		record = true,
		help = false,
	}
	local function value(i, name)
		local v = argv[i + 1]
		if v == nil then fail(name .. " needs a value") end
		return v, i + 1
	end
	local i = 1
	while i <= #argv do
		local a = argv[i]
		if a == "--help" or a == "-h" then
			opts.help = true
		elseif a == "--list" then
			opts.list = true
		elseif a == "--quick" then
			opts.quick = true
		elseif a == "--full" then
			opts.quick = false
		elseif a == "--perf" then
			opts.perf = true
		elseif a == "--no-perf" then
			opts.perf = false
		elseif a == "--record" then
			opts.record = true
		elseif a == "--no-record" then
			opts.record = false
		elseif a == "--only" then
			local v
			v, i = value(i, a)
			for _, item in ipairs(splitList(v)) do opts.only[#opts.only + 1] = item end
		elseif a:match("^%-%-only=") then
			for _, item in ipairs(splitList(a:sub(8))) do opts.only[#opts.only + 1] = item end
		elseif a == "--platforms" then
			local v
			v, i = value(i, a)
			opts.platforms = splitList(v)
		elseif a:match("^%-%-platforms=") then
			opts.platforms = splitList(a:sub(13))
		elseif a == "--reps" then
			local v
			v, i = value(i, a)
			opts.reps = math.max(1, math.floor(tonumber(v) or config.DEFAULT_REPS))
		elseif a == "--warmup" then
			local v
			v, i = value(i, a)
			opts.warmup = math.max(0, math.floor(tonumber(v) or config.DEFAULT_WARMUP))
		elseif a == "--target-ms" then
			local v
			v, i = value(i, a)
			opts.target_ms = tonumber(v) or fail("--target-ms needs a number")
			if opts.target_ms <= 0 then fail("--target-ms must be positive") end
		elseif a:match("^%-%-target%-ms=") then
			opts.target_ms = tonumber(a:sub(13)) or fail("--target-ms needs a number")
		else
			fail("unknown option " .. a .. " (try --help)")
		end
		i = i + 1
	end
	if opts.platforms then
		for _, id in ipairs(opts.platforms) do
			if not config.platform(id) then
				fail("unknown platform '" .. id .. "' (expected " ..
					table.concat(config.platformIds(), ", ") .. ")")
			end
		end
	else
		opts.platforms = config.platformIds()
	end
	return opts
end

-- ---------------------------------------------------------------- data

local function counts(run)
	local c = { cells = 0, ok = 0, unsupported = 0, failed = 0 }
	for _, row in ipairs(run.results or {}) do
		c.cells = c.cells + 1
		if row.status == "ok" or row.status == "known-divergence" then
			c.ok = c.ok + 1
		elseif row.status:match("^unsupported") then
			c.unsupported = c.unsupported + 1
		else
			c.failed = c.failed + 1
		end
	end
	return c
end

local function writeData(run, allCases)
	mkdirp(config.WEB_DATA .. "/runs")
	local generated = nowIso()
	local casesDoc = {
		schema = 1,
		generated_at = generated,
		cases = catalog.metadata(allCases),
	}
	local ok, err = json.writeFile(config.WEB_DATA .. "/cases.json", casesDoc)
	if not ok then return nil, "cases.json: " .. tostring(err) end

	local runPath = config.WEB_DATA .. "/runs/" .. run.run_id .. ".json"
	ok, err = json.writeFile(runPath, run)
	if not ok then return nil, run.run_id .. ".json: " .. tostring(err) end

	ok, err = json.writeFile(config.WEB_DATA .. "/latest.json", run)
	if not ok then return nil, "latest.json: " .. tostring(err) end

	local index = { schema = 1, runs = {} }
	local text = json.readFile(config.WEB_DATA .. "/index.json")
	if text then
		local decoded = json.decode(text)
		if type(decoded) == "table" and type(decoded.runs) == "table" then index = decoded end
	end
	local entries = {}
	for _, entry in ipairs(index.runs) do
		if entry.id ~= run.run_id then entries[#entries + 1] = entry end
	end
	local first = {
		id = run.run_id,
		started_at = run.started_at,
		host = (run.host and run.host.os or "?") .. "/" .. (run.host and run.host.arch or "?"),
		platforms = run.config.platforms,
		counts = counts(run),
	}
	table.insert(entries, 1, first)
	local trimmed = {}
	for i = 1, math.min(#entries, config.MAX_INDEX_RUNS) do trimmed[i] = entries[i] end
	index.runs = trimmed
	index.schema = 1
	ok, err = json.writeFile(config.WEB_DATA .. "/index.json", index)
	if not ok then return nil, "index.json: " .. tostring(err) end
	return runPath
end

-- ---------------------------------------------------------------- main

local argv = arg or { ... }
-- `gate` scores a recorded run against another platform; it measures nothing
-- and writes nothing, so it dispatches before the measuring CLI parses.
if argv[1] == "gate" then
	local gateArgs = {}
	for i = 2, #argv do gateArgs[#gateArgs + 1] = argv[i] end
	os.exit(require("bench.gate").main(gateArgs))
end

if argv[1] == "instr" then
	local instrArgs = {}
	for i = 2, #argv do instrArgs[#instrArgs + 1] = argv[i] end
	os.exit(require("bench.instr").main(instrArgs))
end

local opts = parseArgs(argv)
if opts.help then
	usage()
	os.exit(0)
end

local cases, errors = catalog.discover()
for _, error in ipairs(errors) do
	io.stderr:write("bench: catalog: " .. error .. "\n")
end

local selected = catalog.filter(cases, opts.only, opts.quick)
if opts.list then
	print(BOLD .. "cases" .. RESET .. DIM .. "  (" .. #selected .. " selected of "
		.. #cases .. ")" .. RESET)
	for _, case in ipairs(selected) do
		local tags = #case.tags > 0 and ("  [" .. table.concat(case.tags, ",") .. "]") or ""
		print(string.format("  %-34s %-2d variant%s  %s%s", case.id, #case.variants,
			#case.variants == 1 and " " or "s", case.title or "", tags))
		for _, variant in ipairs(case.variants) do
			print(string.format("      - %-20s %s", variant.id, variant.label or ""))
		end
	end
	print()
	print(BOLD .. "platforms" .. RESET)
	for _, entry in ipairs(runner.dryPlatforms(opts.platforms)) do
		print(string.format("  %-12s %-22s %s", entry.id, entry.kind or "",
			entry.status == "available" and (DIM .. tostring(entry.exe) .. RESET)
				or (BOLD .. "unavailable" .. RESET .. ": " .. tostring(entry.reason))))
	end
	os.exit(0)
end

if #selected == 0 then
	io.stderr:write("bench: no cases selected (see --list)\n")
	os.exit(1)
end

-- Pick a run id that does not collide with an existing one.
mkdirp(config.WEB_DATA .. "/runs")
local base = os.date("!%Y%m%dT%H%M%SZ")
local runId = base
local suffix = 2
while config.exists(config.WEB_DATA .. "/runs/" .. runId .. ".json") do
	runId = base .. "-" .. suffix
	suffix = suffix + 1
end

local run = runner.execute({
	cases = selected,
	platformIds = opts.platforms,
	reps = opts.reps,
	warmup = opts.warmup,
	target_ms = opts.target_ms,
	perf = opts.perf,
	static = true,
	timeout_s = config.DEFAULT_TIMEOUT_S,
	run_id = runId,
	quick = opts.quick,
	only = opts.only,
})

local titles = {}
for _, case in ipairs(selected) do titles[case.id] = case.title end
report.print(run, { caseCount = #selected, titles = titles })

if opts.record then
	local path, err = writeData(run, cases)
	if path then
		print()
		print(DIM .. "wrote " .. path .. RESET)
	else
		io.stderr:write("bench: could not write data: " .. tostring(err) .. "\n")
		os.exit(1)
	end
end

os.exit(0)
