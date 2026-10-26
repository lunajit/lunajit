-- bench — terminal report, grouped by case.
--
-- Numbers are per-unit milliseconds, which is the only cross-n invariant
-- (`n` differs after calibration).  Ratios are against the fastest per-unit
-- cell of the same (case, variant); a status is always text, never a zero.

local M = {}

local useColor = os.getenv and os.getenv("NO_COLOR") == nil

local function sgr(code)
	if not useColor then return "" end
	return "\27[" .. code .. "m"
end

local RESET, BOLD, DIM = sgr(0), sgr(1), sgr(2)

local function vlen(s)
	local n, i = 0, 1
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
	local fill = w - vlen(s)
	if fill < 0 then fill = 0 end
	if right then return string.rep(" ", fill) .. s end
	return s .. string.rep(" ", fill)
end

local function fmt(v, unit)
	if v == nil or v ~= v then return "-" end
	if unit == "ms" then
		if v >= 100 then return string.format("%.1f", v) end
		if v >= 10 then return string.format("%.2f", v) end
		if v >= 1 then return string.format("%.3f", v) end
		return string.format("%.4f", v)
	end
	if v == 0 then return "0" end
	if math.abs(v) >= 0.001 and math.abs(v) < 1000 then
		return string.format("%.4f", v)
	end
	return string.format("%.3e", v)
end

local function statusColor(status)
	if status == "ok" then return sgr(32) end
	if status == "known-divergence" then return sgr(33) end
	if status:match("unsupported") then return sgr(90) end
	return sgr(31)
end

function M.print(run, opts)
	opts = opts or {}
	local counts = {}
	local total = 0
	for _, row in ipairs(run.results) do
		counts[row.status] = (counts[row.status] or 0) + 1
		total = total + 1
	end

	local livePlatforms = {}
	for _, p in ipairs(run.platforms) do
		if p.status ~= "unavailable" then livePlatforms[#livePlatforms + 1] = p.id end
	end

	print()
	print(BOLD .. "bench " .. run.run_id .. RESET
		.. DIM .. "  reps=" .. tostring(run.config.reps)
		.. "  warmup=" .. tostring(run.config.warmup)
		.. "  target=" .. (type(run.config.target_ms) == "number"
			and (tostring(run.config.target_ms) .. "ms") or "case") .. RESET)
	print(DIM .. "platforms: " .. table.concat(livePlatforms, ", ")
		.. (run.config.perf and "   perf: on" or "") .. RESET)
	print(DIM .. string.format("%d cases, %d cells: %d ok", opts.caseCount or 0, total,
		counts.ok or 0) .. RESET)

	local byCase, caseOrder = {}, {}
	for _, row in ipairs(run.results) do
		if not byCase[row.case] then
			byCase[row.case] = {}
			caseOrder[#caseOrder + 1] = row.case
		end
		byCase[row.case][#byCase[row.case] + 1] = row
	end

	local W_PLAT, W_STATUS = 13, 20
	for _, caseId in ipairs(caseOrder) do
		local rows = byCase[caseId]
		local title = opts.titles and opts.titles[caseId] or ""
		print()
		print(BOLD .. caseId .. RESET .. (title ~= "" and (DIM .. "  " .. title .. RESET) or ""))

		local byVariant, varOrder = {}, {}
		for _, row in ipairs(rows) do
			if not byVariant[row.variant] then
				byVariant[row.variant] = {}
				varOrder[#varOrder + 1] = row.variant
			end
			byVariant[row.variant][#byVariant[row.variant] + 1] = row
		end
		for _, variantId in ipairs(varOrder) do
			local vrows = byVariant[variantId]
			local best
			for _, row in ipairs(vrows) do
				if (row.status == "ok" or row.status == "known-divergence")
					and type(row.per_unit) == "number" and row.per_unit > 0 then
					if best == nil or row.per_unit < best then best = row.per_unit end
				end
			end
			print("  " .. DIM .. variantId .. RESET)
			print("    " .. pad(DIM .. "platform" .. RESET, W_PLAT)
				.. pad(DIM .. "median" .. RESET, 12, true)
				.. pad(DIM .. "best" .. RESET, 12, true)
				.. pad(DIM .. "per unit" .. RESET, 14, true)
				.. pad(DIM .. "ratio" .. RESET, 8, true)
				.. "  " .. DIM .. "status" .. RESET)
			for _, row in ipairs(vrows) do
				local status = row.status
				if status == "ok" or status == "known-divergence" then
					local t = row.time_ms
					local ratio = "-"
					if best and best > 0 and type(row.per_unit) == "number" and row.per_unit > 0 then
						ratio = string.format("%.2fx", row.per_unit / best)
					end
					print("    " .. pad(row.platform, W_PLAT)
						.. pad(t and fmt(t.median, "ms") or "-", 12, true)
						.. pad(t and fmt(t.best, "ms") or "-", 12, true)
						.. pad(fmt(row.per_unit), 14, true)
						.. pad(ratio, 8, true)
						.. "  " .. statusColor(status) .. status .. RESET)
					if status == "known-divergence" then
						for _, note in ipairs(row.notes or {}) do
							note = tostring(note)
							if note:match("^known divergence") then
								print("      " .. DIM .. note:sub(1, 160) .. RESET)
							end
						end
					end
				else
					print("    " .. pad(row.platform, W_PLAT)
						.. pad("", 12, true) .. pad("", 12, true) .. pad("", 14, true)
						.. pad("", 8, true) .. "  " .. statusColor(status) .. status .. RESET)
					for _, note in ipairs(row.notes or {}) do
						note = tostring(note)
						if note ~= "" then print("      " .. DIM .. note:sub(1, 160) .. RESET) end
					end
				end
			end
		end
	end

	print()
	local parts = {}
	for status, n in pairs(counts) do parts[#parts + 1] = status .. "=" .. n end
	table.sort(parts)
	print(DIM .. "statuses: " .. table.concat(parts, "  ") .. RESET)
	for _, warning in ipairs(run.warnings or {}) do
		print(sgr(33) .. "warning: " .. warning .. RESET)
	end
end

return M
