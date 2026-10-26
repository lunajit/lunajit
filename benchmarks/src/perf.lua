-- bench — optional `perf stat` wrapper.
--
-- Only user-mode counters are requested: `instructions:u` and `cycles:u`.
-- Both require perf_event access; when the kernel refuses, the metrics are
-- reported as null rather than silently zero.

local M = {}

local available = nil
local reason = nil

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

local function tmpname()
	local name = os.tmpname()
	os.remove(name)
	return name
end

--- Checks once whether perf can count the two events.  Cached per process.
function M.available()
	if available ~= nil then return available end
	local out = tmpname()
	local cmd = "perf stat -x, -e instructions:u,cycles:u -o " .. shq(out)
		.. " -- sh -c 'exit 0' 2>/dev/null"
	local ok = os.execute(cmd)
	local text = readFile(out) or ""
	os.remove(out)
	available = (ok == true or ok == 0) and text:find("instructions") ~= nil
	if not available then reason = "perf cannot count instructions:u/cycles:u" end
	return available
end

function M.reason()
	M.available()
	return reason
end

--- Parses `perf stat -x,` CSV.  Returns a table with instructions/cycles (nil
--- when the event was not counted).
function M.parse(text)
	local result = {}
	for line in (text or ""):gmatch("[^\n]+") do
		local fields = {}
		for field in (line .. ","):gmatch("(.-),") do fields[#fields + 1] = field end
		local value = tonumber(fields[1])
		local event = fields[3] or fields[4] or ""
		if value and value >= 0 then
			if event:match("^instructions") then
				result.instructions = (result.instructions or 0) + value
			elseif event:match("^cycles") then
				result.cycles = (result.cycles or 0) + value
			end
		end
	end
	return result
end

--- Wraps `command` (a shell command string) in perf stat, writing CSV to
--- `outfile`.  Returns nil when perf is unavailable.
function M.wrap(command, outfile)
	if not M.available() then return nil end
	return "perf stat -x, -e instructions:u,cycles:u -o " .. shq(outfile)
		.. " -- " .. command
end

return M
