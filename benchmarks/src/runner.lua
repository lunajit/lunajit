-- bench — the runner: probe, calibrate, warm up, measure, and record.
--
-- One self-contained child process per (case, variant, platform) cell.  A
-- broken cell is a status on that row; it never aborts the run.  The runner is
-- host code (LuaJIT / Lua 5.1), never executed inside a measured child.

local config = require("bench.config")
local platforms = require("bench.platforms")
local catalog = require("bench.catalog")
local template = require("bench.template")
local stats = require("bench.stats")
local perf = require("bench.perf")
local static = require("bench.static")
local probes = require("bench.probes")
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

local function mkdirp(dir)
	os.execute("mkdir -p " .. shq(dir))
end

local function captureSimple(cmd)
	local pipe = io.popen(cmd .. " 2>/dev/null")
	if not pipe then return "" end
	local out = pipe:read("*a") or ""
	pipe:close()
	return (out:gsub("%s+$", ""))
end

local function nowIso()
	return os.date("!%Y-%m-%dT%H:%M:%SZ")
end

local function nowCompact()
	return os.date("!%Y%m%dT%H%M%SZ")
end

local function hash(s)
	local h = 5381
	for i = 1, #s do
		h = (h * 33 + s:byte(i)) % 4294967296
	end
	return string.format("%08x", h)
end

--- Runs a shell command with stdout/stderr/exit captured separately.
local function runCapture(command, tmpdir, tag, timeout_s)
	local out = tmpdir .. "/" .. tag .. ".out"
	local err = tmpdir .. "/" .. tag .. ".err"
	local code = tmpdir .. "/" .. tag .. ".code"
	local full = platforms.timeoutPrefix(timeout_s) .. command
		.. " >" .. shq(out) .. " 2>" .. shq(err)
		.. "; printf '%s' $? > " .. shq(code)
	local pipe = io.popen(full)
	if not pipe then return "", "cannot spawn", 127 end
	pipe:close()
	local stdout = readFile(out) or ""
	local stderr = readFile(err) or ""
	local status = tonumber((readFile(code) or ""):match("^%s*(%d+)")) or 127
	os.remove(out)
	os.remove(err)
	os.remove(code)
	return stdout, stderr, status
end

local function parseProtocol(text)
	local rec = { samples = {}, results = {}, notes = {} }
	for line in (text or ""):gmatch("[^\n]+") do
		local key, value = line:match("^(%u+)\t(.*)$")
		if key == "SAMPLE" then
			local sample = tonumber(value)
			if sample == nil then
				rec.badSample = true
			else
				rec.samples[#rec.samples + 1] = sample
			end
		elseif key == "RESULT" then
			rec.results[#rec.results + 1] = value
		elseif key == "WARMUP" then
			rec.warmup = tonumber(value)
		elseif key == "ERROR" then
			rec.error = value
		elseif key == "LOADED" then
			rec.loaded = true
		end
	end
	return rec
end

local function syntaxError(stderr, err)
	local text = ((stderr or "") .. "\n" .. (err or "")):lower()
	return text:find("syntax error", 1, true) ~= nil
		or text:find("unexpected symbol", 1, true) ~= nil
		or text:find("unexpected token", 1, true) ~= nil
		or text:find("near '", 1, true) ~= nil
		or text:find("malformed", 1, true) ~= nil
end

local function emptyStatic()
	return {
		bytecode_ops = json.null,
		bytecode_bytes = json.null,
		mcode_insns = json.null,
		mcode_bytes = json.null,
	}
end

local function nullRow(case, variant, platformId, status, note)
	local notes = {}
	if note then notes[1] = note end
	return {
		case = case.id,
		case_version = case.version,
		variant = variant.id,
		platform = platformId,
		status = status,
		unit = case.unit,
		n = json.null,
		units = json.null,
		samples_ms = {},
		time_ms = json.null,
		per_unit = json.null,
		perf = json.null,
		static = emptyStatic(),
		result = json.null,
		notes = notes,
	}
end

--- Effective per-cell configuration.  Precedence:
---   variant platform override > variant > case platform override > case
local function resolveCell(case, variant, platformId, kind)
	local caseOver = catalog.platformOverride(case.platforms, platformId, kind) or {}
	local varOver = catalog.platformOverride(variant.platforms, platformId, kind) or {}
	local setup = varOver.setup or variant.setup or caseOver.setup or case.setup or ""
	local code = varOver.code or variant.code or caseOver.code or ""
	local reset = varOver.reset or variant.reset or caseOver.reset or case.reset

	local req, seen = {}, {}
	local function add(list)
		if type(list) ~= "table" then return end
		if #list > 0 then
			for _, key in ipairs(list) do
				if not seen[key] then seen[key] = true req[#req + 1] = key end
			end
		else
			for key, value in pairs(list) do
				if value and not seen[key] then seen[key] = true req[#req + 1] = key end
			end
		end
	end
	add(case.requires)
	add(caseOver.requires)
	add(variant.requires)
	add(varOver.requires)
	table.sort(req)
	return setup, code, reset, req
end

local function expectFor(case, variant, platformId, kind)
	if variant.expect ~= nil then return variant.expect end
	if case.expect ~= nil then return case.expect end
	return nil
end

local function divergenceFor(case, variant)
	return variant.known_divergence or case.known_divergence
end

--- A divergence annotation may name the platform kind(s) it applies to.  For
--- example lj's compound-target evaluation bug does not taint the LuaJIT row of
--- the same conformance case.
local function divergenceApplies(case, variant, platformId, platform)
	local divergence = divergenceFor(case, variant)
	if not divergence then return nil end
	local only = variant.divergence_platforms or case.divergence_platforms
	if not only then return divergence end
	for _, id in ipairs(only) do
		if platformId == id or (platform and platform.kind == id) then return divergence end
	end
	return nil
end

--- Builds the target dir native fixture once per run when its source exists.
local function buildNative(run)
	local built = false
	if not config.exists(config.FFI_SOURCE) then return false end
	mkdirp(config.TARGET_DIR)
	local cc = os.getenv and os.getenv("CC") or "cc"
	local probe = os.execute("command -v " .. shq(cc) .. " >/dev/null 2>&1")
	if not (probe == true or probe == 0) then
		run.warnings[#run.warnings + 1] = "bench_ffi.c present but no C compiler (" .. cc .. ")"
		return false
	end
	local cmd = shq(cc) .. " -O2 -shared -fPIC -o " .. shq(config.FFI_LIB)
		.. " " .. shq(config.FFI_SOURCE) .. " -lm"
	local ok = os.execute(cmd .. " >/dev/null 2>&1")
	built = (ok == true or ok == 0) and config.exists(config.FFI_LIB)
	if not built then
		run.warnings[#run.warnings + 1] = "could not build benchmarks/target/bench_ffi.so"
	end
	return built
end

local function gitInfo()
	local root = config.REPO_ROOT
	local head = captureSimple("git -C " .. shq(root) .. " rev-parse HEAD")
	local short = captureSimple("git -C " .. shq(root) .. " rev-parse --short HEAD")
	local branch = captureSimple("git -C " .. shq(root) .. " rev-parse --abbrev-ref HEAD")
	local dirty = captureSimple("git -C " .. shq(root) .. " status --porcelain")
	return {
		commit = head ~= "" and head or json.null,
		short = short ~= "" and short or json.null,
		branch = branch ~= "" and branch or json.null,
		dirty = dirty ~= "",
	}
end

local function hostInfo()
	local cpu = ""
	local f = io.open("/proc/cpuinfo", "rb")
	if f then
		for line in f:lines() do
			local model = line:match("^model name%s*:%s*(.+)$")
			if model then cpu = model:gsub("%s+$", "") break end
		end
		f:close()
	end
	local host = {
		os = captureSimple("uname -s"),
		arch = captureSimple("uname -m"),
		kernel = captureSimple("uname -r"),
		cpu = cpu ~= "" and cpu or json.null,
		nproc = captureSimple("nproc"),
	}
	host.lua = _VERSION or "unknown"
	if type(jit) == "table" and jit.version then host.luajit = jit.version end
	return host
end

local function probePlatforms(resolvedList, tmpdir, run)
	local script = tmpdir .. "/probes.lua"
	local ok, err = writeFile(script, probes.source())
	if not ok then
		run.warnings[#run.warnings + 1] = "cannot write probe script: " .. tostring(err)
		return {}
	end
	local result = {}
	for _, platform in ipairs(resolvedList) do
		local env = {
			LUA_PATH = "",
			LUA_CPATH = "",
			BENCH_ROOT = config.REPO_ROOT,
			BENCH_PLATFORM = platform.id,
		}
		if config.exists(config.FFI_LIB) then env.BENCH_FFI_LIB = config.FFI_LIB end
		for k, v in pairs(platform.env or {}) do env[k] = v end
		local cmd = platforms.command(platform, script, env)
		local stdout, stderr, status = runCapture(cmd, tmpdir, "probe-" .. hash(platform.id), 60)
		local features, info, malformed = probes.parse(stdout)
		result[platform.id] = {
			features = features,
			info = info,
			ok = status == 0 and next(features) ~= nil,
			stderr = status ~= 0 and (stderr or ""):sub(1, 400) or nil,
			malformed = malformed,
		}
	end
	return result
end

local function childEnv(platform, mode, n, reps, warmup, ffiBuilt)
	local env = {
		BENCH_ROOT = config.REPO_ROOT,
		BENCH_PLATFORM = platform.id,
		BENCH_MODE = mode,
		BENCH_N = tostring(n or 1),
		BENCH_REPS = tostring(reps or 1),
		BENCH_WARMUP = tostring(warmup or 0),
		LUA_PATH = "",
		LUA_CPATH = "",
	}
	if ffiBuilt then env.BENCH_FFI_LIB = config.FFI_LIB end
	for k, v in pairs(platform.env or {}) do env[k] = v end
	return env
end

local function distinctResults(results)
	local seen, count, first = {}, 0, nil
	for _, r in ipairs(results) do
		if not seen[r] then
			seen[r] = true
			count = count + 1
			first = first or r
		end
	end
	return count, first
end

-- ---------------------------------------------------------------- measuring

local function calibrate(cell, parsedOpts)
	local target = cell.target_ms
	local n = math.floor(cell.default_n or cell.case.default_n)
	local maxn = math.floor(cell.max_n or cell.case.max_n)
	local lastSample
	for _ = 1, 24 do
		local env = cell.env("calibrate", n, 1, 0)
		local cmd = platforms.command(cell.platform, cell.script, env)
		local stdout, stderr, status = runCapture(cmd, cell.tmpdir,
			"cal-" .. cell.tag .. "-" .. tostring(n), parsedOpts.timeout_s)
		local rec = parseProtocol(stdout)
		if status == 124 or status == 137 then
			return nil, "timeout", "calibration exceeded " .. parsedOpts.timeout_s .. "s"
		end
		if rec.error then
			if syntaxError(stderr, rec.error) then return nil, "unsupported-syntax", rec.error end
			return nil, "crash", rec.error
		end
		local sample = rec.samples[1]
		if rec.badSample then return nil, "invalid-metric", "malformed SAMPLE record" end
		if sample == nil then
			if syntaxError(stderr, nil) then
				return nil, "unsupported-syntax", (stderr or ""):gsub("%s+", " "):sub(1, 200)
			end
			return nil, "crash", "no SAMPLE from calibration" ..
				((stderr or ""):gsub("%s+", " "):sub(1, 160))
		end
		if sample ~= sample then return nil, "invalid-metric", "NaN sample" end
		lastSample = sample
		if sample >= target or n >= maxn then break end
		n = math.min(maxn, n * 2)
	end
	if lastSample == nil then return nil, "invalid-metric", "calibration produced no sample" end
	return n
end

local function measure(cell, n, parsedOpts)
	local env = cell.env("measure", n, parsedOpts.reps, parsedOpts.warmup)
	local cmd = platforms.command(cell.platform, cell.script, env)
	local stdout, stderr, status = runCapture(cmd, cell.tmpdir, "meas-" .. cell.tag,
		parsedOpts.timeout_s)
	local rec = parseProtocol(stdout)
	if rec.badSample then return nil, "invalid-metric", "malformed SAMPLE record" end
	if status == 124 or status == 137 then return nil, "timeout", "measured child exceeded " .. parsedOpts.timeout_s .. "s" end
	if rec.error then
		if syntaxError(stderr, rec.error) then return nil, "unsupported-syntax", rec.error end
		return nil, "crash", rec.error
	end
	if #rec.samples == 0 then
		if syntaxError(stderr, nil) then
			return nil, "unsupported-syntax", (stderr or ""):gsub("%s+", " "):sub(1, 240)
		end
		return nil, "crash", "no samples" .. ((stderr or "") ~= "" and
			(": " .. (stderr or ""):gsub("%s+", " "):sub(1, 200)) or "")
	end
	for i, s in ipairs(rec.samples) do
		if type(s) ~= "number" or s ~= s or s < 0 then
			return nil, "invalid-metric", "sample #" .. i .. " is not a valid duration"
		end
	end
	if #rec.samples < parsedOpts.reps then
		return nil, "crash", "only " .. #rec.samples .. " of " .. parsedOpts.reps .. " samples arrived"
	end
	if #rec.results ~= #rec.samples then
		return nil, "invalid-metric", "missing RESULT records (" .. #rec.results
			.. " for " .. #rec.samples .. " samples)"
	end
	local count = distinctResults(rec.results)
	if count > 1 then
		return nil, "result-mismatch", "RESULT differed between samples"
	end
	return rec, nil, nil
end

local function measurePerf(cell, n, parsedOpts, baseline, units)
	if not perf.available() then return nil, perf.reason() end
	local perfOut = cell.tmpdir .. "/perf-" .. cell.tag .. ".csv"
	local env = cell.env("measure", n, 1, parsedOpts.warmup)
	local cmd = platforms.command(cell.platform, cell.script, env)
	local wrapped = perf.wrap(cmd, perfOut)
	if not wrapped then return nil, perf.reason() end
	local _, stderr, status = runCapture(wrapped, cell.tmpdir, "perfrun-" .. cell.tag,
		parsedOpts.timeout_s)
	local text = readFile(perfOut) or ""
	os.remove(perfOut)
	local counts = perf.parse(text)
	if status ~= 0 and counts.instructions == nil then
		return nil, (stderr or ""):gsub("%s+", " "):sub(1, 200)
	end
	if counts.instructions == nil and counts.cycles == nil then
		return nil, "perf produced no counters"
	end
	local baseInstr = baseline and baseline.instructions or 0
	local baseCycles = baseline and baseline.cycles or 0
	local net = counts.instructions and math.max(0, counts.instructions - baseInstr) or nil
	local netCycles = counts.cycles and math.max(0, counts.cycles - baseCycles) or nil
	units = units or 1
	return {
		instructions = counts.instructions or json.null,
		cycles = counts.cycles or json.null,
		baseline_instructions = baseline and baseline.instructions or json.null,
		baseline_cycles = baseline and baseline.cycles or json.null,
		instructions_per_unit = net and (net / units) or json.null,
		cycles_per_unit = netCycles and (netCycles / units) or json.null,
	}
end

local function perfBaseline(platform, script, tmpdir, parsedOpts)
	local perfOut = tmpdir .. "/perf-noop-" .. hash(platform.id) .. ".csv"
	local env = childEnv(platform, "noop", 1, 1, 0, config.exists(config.FFI_LIB))
	local cmd = platforms.command(platform, script, env)
	local wrapped = perf.wrap(cmd, perfOut)
	if not wrapped then return nil end
	runCapture(wrapped, tmpdir, "perfnoop-" .. hash(platform.id), 60)
	local text = readFile(perfOut) or ""
	os.remove(perfOut)
	return perf.parse(text)
end

-- ---------------------------------------------------------------- entry

--- opts: { cases, platformIds, reps, warmup, target_ms, perf, static,
---         timeout_s, run_id, quick, only }
function M.execute(opts)
	local started = nowIso()
	local run = {
		schema = 1,
		run_id = opts.run_id or (nowCompact() .. "-" .. string.format("%04x", math.random(0, 65535))),
		started_at = started,
		finished_at = json.null,
		git = gitInfo(),
		host = hostInfo(),
		config = {
			reps = opts.reps,
			warmup = opts.warmup,
			target_ms = opts.target_ms or json.null,
			perf = opts.perf and true or false,
			static = opts.static and true or false,
			quick = opts.quick and true or false,
			only = opts.only or {},
			timeout_s = opts.timeout_s,
			platforms = opts.platformIds,
		},
		platforms = {},
		warnings = {},
		results = {},
	}
	local tmpdir = config.TARGET_DIR .. "/run-" .. run.run_id .. "-" ..
		string.format("%06x", math.random(0, 0xffffff))
	mkdirp(tmpdir)

	local ffiBuilt = buildNative(run)
	if not ffiBuilt and config.exists(config.FFI_LIB) then ffiBuilt = true end

	-- Resolve platforms, keeping unavailable ones visible in the metadata.
	local resolvedList, resolvedById, unavailable = {}, {}, {}
	for _, id in ipairs(opts.platformIds) do
		local def = platforms.byId(id)
		if not def then
			run.warnings[#run.warnings + 1] = "unknown platform id '" .. tostring(id) .. "'"
		else
			local resolved, why = platforms.resolve(def)
			if resolved then
				resolvedList[#resolvedList + 1] = resolved
				resolvedById[id] = resolved
				run.platforms[#run.platforms + 1] = {
					id = id,
					label = resolved.label,
					kind = resolved.kind,
					status = "available",
					exe = resolved.exe,
				}
			else
				unavailable[id] = why
				run.platforms[#run.platforms + 1] = {
					id = id,
					label = def.label,
					kind = def.kind,
					status = "unavailable",
					reason = why,
				}
			end
		end
	end

	local probeData = probePlatforms(resolvedList, tmpdir, run)
	for _, entry in ipairs(run.platforms) do
		local probe = probeData[entry.id]
		if probe then
			entry.features = probe.features
			entry.info = probe.info
			entry.probe_ok = probe.ok
			if not probe.ok then
				entry.status = "probe-failed"
				entry.reason = probe.stderr or "probe produced no output"
				run.warnings[#run.warnings + 1] = "probe failed for " .. entry.id .. ": " .. tostring(entry.reason)
			end
		end
	end

	local staticCtx = { tmpdir = tmpdir }
	local staticCache = {}
	local perfRequested = opts.perf and perf.available()
	if opts.perf and not perfRequested then
		run.warnings[#run.warnings + 1] = "perf unavailable: " .. tostring(perf.reason())
	end
	local baselines = {}

	local function makeCell(case, variant, platform)
		local setup, code, reset, req = resolveCell(case, variant, platform.id, platform.kind)
		local script = tmpdir .. "/child-" .. hash(case.id .. "\0" .. variant.id .. "\0" .. platform.id) .. ".lua"
		local ok, err = writeFile(script, template.child({ setup = setup, code = code, reset = reset }))
		if not ok then return nil, "cannot write child: " .. tostring(err) end
		local tag = hash(case.id .. "\0" .. variant.id .. "\0" .. platform.id)
		local cell = {
			case = case,
			variant = variant,
			platform = platform,
			script = script,
			tag = tag,
			tmpdir = tmpdir,
			target_ms = variant.target_ms or opts.target_ms or case.target_ms,
			default_n = variant.default_n or case.default_n,
			max_n = variant.max_n or case.max_n,
			units = json.null,
			env = function(mode, n, reps, warmup)
				return childEnv(platform, mode, n, reps, warmup, ffiBuilt)
			end,
		}
		return cell, nil, req, setup, code, reset
	end

	for _, case in ipairs(opts.cases) do
		for _, variant in ipairs(case.variants) do
			for _, id in ipairs(opts.platformIds) do
				local platform = resolvedById[id]
				if not platform then
					run.results[#run.results + 1] = nullRow(case, variant, id,
						"unsupported-platform", unavailable[id] or "platform unavailable")
				else
					local cell, err, req, setup, code, reset = makeCell(case, variant, platform)
					if not cell then
						run.results[#run.results + 1] = nullRow(case, variant, id, "crash", err)
					else
						local probe = probeData[id]
						local features = probe and probe.features or {}
						local supported, missing = probes.evaluate(req, features)
						if not supported then
							run.results[#run.results + 1] = nullRow(case, variant, id,
								"unsupported-feature", "missing: " .. table.concat(missing, ", "))
						else
							local row = {
								case = case.id,
								case_version = case.version,
								variant = variant.id,
								platform = id,
								status = "ok",
								unit = case.unit,
								n = json.null,
								units = json.null,
								samples_ms = {},
								time_ms = json.null,
								per_unit = json.null,
								perf = json.null,
								static = emptyStatic(),
								result = json.null,
								notes = {},
							}
							if opts.static then
								-- Bytecode is a property of the body and the
								-- compiler, so lj/lj-int and luajit/luajit-int
								-- share one analysis.
								local body = template.body(setup, code)
								local cacheKey = platform.kind .. "\0" .. body
								local cached = staticCache[cacheKey]
								if not cached then
									local s, note = static.measure(platform, body, staticCtx)
									cached = { s = s or emptyStatic(), note = note }
									staticCache[cacheKey] = cached
								end
								row.static = cached.s
								if cached.note then row.notes[#row.notes + 1] = "static: " .. cached.note end
							end

							local n, status, detail = calibrate(cell, opts)
							if not n then
								row.status = status
								row.notes[#row.notes + 1] = detail or "calibration failed"
							else
								local rec, mstatus, mdetail = measure(cell, n, opts)
								if not rec then
									row.status = mstatus
									row.notes[#row.notes + 1] = mdetail or "measurement failed"
									row.n = n
								else
									local units = n * (case.units_per_n or 1)
									row.n = n
									row.units = units
									row.samples_ms = rec.samples
									row.time_ms = stats.summarize(rec.samples)
									if row.time_ms and row.time_ms.median then
										row.per_unit = row.time_ms.median / units
									end
									-- 0.05 ns/unit is below a plausible clock resolution for the
									-- calibrated loop lengths.  A zero/near-zero row is a bad
									-- measurement (often an interpreter miscompile), not a win.
									if row.per_unit and row.per_unit < 5e-8 then
										row.status = "invalid-metric"
										row.notes[#row.notes + 1] =
											"implausible per-unit time (<0.05 ns); check the runtime result"
									end
									if rec.results[1] ~= nil then
										row.result = rec.results[1]
									end
									if rec.warmup then
										row.notes[#row.notes + 1] = string.format("warmup %.3f ms", rec.warmup)
									end
									if perfRequested and row.status == "ok" then
										local base = baselines[id]
										if base == nil then
											local noopScript = tmpdir .. "/noop-" .. hash(id) .. ".lua"
											writeFile(noopScript, template.child({ setup = "", code = "" }))
											base = perfBaseline(platform, noopScript, tmpdir, opts) or false
											baselines[id] = base
										end
										local p, perr = measurePerf(cell, n, opts, base or nil, units)
										if p then
											row.perf = p
											row.notes[#row.notes + 1] =
												"perf: whole child process (setup + warm-up + 1 sample)"
										else
											row.perf = json.null
											row.notes[#row.notes + 1] = "perf: " .. tostring(perr)
										end
									end
								end
							end
							run.results[#run.results + 1] = row
						end
					end
				end
			end
		end
	end

	-- Result policy: CONTRACT.md requires every RESULT within one child to be
	-- identical (checked per child in `measure`).  Across platforms the
	-- calibrated `n` differs, so a checksum that depends on n legitimately
	-- differs too; only an explicit per-platform `expect` is compared here.
	local caseById = {}
	for _, case in ipairs(opts.cases) do caseById[case.id] = case end

	-- Explicit expectations: expect = value, { platform = value }, or
	-- { tolerance = n }.  A declared known_divergence labels a failing row but
	-- does not suppress it.
	for _, row in ipairs(run.results) do
		if row.status == "ok" then
			local case = caseById[row.case]
			local variant
			for _, v in ipairs(case.variants) do
				if v.id == row.variant then variant = v break end
			end
			local divergence = divergenceApplies(case, variant, row.platform,
				resolvedById[row.platform])
			if divergence then
				row.notes[#row.notes + 1] = "known divergence: " .. tostring(divergence)
				row.status = "known-divergence"
			end
			local expect = expectFor(case, variant, row.platform,
				resolvedById[row.platform] and resolvedById[row.platform].kind)
			if expect ~= nil and row.result ~= nil and not json.isnull(row.result) then
				local want, tolerance
				if type(expect) == "table" then
					if expect.tolerance ~= nil then
						tolerance = expect.tolerance
						want = expect.value
					else
						want = expect[row.platform]
						if want == nil and resolvedById[row.platform] then
							want = expect[resolvedById[row.platform].kind]
						end
					end
				else
					want = expect
				end
				if want ~= nil then
					local ok
					if tolerance and tonumber(want) and tonumber(row.result) then
						ok = math.abs(tonumber(row.result) - tonumber(want)) <= tolerance
					else
						ok = tostring(want) == tostring(row.result)
					end
					if not ok then
						row.status = divergence and "known-divergence" or "semantic-mismatch"
						row.notes[#row.notes + 1] = "expected " .. tostring(want)
							.. ", got " .. tostring(row.result)
					end
				end
			end
		end
	end

	run.finished_at = nowIso()
	os.execute("rm -rf " .. shq(tmpdir))
	return run
end

--- Builds the machine-readable platform metadata list without running cells.
function M.dryPlatforms(ids)
	local list = {}
	for _, id in ipairs(ids) do
		local def = platforms.byId(id)
		if def then
			local resolved, why = platforms.resolve(def)
			list[#list + 1] = {
				id = id,
				label = def.label,
				kind = def.kind,
				status = resolved and "available" or "unavailable",
				exe = resolved and resolved.exe or json.null,
				reason = why,
			}
		end
	end
	return list
end

return M
