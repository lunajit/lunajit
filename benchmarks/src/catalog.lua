-- bench — discover and validate case files.
--
-- Case files are pure data: they run under the host (LuaJIT / Lua 5.1) and
-- return one metadata table.  Loading is defensive: a broken case is reported
-- and skipped, never allowed to abort the catalog or a run.

local config = require("bench.config")
local probes = require("bench.probes")

local M = {}

local ID_PATTERN = "^[%w_%-]+/[%w_%-%.]+$"

local function shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function listFiles(dir)
	local out = {}
	local pipe = io.popen("find " .. shq(dir) .. " -type f -name '*.lua' 2>/dev/null | sort")
	if not pipe then return out end
	for line in pipe:lines() do
		if line ~= "" then out[#out + 1] = line end
	end
	pipe:close()
	return out
end

local function typeError(errors, path, msg)
	errors[#errors + 1] = path .. ": " .. msg
end

local function validateRequires(req, path, where, errors)
	if req == nil then return end
	if type(req) ~= "table" then
		typeError(errors, path, where .. " requires must be a list of strings")
		return
	end
	local function check(key)
		if type(key) ~= "string" then
			typeError(errors, path, where .. " requires keys must be strings")
		elseif not probes.KNOWN[key] then
			typeError(errors, path, where .. " requires unknown key '" .. key .. "'")
		end
	end
	if #req > 0 then
		for _, key in ipairs(req) do check(key) end
	else
		for key, value in pairs(req) do
			if value ~= false then check(key) end
		end
	end
end

local function validateOverrides(over, path, where, errors)
	if over == nil then return end
	if type(over) ~= "table" then
		typeError(errors, path, where .. " platforms must be a table")
		return
	end
	for pid, spec in pairs(over) do
		if type(pid) ~= "string" then
			typeError(errors, path, where .. " platforms keys must be strings")
		elseif not config.platform(pid) then
			typeError(errors, path, where .. " platforms '" .. pid .. "' is not a known platform id")
		elseif type(spec) ~= "table" then
			typeError(errors, path, where .. " platforms." .. pid .. " must be a table")
		else
			if spec.code ~= nil and type(spec.code) ~= "string" then
				typeError(errors, path, where .. " platforms." .. pid .. ".code must be a string")
			end
			if spec.setup ~= nil and type(spec.setup) ~= "string" then
				typeError(errors, path, where .. " platforms." .. pid .. ".setup must be a string")
			end
			if spec.reset ~= nil and type(spec.reset) ~= "string" then
				typeError(errors, path, where .. " platforms." .. pid .. ".reset must be a string")
			end
			validateRequires(spec.requires, path, where .. " platforms." .. pid, errors)
		end
	end
end

local function validateVariant(v, caseId, index, path, seen, errors)
	if type(v) ~= "table" then
		typeError(errors, path, "variant #" .. index .. " is not a table")
		return
	end
	if type(v.id) ~= "string" or v.id == "" then
		typeError(errors, path, "variant #" .. index .. " needs a non-empty string id")
		v.id = "variant-" .. index
	end
	if seen[v.id] then
		typeError(errors, path, "duplicate variant id '" .. v.id .. "' in " .. caseId)
	end
	seen[v.id] = true
	if type(v.code) ~= "string" or v.code == "" then
		typeError(errors, path, "variant '" .. v.id .. "' needs a code string")
	end
	if v.label ~= nil and type(v.label) ~= "string" then
		typeError(errors, path, "variant '" .. v.id .. "' label must be a string")
	end
	if v.setup ~= nil and type(v.setup) ~= "string" then
		typeError(errors, path, "variant '" .. v.id .. "' setup must be a string")
	end
	if v.reset ~= nil and type(v.reset) ~= "string" then
		typeError(errors, path, "variant '" .. v.id .. "' reset must be a string")
	end
	validateRequires(v.requires, path, "variant '" .. v.id .. "'", errors)
	validateOverrides(v.platforms, path, "variant '" .. v.id .. "'", errors)
end

--- Validates and normalizes one loaded case.  Returns the normalized case or
--- nil plus a list of messages.
local function normalize(raw, path, errors)
	local before = #errors
	if type(raw) ~= "table" then
		typeError(errors, path, "case file must return a table")
		return nil
	end
	local id = raw.id
	if type(id) ~= "string" or id == "" or not id:match(ID_PATTERN) then
		typeError(errors, path, "invalid id (expected group/name, e.g. tables/unpack)")
		return nil
	end
	if raw.version == nil then raw.version = 1 end
	if type(raw.version) ~= "number" or raw.version < 1 or raw.version % 1 ~= 0 then
		typeError(errors, path, "version must be a positive integer")
	end
	local unit = raw.unit or "iteration"
	if not config.UNITS[unit] then
		typeError(errors, path, "unknown unit '" .. tostring(unit) .. "'")
	end
	local sourceTier = raw.source_tier
	if sourceTier ~= nil and not config.SOURCE_TIERS[sourceTier] then
		typeError(errors, path, "unknown source_tier '" .. tostring(sourceTier) .. "'")
	end
	if raw.tags ~= nil then
		if type(raw.tags) ~= "table" then
			typeError(errors, path, "tags must be a list of strings")
		else
			for _, tag in ipairs(raw.tags) do
				if type(tag) ~= "string" then
					typeError(errors, path, "tags must be strings")
				end
			end
		end
	end
	if raw.group ~= nil and type(raw.group) ~= "string" then
		typeError(errors, path, "group must be a string")
	end
	if raw.title ~= nil and type(raw.title) ~= "string" then
		typeError(errors, path, "title must be a string")
	end
	if raw.units_per_n ~= nil and (type(raw.units_per_n) ~= "number" or raw.units_per_n <= 0) then
		typeError(errors, path, "units_per_n must be a positive number")
	end
	if raw.requires ~= nil then validateRequires(raw.requires, path, "case", errors) end
	validateOverrides(raw.platforms, path, "case", errors)
	if type(raw.setup) ~= "string" and raw.setup ~= nil then
		typeError(errors, path, "setup must be a string")
	end
	if type(raw.reset) ~= "string" and raw.reset ~= nil then
		typeError(errors, path, "reset must be a string")
	end
	if type(raw.variants) ~= "table" or #raw.variants == 0 then
		typeError(errors, path, "needs at least one variant")
		return nil
	end
	local seen = {}
	for i, v in ipairs(raw.variants) do
		validateVariant(v, id, i, path, seen, errors)
	end
	local defaultN = raw.default_n or config.DEFAULT_N
	if type(defaultN) ~= "number" or defaultN < 1 then
		typeError(errors, path, "default_n must be a positive number")
		defaultN = config.DEFAULT_N
	end
	local maxN = raw.max_n or config.DEFAULT_MAX_N
	if type(maxN) ~= "number" or maxN < defaultN then
		typeError(errors, path, "max_n must be a number >= default_n")
		maxN = config.DEFAULT_MAX_N
	end
	local target = raw.target_ms or config.DEFAULT_TARGET_MS
	if type(target) ~= "number" or target <= 0 then
		typeError(errors, path, "target_ms must be a positive number")
		target = config.DEFAULT_TARGET_MS
	end

	if #errors > before then return nil, errors end

	local case = {
		id = id,
		version = raw.version,
		group = raw.group or id:match("^([^/]+)") or "misc",
		tags = raw.tags or {},
		title = raw.title or id,
		question = raw.question,
		use_case = raw.use_case,
		source_tier = sourceTier,
		unit = unit,
		units_per_n = raw.units_per_n or 1,
		default_n = defaultN,
		target_ms = target,
		max_n = maxN,
		setup = raw.setup or "",
		reset = raw.reset,
		requires = raw.requires or {},
		platforms = raw.platforms,
		expect = raw.expect,
		known_divergence = raw.known_divergence,
		divergence_platforms = raw.divergence_platforms,
		conformance = raw.conformance,
		path = path,
		variants = {},
	}
	for i, v in ipairs(raw.variants) do
		case.variants[i] = {
			id = v.id,
			label = v.label or v.id,
			code = v.code,
			setup = v.setup,
			reset = v.reset,
			requires = v.requires,
			platforms = v.platforms,
			conformance = v.conformance,
			known_divergence = v.known_divergence,
			divergence_platforms = v.divergence_platforms,
			expect = v.expect,
			default_n = v.default_n,
			max_n = v.max_n,
			target_ms = v.target_ms,
		}
	end
	return case
end

--- Discovers cases below `config.CASES_DIR`.  Returns cases (sorted by id)
--- and a list of error strings.
function M.discover()
	local cases, errors, seen = {}, {}, {}
	local dir = config.CASES_DIR
	local files = listFiles(dir)
	for _, path in ipairs(files) do
		local chunk, loadErr = loadfile(path)
		if not chunk then
			errors[#errors + 1] = path .. ": " .. tostring(loadErr)
		else
			local ok, raw = pcall(chunk)
			if not ok then
				errors[#errors + 1] = path .. ": " .. tostring(raw)
			else
				local case = normalize(raw, path, errors)
				if case then
					if seen[case.id] then
						errors[#errors + 1] = path .. ": duplicate case id '" .. case.id .. "'"
					else
						seen[case.id] = true
						cases[#cases + 1] = case
					end
				end
			end
		end
	end
	table.sort(cases, function(a, b) return a.id < b.id end)
	return cases, errors
end

--- Filtering for --only and --quick.
--- `only` is a list of prefixes: an entry matches a case id exactly, as a
--- directory prefix (`tables` matches `tables/*`), or as a plain prefix.
function M.filter(cases, only, quick)
	local selected = {}
	for _, case in ipairs(cases) do
		local match = (only == nil or #only == 0)
		if not match then
			for _, p in ipairs(only) do
				if case.id == p or case.id:sub(1, #p + 1) == p .. "/" or case.id:sub(1, #p) == p then
					match = true
					break
				end
			end
		end
		if match and quick then
			local isQuick = false
			for _, tag in ipairs(case.tags) do
				if tag == "quick" or tag == "smoke" then isQuick = true break end
			end
			match = isQuick
		end
		if match then selected[#selected + 1] = case end
	end
	return selected
end

--- Resolves a per-platform override.  Exact platform id wins; otherwise the
--- base kind (lj-int -> lj, luajit-int -> luajit) is used.
function M.platformOverride(map, platformId, kind)
	if type(map) ~= "table" then return nil end
	if map[platformId] ~= nil then return map[platformId] end
	if kind and map[kind] ~= nil then return map[kind] end
	return nil
end

local function jsonSafe(value)
	local t = type(value)
	if t == "function" or t == "thread" or t == "userdata" then return nil end
	if t ~= "table" then return value end
	local out = {}
	for k, v in pairs(value) do
		if type(k) == "number" or type(k) == "string" then
			local sv = jsonSafe(v)
			if sv ~= nil then out[k] = sv end
		end
	end
	return out
end

--- JSON-ready catalog metadata including code strings.
function M.metadata(cases)
	local list = {}
	for _, case in ipairs(cases) do
		local copy = jsonSafe(case)
		copy.path = nil
		list[#list + 1] = copy
	end
	return list
end

return M
