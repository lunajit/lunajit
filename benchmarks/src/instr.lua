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
	local o = { groups = {}, n = nil }
	local i = 1
	while i <= #argv do
		local a = argv[i]
		local function val() i = i + 1; return argv[i] end
		if a == "--groups" or a:match("^%-%-groups=") then
			splitList(a:match("=(.*)$") or val(), o.groups)
		elseif a == "--n" or a:match("^%-%-n=") then
			o.n = tonumber(a:match("=(.*)$") or val())
		else
			io.stderr:write("instr: unknown option " .. a .. "\n")
			os.exit(2)
		end
		i = i + 1
	end
	if #o.groups == 0 then o.groups = { "arith", "loops", "tables", "calls" } end
	return o
end
local function wallMs(n, image)
	local f = io.popen("s=$(date +%s%N); env BENCH_N=" .. n ..
		" ../vm/target/lj - < " .. image ..
		" >/dev/null 2>&1; e=$(date +%s%N); echo $(( (e - s) / 1000000 ))")
	local ms = tonumber(f:read("*a")) or 0
	f:close()
	return ms
end
local function instr(n, image)
	local f = io.popen("perf stat -e instructions:u -x, -r 1 taskset -c 3 env BENCH_N=" ..
		n .. " ../vm/target/lj - < " .. image .. " 2>&1 >/dev/null")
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
						if wallMs(n, image) >= 40 then break end
						n = n * 4
					end
				end
				-- Marginal cost: the difference between n and 2n cancels
				-- process start-up and the first-run image load.
				local a = instr(n, image)
				local b = instr(2 * n, image)
				a = a and b and (b - a) or 0
				rows[#rows + 1] = { id = id, group = case.group, n = n, ins = a }
				print(string.format("%s\t%s\t%d\t%d", id, case.group, n, a))
			else
				io.stderr:write("instr: compile failed for " .. id .. "\n")
			end
		end
	end
	print()
	for _, grp in ipairs(o.groups) do
		local sum, count = 0, 0
		for _, r in ipairs(rows) do
			if r.group == grp then sum = sum + r.ins; count = count + 1 end
		end
		if count > 0 then print(string.format("  %-7s %d instructions over %d variants", grp, sum, count)) end
	end
	return 0
end
return M
