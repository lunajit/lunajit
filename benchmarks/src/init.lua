-- bench — the lj benchmark suite.
--
-- Run it with:
--
--     lde -C ./benchmarks run
--     lde -C ./benchmarks run -- --help
--
-- Every benchmark is measured *inside* the VM being compared, in one process,
-- and reported as the best of several repetitions.  That is the whole point of
-- this package: `benchmarks/run.sh` timed whole processes with bash's
-- millisecond clock, so a 1 ms cell and a 4 ms cell were indistinguishable and
-- the published ratios were noise.  os.clock() is microsecond-resolution in
-- lj, LuaJIT and PUC Lua, and the harness warms each benchmark up before
-- measuring, so JIT compilation is not billed to the workload.
--
-- Options (also see `--help`):
--
--   -n <k>        repetitions of the benchmark body per measured run
--   -r <k>        measured runs; the best and the median are reported
--   -w <k>        warm-up runs (discarded)
--   -p <list>     comma-separated platforms, e.g. -p lj,lua
--   --mem         also report peak RSS per platform (needs /usr/bin/time)
--   --baseline <platform>   ratios are shown against this platform
--   --list        list benchmarks and platforms and exit
--   --json <file> write the raw measurements as JSON

local platforms = require("bench.platforms")
local defs = require("bench.defs")

-- ---------------------------------------------------------------- output

local useColor = os.getenv and os.getenv("NO_COLOR") == nil or true
if not io.stdout or not os.getenv then useColor = false end

local function sgr(code)
	if not useColor then return "" end
	return "\27[" .. code .. "m"
end

local RESET, BOLD, DIM = sgr(0), sgr(1), sgr(2)

--- 256-colour green -> yellow -> red for "N% slower than the fastest".
local function grad(pct)
	if not useColor then return "" end
	local t = pct / 200
	if t > 1 then t = 1 end
	local r, g
	if t < 0.5 then
		local f = t * 2
		r, g = 255 * f, 255
	else
		local f = (t - 0.5) * 2
		r, g = 255, 255 - 255 * f
	end
	return sgr("38;5;" .. (16 + 36 * math.floor(r / 51 + 0.5) + 6 * math.floor(g / 51 + 0.5)))
end

--- Visible width of a string, ignoring SGR sequences.
local function vlen(s)
	local n = 0
	local i = 1
	while i <= #s do
		local a, b = s:find("\27%[[%d;]*m", i)
		if a == i then
			i = b + 1
		else
			n = n + 1
			i = i + 1
		end
	end
	return n
end

local function pad(s, w, right)
	local n = vlen(s)
	local fill = w - n
	if fill < 0 then fill = 0 end
	if right then return string.rep(" ", fill) .. s end
	return s .. string.rep(" ", fill)
end

local function center(s, w)
	local n = vlen(s)
	local fill = w - n
	if fill <= 0 then return s end
	local l = math.floor(fill / 2)
	return string.rep(" ", l) .. s .. string.rep(" ", fill - l)
end

--- Numbers formatted so that columns line up and stay readable across the
--- four orders of magnitude the suite spans (0.4 ms .. 200 ms).
local function fmtms(ms)
	if ms == nil then return "-" end
	if ms >= 100 then return string.format("%.1f", ms) end
	if ms >= 10 then return string.format("%.2f", ms) end
	if ms >= 1 then return string.format("%.3f", ms) end
	return string.format("%.4f", ms)
end

local function fmtrss(kb)
	if kb == nil then return "-" end
	if kb >= 1024 * 1024 then return string.format("%.2f GB", kb / 1024 / 1024) end
	if kb >= 1024 then return string.format("%.1f MB", kb / 1024) end
	return string.format("%d KB", kb)
end

-- ---------------------------------------------------------------- options

local OPT = {
	n = 1,
	reps = 7,
	warmup = 1,
	mem = false,
	list = false,
	json = nil,
	baseline = nil,
	only = nil,
}

local function usage()
	print([[
bench — measure lj against LuaJIT and PUC Lua.

usage: lde -C ./benchmarks run [options]

  -n <k>           repetitions of the benchmark body per measured run (default 1)
  -r <k>           measured runs; best and median are reported (default 7)
  -w <k>           warm-up runs, discarded (default 1)
  -p <a,b>         only these platforms (default: every one available)
  --baseline <p>   ratio column against this platform (default: the row's fastest)
  --mem            also report peak RSS per platform (needs /usr/bin/time)
  --list           list benchmarks and platforms, then exit
  --json <file>    write the measurements as JSON
  -h, --help       this text

Benchmarks:]] .. " " .. table.concat(defs.NAMES, ", ") .. [[


Platforms:]] .. " " .. table.concat((function()
		local t = {}
		for _, p in ipairs(platforms.PLATFORMS) do t[#t + 1] = p.name end
		return t
	end)(), ", ") .. "\n")
end

local argv = arg or {}
local i = 1
while i <= #argv do
	local a = argv[i]
	if a == "-h" or a == "--help" then
		usage()
		os.exit(0)
	elseif a == "--list" then
		OPT.list = true
	elseif a == "--mem" then
		OPT.mem = true
	elseif a == "-n" or a == "-r" or a == "-w" or a == "-p" or a == "--baseline" or a == "--json" then
		local v = argv[i + 1]
		if not v then
			io.stderr:write("bench: ", a, " needs a value\n")
			os.exit(2)
		end
		i = i + 1
		if a == "-n" then OPT.n = math.max(1, math.floor(tonumber(v) or 1))
		elseif a == "-r" then OPT.reps = math.max(1, math.floor(tonumber(v) or 7))
		elseif a == "-w" then OPT.warmup = math.max(0, math.floor(tonumber(v) or 1))
		elseif a == "-p" then
			OPT.only = {}
			for name in v:gmatch("[^,%s]+") do OPT.only[name] = true end
		elseif a == "--baseline" then OPT.baseline = v
		else OPT.json = v end
	else
		io.stderr:write("bench: unknown option ", a, " (try --help)\n")
		os.exit(2)
	end
	i = i + 1
end

-- ---------------------------------------------------------------- platforms

local selected = {}
for _, p in ipairs(platforms.PLATFORMS) do
	if not OPT.only or OPT.only[p.name] then selected[#selected + 1] = p end
end

if OPT.list then
	print(BOLD .. "benchmarks" .. RESET)
	for _, name in ipairs(defs.discover(platforms.BENCH_DIR)) do
		print(string.format("  %-12s %s", name, defs.NOTES[name] or ""))
	end
	print()
	print(BOLD .. "platforms" .. RESET)
	for _, p in ipairs(platforms.PLATFORMS) do
		local exe, why = platforms.resolve(p)
		print(string.format("  %-12s %-22s %s", p.name, p.note or "",
			exe and (DIM .. exe .. RESET) or (sgr(31) .. (why or "unavailable") .. RESET)))
	end
	os.exit(0)
end

-- ---------------------------------------------------------------- running

--- Parses the harness protocol into { bench -> record }.
local function parse(out)
	local recs, cur = {}, nil
	for line in out:gmatch("[^\n]*") do
		local k, v = line:match("^([%a]+)\t(.*)$")
		if k == "bench" then
			cur = { name = v }
			recs[#recs + 1] = cur
		elseif cur and k then
			cur[k] = v
		end
	end
	return recs
end

local RESULTS = {}   -- [platform] = { [bench] = record }
local META = {}      -- [platform] = { version = ... }
local FAILED = {}    -- [platform] = reason

local function haveTime()
	local f = io.open("/usr/bin/time", "rb")
	if f then f:close() return true end
	return false
end

local HAS_TIME = haveTime()

local function runPlatform(p, list)
	local exe, why = platforms.resolve(p)
	if not exe then
		FAILED[p.name] = why
		return
	end
	local dir = platforms.BENCH_DIR
	-- One process per benchmark.  Every VM keeps the memory a benchmark
	-- allocated until its own collector gets round to it, and `tables`
	-- allocates 100k-entry arrays; run back to back with `reps` repetitions in
	-- a single process the suite reaches the VM's memory limit and dies with
	-- "not enough memory" (measured at 1 GB before, with the workload itself
	-- only ever holding one such array at a time).  A process per benchmark
	-- releases all of it between benchmarks, which is what makes the suite
	-- runnable at all; the timed runs are still in-process, which is what the
	-- numbers are for.
	local out = ""
	local rss
	for _, name in ipairs(defs.discover(dir)) do
		local cmd = platforms.commandline(p, exe, dir, OPT.n, OPT.reps, OPT.warmup, name)
		local rssFile = os.tmpname and os.tmpname()
		if OPT.mem and HAS_TIME then
			-- Through a shell: the platform command starts with VAR=value
			-- assignments, which /usr/bin/time would take as its own program name.
			cmd = "/usr/bin/time -f 'BENCHRSS=%M' -o " .. rssFile .. " /bin/sh -c '"
				.. cmd:gsub("'", "'\\''") .. "'"
		end
		local pipe = io.popen(cmd .. " 2>&1")
		if not pipe then
			FAILED[p.name] = "cannot spawn"
			return
		end
		out = out .. (pipe:read("*a") or "")
		pipe:close()
		if rssFile then
			local f = io.open(rssFile, "r")
			if f then
				local t = f:read("*a") or ""
				local v = tonumber(t:match("BENCHRSS=(%d+)"))
				if v and v > (rss or 0) then rss = v end
				f:close()
			end
			os.remove(rssFile)
		end
	end
	local recs = parse(out)
	if #recs == 0 then
		FAILED[p.name] = "no output" .. (out ~= "" and (": " .. out:gsub("%s+", " "):sub(1, 160)) or "")
		return
	end
	RESULTS[p.name] = RESULTS[p.name] or {}
	META[p.name] = { version = "?" }
	local byName = {}
	for _, r in ipairs(recs) do byName[r.name] = r end
	for _, name in ipairs(list) do
		local r = byName[name]
		if not r then
			r = { error = "benchmark not reached (earlier failure)" }
		end
		if r.best then r.best = tonumber(r.best) end
		if r.median then r.median = tonumber(r.median) end
		if r.warmup then r.warmup = tonumber(r.warmup) end
		RESULTS[p.name][name] = r
		if r.error then FAILED[name] = nil end
	end
	if rss then META[p.name].rss = rss end
	-- Keep the harness's reported identity if it said something useful.
	for line in out:gmatch("[^\n]*") do
		local v = line:match("^version\t(.*)$")
		if v then META[p.name].version = v break end
	end
end

local list = defs.discover(platforms.BENCH_DIR)
for _, p in ipairs(selected) do runPlatform(p, list) end

local live = {}
for _, p in ipairs(selected) do
	if RESULTS[p.name] then live[#live + 1] = p end
end

if #live == 0 then
	io.stderr:write("bench: no platform produced measurements\n")
	for _, p in ipairs(selected) do
		if FAILED[p.name] then
			io.stderr:write(string.format("  %-12s %s\n", p.name, FAILED[p.name]))
		end
	end
	os.exit(1)
end

-- ---------------------------------------------------------------- report

local NAME_W = 10
local COL_W = 22

print()
print(BOLD .. "lj benchmark suite" .. RESET
	.. DIM .. string.format("   n=%d  reps=%d  (best of the %d runs, µs clock, in-process)",
		OPT.n, OPT.reps, OPT.reps) .. RESET)
print()

local header = pad(BOLD .. "benchmark" .. RESET, NAME_W)
for _, p in ipairs(live) do
	local ver = META[p.name] and META[p.name].version or ""
	local tag = p.label
	if p.name == "lj" or p.name == "lj-int" then tag = sgr(36) .. tag .. RESET
	elseif p.name:match("^luajit") then tag = sgr(34) .. tag .. RESET
	else tag = sgr("38;5;24") .. tag .. RESET end
	header = header .. " │ " .. center(tag, COL_W)
end
print(header)
local rule = string.rep("─", NAME_W + 1)
for _ = 1, #live do rule = rule .. "┼" .. string.rep("─", COL_W + 2) end
print(DIM .. rule .. RESET)

local jsonRows = {}

for _, name in ipairs(list) do
	local row = pad(name, NAME_W)
	local best, baseline = nil, nil
	for _, p in ipairs(live) do
		local r = RESULTS[p.name][name]
		local t = r and r.best
		if t and (not best or t < best) then best = t end
		if OPT.baseline and p.name == OPT.baseline and t then baseline = t end
	end
	local ref = baseline or best
	local jsonRow = { name = name, platforms = {} }
	for _, p in ipairs(live) do
		local r = RESULTS[p.name][name] or {}
		local cell
		if not r.best then
			cell = sgr(31) .. center("n/a", COL_W) .. RESET
		else
			local t = r.best
			local suffix
			if t == ref then
				suffix = BOLD .. sgr(32) .. "1.00x" .. RESET
			elseif t > ref then
				local pct = (t - ref) * 100 / ref
				local x = string.format("%.2fx", t / ref)
				if t / ref >= 10 then x = string.format("%.0fx", t / ref) end
				suffix = grad(pct) .. x .. RESET
			else
				suffix = BOLD .. sgr(32) .. string.format("%.2fx", t / ref) .. RESET
			end
			cell = BOLD .. fmtms(t) .. RESET .. DIM .. "ms" .. RESET .. "  " .. suffix
			jsonRow.platforms[p.name] = { best = t, median = r.median }
		end
		row = row .. " │ " .. pad(cell, COL_W)
	end
	print(row)
	jsonRows[#jsonRows + 1] = jsonRow
end

-- A second table when --mem: peak RSS per platform, taken as the largest
-- single benchmark process rather than the suite (each benchmark runs in its own).
if OPT.mem then
	print()
	print(BOLD .. "peak RSS" .. RESET .. DIM .. "   (largest single benchmark process)" .. RESET)
	local row = pad("platform", NAME_W)
	for _, p in ipairs(live) do
		local rss = META[p.name] and META[p.name].rss
		row = row .. " │ " .. pad(rss and fmtrss(rss) or "n/a", COL_W)
	end
	print(row)
end

-- Errors: one line per platform that could not be measured at all.
local anyErr = false
for _, p in ipairs(selected) do
	if FAILED[p.name] then
		if not anyErr then
			print()
			print(BOLD .. sgr(31) .. "unavailable" .. RESET)
			anyErr = true
		end
		print(string.format("  %-12s %s", p.name, FAILED[p.name]))
	end
end

-- Result mismatches: the same benchmark must print the same thing everywhere.
print()
local mismatch = false
for _, name in ipairs(list) do
	local vals = {}
	for _, p in ipairs(live) do
		local r = RESULTS[p.name][name]
		if r and r.result then
			vals[r.result] = vals[r.result] or {}
			table.insert(vals[r.result], p.name)
		end
	end
	local n = 0
	for _ in pairs(vals) do n = n + 1 end
	if n > 1 then
		if not mismatch then
			print(BOLD .. sgr(31) .. "result mismatch" .. RESET
				.. DIM .. "  (the benchmark printed different values)" .. RESET)
			mismatch = true
		end
		for result, names in pairs(vals) do
			print(string.format("  %-10s %-28s %s", name, table.concat(names, " "), result))
		end
	end
end
if not mismatch then
	print(DIM .. "all platforms agreed on every benchmark's printed result" .. RESET)
end

if OPT.json then
	local f = io.open(OPT.json, "w")
	if f then
		local parts = { '{"n":' .. OPT.n .. ',"reps":' .. OPT.reps .. ',"rows":[' }
		for i, r in ipairs(jsonRows) do
			parts[#parts + 1] = (i > 1 and "," or "") .. '{"name":"' .. r.name .. '","platforms":{'
			local first = true
			for pname, v in pairs(r.platforms) do
				parts[#parts + 1] = (first and "" or ",") .. '"' .. pname .. '":{"best":'
					.. string.format("%.4f", v.best) .. ',"median":' .. string.format("%.4f", v.median) .. "}"
				first = false
			end
			parts[#parts + 1] = "}}"
		end
		parts[#parts + 1] = "]}"
		f:write(table.concat(parts))
		f:close()
		print()
		print(DIM .. "wrote " .. OPT.json .. RESET)
	end
end
