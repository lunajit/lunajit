-- bench — the in-process measurement harness.
--
-- This file is executed *inside* each VM under test, because comparing them
-- requires a clock that all of them provide at useful resolution: os.clock()
-- is microsecond-resolution in lj, LuaJIT and PUC Lua, and its overhead is
-- nothing next to a benchmark body.
--
-- Protocol (all on stdout, one `key<TAB>value` per line, so any Lua can parse
-- it without a JSON dependency):
--
--   platform    <name>
--   version     <identity string>
--   bench       <benchmark name>
--   best        <ms, best of reps>
--   median      <ms, median of reps>
--   runs        <ms per rep, comma separated, in run order>
--   result      <what the benchmark printed on its last measured run>
--   warmup      <ms spent in all discarded warm-up runs>
--   error       <message>            (on failure; stops the file)
--
-- Configuration arrives in the BENCH_* environment rather than as script
-- arguments, because how a VM's `arg` is laid out depends on whether the
-- interpreter itself was named on the command line — LuaJIT drops the script
-- name, Lua 5.4 keeps it, and lj passes no arguments to the chunk at all.
-- Environment variables behave identically everywhere.  See platforms.lua for
-- the producer.

local defs = require("bench.defs")

local function env(name, default)
	local v = os.getenv and os.getenv(name)
	if v == nil or v == "" then return default end
	return v
end

local dir = env("BENCH_DIR", "src/benchmarks")
local platform = env("BENCH_PLATFORM", "unknown")
local n = tonumber(env("BENCH_N", "1")) or 1
local reps = tonumber(env("BENCH_REPS", "7")) or 7
local warmup = tonumber(env("BENCH_WARMUP", "1")) or 1

local clock = os.clock
local write = io.write

local function field(k, v)
	write(k, "\t", tostring(v), "\n")
end

--- Swallows a chunk's stdout so a benchmark's own `print` does not corrupt the
--- protocol, and gives the captured text back.
local function quiet(fn, ...)
	local saved = print
	local captured = {}
	print = function(...)
		local parts = {}
		for i = 1, select("#", ...) do
			parts[i] = tostring((select(i, ...)))
		end
		captured[#captured + 1] = table.concat(parts, "\t")
	end
	local ok, err = pcall(fn, ...)
	print = saved
	return ok, err, table.concat(captured, "\n")
end

--- A version string that works on all three families: LuaJIT exposes
--- jit.version, PUC Lua _VERSION, and lj's own `jit` table has neither.
local function version()
	if type(lj) == "table" and type(lj.version) == "string" then return "lj " .. lj.version end
	if type(jit) == "table" and type(jit.version) == "string" then return jit.version end
	if type(_VERSION) == "string" then return _VERSION end
	if _VERSION ~= nil then return tostring(_VERSION) end
	return "unknown"
end

field("platform", platform)
field("version", version())

local only = env("BENCH_ONLY", "")
for _, name in ipairs(defs.discover(dir)) do
	if only ~= "" and name ~= only then goto continue end
	field("bench", name)
	local src, serr = defs.source(dir, name)
	if not src then
		field("error", "cannot read: " .. tostring(serr))
		break
	end
	local chunk, cerr = load(src, "=" .. name)
	if not chunk then
		field("error", "load failed: " .. tostring(cerr))
		break
	end
	local run = chunk()
	-- n == 0 runs the body once in a cheap way is impossible; instead the
	-- correctness check below is n == 1 with output captured.
	local ok, err, out = quiet(run, n)
	if not ok then
		field("error", "run failed: " .. tostring(err))
		break
	end
	if out == "" then out = "(no output)" end
	field("result", out)

	-- Warm-up: JIT compilation of the hot paths happens here, and a warm-up
	-- that is itself measured would report the compiler, not the workload.
	-- BENCH_WARMUP controls how many discarded runs that takes.
	local warmupMs = 0
	local warmupOk = true
	if warmup > 0 then
		local t0 = clock()
		for _ = 1, warmup do
			local okw, errw = quiet(run, n)
			if not okw then
				field("error", "warm-up run failed: " .. tostring(errw))
				warmupOk = false
				break
			end
		end
		warmupMs = (clock() - t0) * 1000
	end
	field("warmup", string.format("%.4f", warmupMs))
	if not warmupOk then goto continue end

	local runs = {}
	for r = 1, reps do
		local s = clock()
		local oky, erry = quiet(run, n)
		local dt = (clock() - s) * 1000
		if not oky then
			field("error", "measured run failed: " .. tostring(erry))
			break
		end
		runs[r] = dt
	end
	local sorted = {}
	for i = 1, #runs do sorted[i] = runs[i] end
	table.sort(sorted)
	local parts = {}
	for i = 1, #runs do parts[i] = string.format("%.4f", runs[i]) end
	field("runs", table.concat(parts, ","))
	field("best", string.format("%.4f", sorted[1]))
	-- Lower median for an even count, so the value always comes from a run
	-- that actually happened rather than an average of two.
	field("median", string.format("%.4f", sorted[math.floor((#sorted + 1) / 2)]))
	::continue::
end
