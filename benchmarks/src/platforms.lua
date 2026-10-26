-- bench — platform table resolution.
--
-- The five ids are fixed by CONTRACT.md.  A platform resolves to an
-- executable plus args/env; `resolve` is also the source of truth for the
-- `unsupported-platform` status.

local config = require("bench.config")

local M = {}

M.list = config.PLATFORMS

function M.shq(s)
	return "'" .. tostring(s):gsub("'", "'\\''") .. "'"
end

local function fileExists(path)
	local f = io.open(path, "rb")
	if f then
		f:close()
		return true
	end
	return false
end

local function onPath(name)
	local ok = os.execute("command -v " .. M.shq(name) .. " >/dev/null 2>&1")
	return ok == true or ok == 0
end

function M.byId(id)
	for _, p in ipairs(config.PLATFORMS) do
		if p.id == id then return p end
	end
end

--- Resolves one platform.  Returns a copy with `exe` on success, or nil plus
--- a human-readable reason.
function M.resolve(p)
	local resolved = {
		id = p.id,
		label = p.label,
		kind = p.kind,
		note = p.note,
		args = p.args or {},
		env = p.env or {},
	}
	if p.kind == "lj" then
		local override = os.getenv and (os.getenv("LJ_VM") or os.getenv("LJ"))
		local candidates = {}
		if override then candidates[#candidates + 1] = override end
		candidates[#candidates + 1] = config.VM_PATH
		for _, cand in ipairs(candidates) do
			local path = cand
			if not path:match("^/") then path = config.REPO_ROOT .. "/" .. path end
			if fileExists(path) then
				resolved.exe = config.normalize(path)
				return resolved
			end
		end
		return nil, "not built (expected " .. config.VM_PATH .. "); run `just build`"
	end
	local exe = p.command or p.kind
	if fileExists(exe) then
		resolved.exe = exe
		return resolved
	end
	if onPath(exe) then
		resolved.exe = exe
		return resolved
	end
	return nil, "'" .. exe .. "' not on PATH"
end

--- `timeout -s KILL N` prefix when the tool exists, else "".
function M.timeoutPrefix(seconds)
	if not M._timeoutChecked then
		M._timeoutChecked = true
		M._timeout = onPath("timeout") and true or false
	end
	if not M._timeout then return "" end
	return "timeout -s KILL " .. tostring(seconds) .. " "
end

--- The shell command for a resolved platform.  `env` is a plain key/value
--- table; values are quoted.  `script` is the child path.
function M.command(platform, script, env)
	local parts = { "env" }
	local keys = {}
	for k in pairs(env or {}) do keys[#keys + 1] = k end
	table.sort(keys)
	for _, k in ipairs(keys) do
		parts[#parts + 1] = k .. "=" .. M.shq(env[k])
	end
	parts[#parts + 1] = M.shq(platform.exe)
	for _, arg in ipairs(platform.args or {}) do
		parts[#parts + 1] = M.shq(arg)
	end
	parts[#parts + 1] = M.shq(script)
	return table.concat(parts, " ")
end

return M
