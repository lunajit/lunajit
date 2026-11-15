local M = {}
local function sh(cmd)
	local f = io.popen(cmd)
	local out = f:read("*a")
	f:close()
	return out
end
local function splitList(s, out)
	for x in tostring(s or ""):gmatch("[^,]+") do out[#out + 1] = x end
end
local function parseArgs(argv)
	local o = { groups = {}, tiers = { 0, 1 }, hot = 200, reps = 1, n = nil }
	local i = 1
	while i <= #argv do
		local a = argv[i]
		local function val() i = i + 1; return argv[i] end
		if a == "--groups" or a:match("^%-%-groups=") then
			splitList(a:match("=(.*)$") or val(), o.groups)
		elseif a == "--tiers" or a:match("^%-%-tiers=") then
			for x in (a:match("=(.*)$") or val()):gmatch("%d+") do o.tiers[#o.tiers + 1] = tonumber(x) end
		elseif a == "--hot" or a:match("^%-%-hot=") then
			o.hot = tonumber(a:match("=(.*)$") or val())
		elseif a == "--n" or a:match("^%-%-n=") then
			o.n = tonumber(a:match("=(.*)$") or val())
		elseif a == "--reps" or a:match("^%-%-reps=") then
			o.reps = tonumber(a:match("=(.*)$") or val())
		else
			io.stderr:write("instr: unknown option " .. a .. "\n")
			os.exit(2)
		end
		i = i + 1
	end
	if #o.groups == 0 then o.groups = { "arith", "loops", "tables", "calls" } end
	return o
end
local function wallMs(n, hot, image)
	local f = io.popen("s=$(date +%s%N); env LJ_TIER=0 LJ_HOT=" .. hot ..
		" BENCH_N=" .. n .. " ../vm/target/lj - < " .. image ..
		" >/dev/null 2>&1; e=$(date +%s%N); echo $(( (e - s) / 1000000 ))")
	local ms = tonumber(f:read("*a")) or 0
	f:close()
	return ms
end
local function instr(tier, n, hot, image)
	local f = io.popen("perf stat -e instructions:u -x, -r 1 taskset -c 3 env LJ_TIER=" .. tier ..
		" LJ_HOT=" .. hot .. " BENCH_N=" .. n .. " ../vm/target/lj - < " .. image .. " 2>&1 >/dev/null")
	local out = f:read("*a")
	f:close()
	for line in out:gmatch("[^\n]+") do
		local v = line:match("^(%d+)")
		if v and line:find("instructions:u", 1, true) then return tonumber(v) end
	end
end
local function discover(groups)
	local wanted, cases = {}, {}
	for _, g in ipairs(groups) do wanted[g] = true end
	for _, g in ipairs(groups) do
		local p = io.popen("ls src/cases/" .. g .. "/*.lua 2>/dev/null")
		for path in p:lines() do
			local ok, case = pcall(function() return assert(loadfile(path))() end)
			if ok then cases[#cases + 1] = { case = case, path = path } end
		end
		p:close()
	end
	return cases
end
local function geomean(rows, group)
	local s, c = 0, 0
	for _, r in ipairs(rows) do
		if (not group or r.group == group) and r.ratio > 0 then
			s, c = s + math.log(r.ratio), c + 1
		end
	end
	if c == 0 then return 0, 0 end
	return math.exp(s / c), c
end
function M.main(argv)
	local o = parseArgs(argv)
	local dir = "/tmp/lj-instr-" .. tostring(os.time())
	os.execute("mkdir -p " .. dir)
	local rows = {}
	for _, entry in ipairs(discover(o.groups)) do
		local case = entry.case
		for _, v in ipairs(case.variants or {}) do
			local id = (case.id .. "--" .. v.id):gsub("[/ ]", "_")
			local src = dir .. "/" .. id .. ".lua"
			local f = assert(io.open(src, "w"))
			f:write(v.setup or case.setup or "", "\nlocal __v=function(n)\n", v.code or "",
				"\nend\nprint(__v(tonumber(os.getenv('BENCH_N')) or 100000))\n")
			f:close()
			sh("cd .. && lde run -- compile " .. src .. " >/dev/null 2>&1")
			local image = dir .. "/" .. id .. ".ljbc"
			if io.open(image, "r") then
				local n = o.n or tonumber(v.default_n or case.default_n or 100000)
				if not o.n then
					for _ = 1, 6 do
						if wallMs(n, o.hot, image) >= 40 then break end
						n = n * 4
					end
				end
				-- Marginal cost: one run pays the fixed first-tier cost
				-- (opt bundle load + the one pipeline attempt), which the real
				-- gate excludes via warm-up.  Measuring at n and 2n and using
				-- the difference cancels it, leaving the hot-loop cost.
				local vals, vals2 = {}, {}
				for _, t in ipairs(o.tiers) do
					vals[t] = instr(t, n, o.hot, image)
					vals2[t] = instr(t, 2 * n, o.hot, image)
				end
				local a = (vals[0] and vals2[0]) and (vals2[0] - vals[0]) or 0
				local b = (vals[1] and vals2[1]) and (vals2[1] - vals[1]) or 0
				local ratio = (a > 0 and b > 0) and (b / a) or 0
				rows[#rows + 1] = { id = id, group = case.group, n = n, t0 = a, t1 = b, ratio = ratio }
				print(string.format("%s\t%s\t%d\t%d\t%d\t%.4f", id, case.group, n, a, b, ratio))
			else
				io.stderr:write("instr: compile failed for " .. id .. "\n")
			end
		end
	end
	print()
	local g, c = geomean(rows)
	print(string.format("geomean %.4f over %d variants", g, c))
	for _, grp in ipairs(o.groups) do
		local gg, cc = geomean(rows, grp)
		if cc > 0 then print(string.format("  %-7s %.4f (%d)", grp, gg, cc)) end
	end
	return 0
end
return M
