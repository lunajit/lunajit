-- bench — performance gate: per variant, target per_unit / base per_unit, worst
-- first, plus geomean and thresholds (status=ok pairs only; exempts excluded).
local catalog, json, M = require("bench.catalog"), require("bench.json"), {}
local function fail(msg) io.stderr:write("bench gate: " .. msg .. "\n") os.exit(2) end
local function list(v) local out = {} for x in tostring(v):gmatch("[^,%s]+") do out[#out + 1] = x end return out end
-- Exempt globs (`pre*suf`) match `case/variant` by prefix and, if present, suffix.
local function exempt(globs, id)
	for _, g in ipairs(globs) do
		local pre, suf = g:match("^([^%*]*)%*(.*)$")
		if not pre and id == g or pre and id:sub(1, #pre) == pre and (suf == "" or id:sub(-#suf) == suf) then return true end
	end return false
end
local FLAGS = { base = "s", target = "s", groups = "l", exempt = "l", ["max-geomean"] = "n", ["max-variant"] = "n", ["min-frac-under"] = "f" }
local function parseArgs(argv)
	local o, i = { base = "lua", target = "lj-int", groups = {}, exempt = {} }, 2
	local run = argv[1] or fail("needs a run JSON path")
	for j = #argv, 2, -1 do -- accept --flag=value as well as --flag value
		local k, v = argv[j]:match("^(%-%-[^=]+)=(.*)$"); if k then table.insert(argv, j + 1, v) argv[j] = k end
	end
	while i <= #argv do
		local a, flag = argv[i], argv[i]:match("^%-%-([^=]+)$")
		local kind = flag and FLAGS[flag]
		if a:sub(1, 2) ~= "--" then fail("unexpected argument " .. a)
		elseif flag == "only-portable51" then o.portable51 = true
		elseif not kind then fail("unknown option " .. a)
		else
			local v, key = argv[i + 1] or fail(a .. " needs a value"), flag:gsub("%-", "_")
			i = i + 1
			if kind == "n" then o[key] = tonumber(v) or fail(a .. " wants a number")
			elseif kind == "l" then o[key] = list(v)
			elseif kind == "f" then
				local frac, bound = v:match("^([%d%.]+):([%d%.]+)$")
				o.min_frac, o.min_bound = tonumber(frac), tonumber(bound)
				if not o.min_frac or not o.min_bound then fail(a .. " wants F:BOUND, e.g. 0.60:1.20") end
			else o[key] = v end
		end
		i = i + 1
	end
	o.run = run return o
end
local function compare(run, o)
	local cells, tiers, groups, rows = {}, {}, {}, {}
	for _, r in ipairs(run.results or {}) do
		cells[r.platform] = cells[r.platform] or {}
		cells[r.platform][r.case .. "\0" .. r.variant] = r
	end
	if not (cells[o.base] and cells[o.target]) then fail("run has no " .. o.base .. " or " .. o.target) end
	if o.portable51 then for _, c in ipairs((catalog.discover())) do tiers[c.id] = c.source_tier end end
	for _, g in ipairs(o.groups) do groups[g] = true end
	for key, b in pairs(cells[o.base]) do
		local t, id, variant = cells[o.target][key], key:match("^(.-)%z(.*)$")
		local ok = t and b.status == "ok" and t.status == "ok" and (b.per_unit or 0) > 0 and type(t.per_unit) == "number"
			and (#o.groups == 0 or groups[id:match("^([^/]+)")]) and (not o.portable51 or tiers[id] == "portable51")
		if ok then rows[#rows + 1] = { id = id, variant = variant, ratio = t.per_unit / b.per_unit, exempt = exempt(o.exempt, id .. "/" .. variant) } end
	end
	table.sort(rows, function(a, b) if a.exempt ~= b.exempt then return b.exempt end return a.ratio > b.ratio end)
	return rows
end
function M.main(argv)
	local o = parseArgs(argv)
	local run = json.decode(json.readFile(o.run) or fail("cannot read " .. o.run))
	local rows = compare(run, o)
	print(("\ngate %s  %s / %s  per_unit ratio, target/base (lower is better)"):format(tostring(run.run_id), o.target, o.base))
	local n, ne, logsum, under, over, worst = 0, 0, 0, 0, 0, 0
	for _, r in ipairs(rows) do
		print(("  %7.3f  %-40s %s%s"):format(r.ratio, r.id, r.variant, r.exempt and "  exempt" or ""))
		if r.exempt then ne = ne + 1 else
			n, logsum, under, over, worst = n + 1, logsum + math.log(r.ratio), under + (r.ratio <= (o.min_bound or 1.20) and 1 or 0), over + (r.ratio > 1.10 and 1 or 0), math.max(worst, r.ratio)
		end
	end
	if n == 0 then fail("no comparable variant for " .. o.target .. " / " .. o.base) end local gm = math.exp(logsum / n)
	print(("\n  geomean %.3f over %d variants, %d exempt\n  <= %.2f: %d (%.1f%%)   > 1.10: %d (%.1f%%)\n"):format(gm, n, ne, o.min_bound or 1.20, under, 100 * under / n, over, 100 * over / n))
	local bad = 0
	local function check(p, text) print("  " .. (p and "PASS" or "FAIL") .. "  " .. text) if not p then bad = bad + 1 end end
	if o.max_geomean then check(gm <= o.max_geomean, ("geomean %.3f <= %.3f"):format(gm, o.max_geomean)) end
	if o.max_variant then check(worst <= o.max_variant, ("worst variant %.3f <= %.3f"):format(worst, o.max_variant)) end
	if o.min_frac then check(under / n >= o.min_frac, ("%.1f%% of variants <= %.2f, needs %.0f%%"):format(100 * under / n, o.min_bound, 100 * o.min_frac)) end
	return bad == 0 and 0 or 1
end
return M
