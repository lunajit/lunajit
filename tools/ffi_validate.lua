#!/usr/bin/env lua
-- FFI validation loop.
--
--   1. `just build` and `just test` in the workspace (nonzero fails);
--   2. the FFI benchmark subset (`--only ffi/`) for lj and lj-int, recorded
--      with `--no-record`, compared against a baseline JSON;
--   3. one PASS/FAIL line per measured cell (case/variant/platform).
--
-- Run with the host Lua:
--
--   lua tools/ffi_validate.lua
--   lua tools/ffi_validate.lua benchmarks/target/baseline-ffi.json --skip-build
--   lde run tools/ffi_validate.lua
--
-- The script deliberately uses only Lua 5.1 APIs (the lde host is LuaJIT) and
-- has no module dependencies, so it works outside the test harness too.
--
-- The benchmark's `--no-record` mode writes nothing to benchmarks/web, so the
-- fresh numbers are parsed from the terminal report.  That report is the
-- documented per-unit view: median ms, best ms and per-unit cost per cell.

-- ---------------------------------------------------------------- arguments

local function usage()
	print([[
FFI validation loop.

usage: lua tools/ffi_validate.lua [baseline.json] [options]

  --baseline <path>   baseline run JSON (default benchmarks/target/baseline-ffi.json)
  --only <prefix>     benchmark case prefix; repeatable (default ffi/)
  --reps <n>          measured runs per cell (default 3)
  --warmup <n>        discarded warm-up runs per cell (default 1)
  --target-ms <ms>    calibration target per run (default 30)
  --tol-jit <frac>    allowed slowdown for lj JIT (default 0.18 = 18%)
  --tol-int <frac>    allowed slowdown for lj interpreter (default 0.40 = 40%)
  --skip-build        do not run `just build`
  --skip-fixture      do not build the native FFI fixture
  --skip-test         do not run `just test`
  --skip-bench        do not run the benchmark comparison
  -h, --help          this text

Exit status: 0 all checks pass, 1 a check failed, 2 bad invocation.
]])
end

local function shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function readFile(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local text = f:read("*a")
	f:close()
	return text
end

local function scriptRoot()
	local source = debug.getinfo(1, "S").source
	if source:sub(1, 1) == "@" then source = source:sub(2) end
	local parent = source:match("^(.*)[/\\]tools[/\\][^/\\]+$")
	if parent and parent ~= "" then return parent end
	return "."
end

local ROOT = scriptRoot()

local function fail(msg)
	io.stderr:write("ffi_validate: " .. msg .. "\n")
	os.exit(2)
end

local function parseArgs(argv)
	local opts = {
		baseline = "benchmarks/target/baseline-ffi.json",
		only = {},
		reps = 3,
		warmup = 1,
		target_ms = 30,
		tol_jit = 0.18,
		tol_int = 0.40,
		run_build = true,
		run_fixture = true,
		run_test = true,
		run_bench = true,
	}

	local function number(value, name)
		local n = tonumber(value)
		if not n then fail(name .. " expects a number, got " .. tostring(value)) end
		return n
	end

	local i = 1
	while i <= #argv do
		local arg = argv[i]
		if arg == "-h" or arg == "--help" then
			usage()
			os.exit(0)
		elseif arg == "--baseline" then
			i = i + 1
			if not argv[i] then fail("--baseline needs a path") end
			opts.baseline = argv[i]
		elseif arg == "--only" then
			i = i + 1
			if not argv[i] then fail("--only needs a prefix") end
			opts.only[#opts.only + 1] = argv[i]
		elseif arg == "--reps" then
			i = i + 1
			opts.reps = math.max(1, math.floor(number(argv[i], "--reps")))
		elseif arg == "--warmup" then
			i = i + 1
			opts.warmup = math.max(0, math.floor(number(argv[i], "--warmup")))
		elseif arg == "--target-ms" then
			i = i + 1
			opts.target_ms = number(argv[i], "--target-ms")
		elseif arg == "--tol-jit" then
			i = i + 1
			opts.tol_jit = number(argv[i], "--tol-jit")
		elseif arg == "--tol-int" then
			i = i + 1
			opts.tol_int = number(argv[i], "--tol-int")
		elseif arg == "--skip-build" then
			opts.run_build = false
		elseif arg == "--skip-fixture" then
			opts.run_fixture = false
		elseif arg == "--skip-test" then
			opts.run_test = false
		elseif arg == "--skip-bench" then
			opts.run_bench = false
		elseif arg:sub(1, 1) == "-" then
			fail("unknown option " .. arg .. " (try --help)")
		else
			opts.baseline = arg
		end
		i = i + 1
	end

	if #opts.only == 0 then opts.only[1] = "ffi/" end
	return opts
end

-- ---------------------------------------------------------------- JSON

local function jsonDecode(text)
	local pos = 1

	local function errorAt(msg)
		error("json: " .. msg .. " at byte " .. tostring(pos), 0)
	end

	local function skipSpace()
		while true do
			local c = text:sub(pos, pos)
			if c == " " or c == "\t" or c == "\n" or c == "\r" then
				pos = pos + 1
			else
				return
			end
		end
	end

	local function encodeUtf8(cp)
		if cp < 0x80 then return string.char(cp) end
		if cp < 0x800 then
			return string.char(0xC0 + math.floor(cp / 0x40), 0x80 + cp % 0x40)
		end
		if cp < 0x10000 then
			return string.char(0xE0 + math.floor(cp / 0x1000),
				0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
		end
		return string.char(0xF0 + math.floor(cp / 0x40000),
			0x80 + math.floor(cp / 0x1000) % 0x40,
			0x80 + math.floor(cp / 0x40) % 0x40, 0x80 + cp % 0x40)
	end

	local function parseString()
		pos = pos + 1
		local out = {}
		while true do
			local c = text:sub(pos, pos)
			if c == "" then errorAt("unterminated string") end
			if c == '"' then
				pos = pos + 1
				return table.concat(out)
			elseif c == "\\" then
				local esc = text:sub(pos + 1, pos + 1)
				pos = pos + 2
				if esc == '"' or esc == "\\" or esc == "/" then
					out[#out + 1] = esc
				elseif esc == "b" then out[#out + 1] = "\b"
				elseif esc == "f" then out[#out + 1] = "\f"
				elseif esc == "n" then out[#out + 1] = "\n"
				elseif esc == "r" then out[#out + 1] = "\r"
				elseif esc == "t" then out[#out + 1] = "\t"
				elseif esc == "u" then
					local hex = text:sub(pos, pos + 3)
					if not hex:match("^%x%x%x%x$") then errorAt("bad \\u escape") end
					out[#out + 1] = encodeUtf8(tonumber(hex, 16))
					pos = pos + 4
				else
					errorAt("bad escape \\" .. esc)
				end
			else
				out[#out + 1] = c
				pos = pos + 1
			end
		end
	end

	local parseValue

	local function parseNumber()
		local rest = text:sub(pos)
		local num = rest:match("^-?%d+%.?%d*[eE][-+]?%d+")
			or rest:match("^-?%d+%.?%d*")
		if not num then errorAt("malformed number") end
		pos = pos + #num
		return tonumber(num)
	end

	local function parseArray()
		pos = pos + 1
		local out = {}
		skipSpace()
		if text:sub(pos, pos) == "]" then pos = pos + 1; return out end
		while true do
			out[#out + 1] = parseValue()
			skipSpace()
			local c = text:sub(pos, pos)
			if c == "," then
				pos = pos + 1
			elseif c == "]" then
				pos = pos + 1
				return out
			else
				errorAt("expected , or ]")
			end
		end
	end

	local function parseObject()
		pos = pos + 1
		local out = {}
		skipSpace()
		if text:sub(pos, pos) == "}" then pos = pos + 1; return out end
		while true do
			skipSpace()
			if text:sub(pos, pos) ~= '"' then errorAt("expected an object key") end
			local key = parseString()
			skipSpace()
			if text:sub(pos, pos) ~= ":" then errorAt("expected :") end
			pos = pos + 1
			out[key] = parseValue()
			skipSpace()
			local c = text:sub(pos, pos)
			if c == "," then
				pos = pos + 1
			elseif c == "}" then
				pos = pos + 1
				return out
			else
				errorAt("expected , or }")
			end
		end
	end

	parseValue = function()
		skipSpace()
		local c = text:sub(pos, pos)
		if c == '"' then return parseString() end
		if c == "{" then return parseObject() end
		if c == "[" then return parseArray() end
		if c == "t" and text:sub(pos, pos + 3) == "true" then
			pos = pos + 4
			return true
		end
		if c == "f" and text:sub(pos, pos + 4) == "false" then
			pos = pos + 5
			return false
		end
		if c == "n" and text:sub(pos, pos + 3) == "null" then
			pos = pos + 4
			return nil
		end
		if c == "-" or c:match("%d") then return parseNumber() end
		errorAt("unexpected character " .. (c == "" and "<eof>" or ("'" .. c .. "'")))
	end

	local value = parseValue()
	skipSpace()
	if pos <= #text then errorAt("trailing data") end
	return value
end

-- ---------------------------------------------------------------- commands

local function runCapture(command)
	local base = os.tmpname()
	local outPath = base .. ".ffi_validate.out"
	local codePath = base .. ".ffi_validate.code"
	local shell = command
		.. " >" .. shq(outPath) .. " 2>&1; printf '%s' $? > " .. shq(codePath)
	os.execute(shell)
	local out = readFile(outPath) or ""
	local codeText = readFile(codePath) or ""
	local code = tonumber(codeText:match("%d+")) or 127
	os.remove(outPath)
	os.remove(codePath)
	os.remove(base)
	return code, out
end

local function runStep(label, command)
	print("== " .. label)
	local code, out = runCapture(command)
	io.write(out)
	if out ~= "" and out:sub(-1) ~= "\n" then io.write("\n") end
	return code
end

-- ---------------------------------------------------------------- benchmark

local BOLD, DIM, RESET = "\27[1m", "\27[2m", "\27[0m"
if os.getenv("NO_COLOR") ~= nil then BOLD, DIM, RESET = "", "", "" end

local function stripAnsi(text)
	return (text:gsub("\27%[[%d;]*m", ""))
end

--- Parses the terminal report printed by benchmarks/src/report.lua.  The
--- report groups by case, then variant, then one row per platform:
---
---     ffi/64bit  title
---       cast
---         platform      median       best     per unit   ratio  status
---         lj             37.235     37.029     9.309e-05   1.00x  ok
---
--- Returns rows and a keyed map (case|variant|platform).
local function parseBenchReport(text)
	local rows, byKey = {}, {}
	local caseId, variant

	for raw in (text .. "\n"):gmatch("(.-)\n") do
		local line = stripAnsi(raw)

		local id = line:match("^([%w_%-]+/[%w_%-/%.]+)")
		if id then
			caseId = id
			variant = nil
		elseif line:match("^  %S+%s*$") then
			variant = line:match("^  (%S+)%s*$")
		else
			local platform, median, best, perUnit, ratio, status =
				line:match("^    (%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s+(%S+)%s*$")
			if platform and caseId and variant
				and tonumber(median) and tonumber(perUnit) then
				local row = {
					case = caseId,
					variant = variant,
					platform = platform,
					median = tonumber(median),
					best = tonumber(best),
					per_unit = tonumber(perUnit),
					ratio = ratio,
					status = status,
				}
				rows[#rows + 1] = row
				byKey[caseId .. "|" .. variant .. "|" .. platform] = row
			end
		end
	end
	return rows, byKey
end

local function matchesOnly(caseId, prefixes)
	for _, prefix in ipairs(prefixes) do
		if caseId:sub(1, #prefix) == prefix then return true end
	end
	return false
end

local function benchCommand(opts)
	local parts = {
		"cd " .. shq(ROOT) .. " &&",
		"NO_COLOR=1",
		"lde -C ./benchmarks run --",
		"--platforms lj,lj-int",
		"--no-record",
		"--reps " .. tostring(opts.reps),
		"--warmup " .. tostring(opts.warmup),
		"--target-ms " .. tostring(opts.target_ms),
	}
	for _, prefix in ipairs(opts.only) do
		parts[#parts + 1] = "--only " .. shq(prefix)
	end
	return table.concat(parts, " ")
end

local function compareBenchmarks(opts)
	local baselinePath = opts.baseline
	if baselinePath:sub(1, 1) ~= "/" then
		baselinePath = ROOT .. "/" .. baselinePath
	end
	local text = readFile(baselinePath)
	if not text then
		fail("cannot read baseline " .. baselinePath)
	end
	local ok, baseline = pcall(jsonDecode, text)
	if not ok then
		fail("cannot parse baseline " .. baselinePath .. ": " .. tostring(baseline))
	end
	if type(baseline) ~= "table" or type(baseline.results) ~= "table" then
		fail("baseline has no results array: " .. baselinePath)
	end

	local command = benchCommand(opts)
	print("== FFI benchmark (" .. table.concat(opts.only, ",") .. ")")
	print(DIM .. command .. RESET)
	local code, report = runCapture(command)
	local rows, fresh = parseBenchReport(report)
	if code ~= 0 then
		io.write(report)
		fail("benchmark run failed (exit " .. tostring(code) .. ")")
	end
	if #rows == 0 then
		io.write(report)
		fail("benchmark report had no parseable rows")
	end

	local total, passed, failed = 0, 0, 0
	local missing = 0
	local failures = {}

	print(string.format("%-28s %-10s %-12s %-12s %-9s %s",
		"case/variant", "platform", "baseline", "fresh", "delta", "result"))
	for _, base in ipairs(baseline.results) do
		if type(base) == "table" and type(base.case) == "string"
			and type(base.variant) == "string"
			and matchesOnly(base.case, opts.only)
			and (base.platform == "lj" or base.platform == "lj-int")
			and (base.status == "ok" or base.status == "known-divergence")
			and type(base.per_unit) == "number" and base.per_unit > 0 then
			total = total + 1
			local key = base.case .. "|" .. base.variant .. "|" .. base.platform
			local row = fresh[key]
			local label = base.case .. "/" .. base.variant
			if not row then
				missing = missing + 1
				failed = failed + 1
				failures[#failures + 1] = label .. " " .. base.platform .. ": missing from fresh run"
				print(string.format("%-28s %-10s %-12s %-12s %-9s %s",
					label, base.platform,
					string.format("%.4g", base.per_unit), "-", "-", "FAIL"))
			else
				local tolerance = base.platform == "lj" and opts.tol_jit or opts.tol_int
				local delta = row.per_unit / base.per_unit - 1
				local pass = delta <= tolerance
				if pass then
					passed = passed + 1
				else
					failed = failed + 1
					failures[#failures + 1] = string.format(
						"%s %s: %.1f%% slower (limit %.1f%%)",
						label, base.platform, delta * 100, tolerance * 100)
				end
				print(string.format("%-28s %-10s %-12s %-12s %+8.1f%% %s",
					label, base.platform,
					string.format("%.4g", base.per_unit),
					string.format("%.4g", row.per_unit),
					delta * 100,
					pass and "PASS" or "FAIL"))
			end
		end
	end

	print()
	print(string.format("%sFFI validation: %d cells, %d pass, %d fail%s",
		(failed == 0 and BOLD or RESET), total, passed, failed, RESET))
	if failed > 0 then
		for _, reason in ipairs(failures) do
			io.stderr:write("FAIL " .. reason .. "\n")
		end
		if missing > 0 then
			io.stderr:write(string.format(
				"ffi_validate: %d baseline cell(s) had no fresh measurement\n", missing))
		end
		print(BOLD .. "RESULT: FAIL" .. RESET)
		return false
	end
	print(BOLD .. "RESULT: PASS" .. RESET)
	return true
end

-- ---------------------------------------------------------------- main

local opts = parseArgs({ ... })

if opts.run_build then
	local code = runStep("just build", "cd " .. shq(ROOT) .. " && just build")
	if code ~= 0 then
		io.stderr:write("ffi_validate: `just build` failed (exit " .. tostring(code) .. ")\n")
		os.exit(1)
	end
end

if opts.run_test and opts.run_fixture then
	local code = runStep("just ffi-fixture",
		"cd " .. shq(ROOT) .. " && just ffi-fixture")
	if code ~= 0 then
		io.stderr:write("ffi_validate: `just ffi-fixture` failed (exit "
			.. tostring(code) .. ")\n")
		os.exit(1)
	end
end

if opts.run_test then
	local code = runStep("just test", "cd " .. shq(ROOT) .. " && just test")
	if code ~= 0 then
		io.stderr:write("ffi_validate: `just test` failed (exit " .. tostring(code) .. ")\n")
		os.exit(1)
	end
end

if opts.run_bench then
	if not compareBenchmarks(opts) then os.exit(1) end
end

print()
print("FFI validation loop complete")
os.exit(0)
