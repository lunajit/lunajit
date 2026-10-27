-- bench — runtime capability probes.
--
-- A probe chunk is executed once per selected platform.  It reports one
-- `key<TAB>value` line per capability so the catalog's `requires` entries are
-- predicates over observed behavior, not hardcoded platform names.  Syntax
-- probes compile each snippet in isolation: one failed parse must not hide the
-- others.

local M = {}

-- The authoritative set of requirement keys.  `requires` entries outside this
-- table are a catalog error.
M.KNOWN = {
	["syntax.compound"] = true,
	["syntax.floordiv"] = true,
	["syntax.customary"] = true,
	["syntax.coalesce"] = true,
	["syntax.safe_nav"] = true,
	["syntax.ternary"] = true,
	["syntax.continue"] = true,
	["syntax.const"] = true,
	["syntax.shortfunc"] = true,
	["syntax.bit"] = true,
	["library.unpack"] = true,
	["library.table_unpack"] = true,
	["library.table_pack"] = true,
	["library.table_move"] = true,
	["library.string_pack"] = true,
	["library.coroutine"] = true,
	["library.utf8"] = true,
	["library.debug"] = true,
	["library.collectgarbage"] = true,
	["library.bit"] = true,
	ffi = true,
	["ffi.cdef"] = true,
	["ffi.callback"] = true,
	["ffi.vararg"] = true,
	jit = true,
	["jit.region"] = true,
	["jit.trace"] = true,
}

-- Snippets are compiled, never executed.  Each entry is a list of alternative
-- spellings; the feature is present when any spelling parses.
local SYNTAX = {
	["syntax.compound"] = {
		"local a = 1\na = a + 1\na += 1",
	},
	["syntax.floordiv"] = {
		"local a = 7 // 2",
	},
	["syntax.customary"] = {
		"local a = true || false\nlocal b = true && false\nlocal c = !a\nlocal d = a != b",
	},
	["syntax.coalesce"] = {
		"local a = nil ?? 1",
	},
	["syntax.safe_nav"] = {
		"local t = {}\nlocal a = t?.x",
	},
	["syntax.ternary"] = {
		"local a = true ? 1 : 2",
	},
	["syntax.continue"] = {
		"for i = 1, 2 do\n  continue\nend",
	},
	["syntax.const"] = {
		"const x = 1",
	},
	["syntax.shortfunc"] = {
		"local f = |x| -> x",
		"local f = || -> 1",
		"local f = (x) -> x",
	},
	["syntax.bit"] = {
		"local a = 1 & 2\nlocal b = 1 | 2\nlocal c = 1 ~ 2\nlocal d = 1 << 2",
	},
}

local function q(s)
	return '"' .. s:gsub("[\\\"\n\r\t]", function(c)
		if c == "\\" then return "\\\\" end
		if c == '"' then return '\\"' end
		if c == "\n" then return "\\n" end
		if c == "\r" then return "\\r" end
		return "\\t"
	end) .. '"'
end

function M.source()
	local lines = {
		"-- generated capability probe (bench/probes.lua)",
		"local loadstring = loadstring or load",
		"local function report(key, value)",
		"  print(key, (value and '1' or '0'))",
		"end",
		"local function info(key, value)",
		"  value = tostring(value or '')",
		"  value = value:gsub('[\\r\\n\\t]', ' ')",
		"  print(key, value)",
		"end",
		"local function compiles(src)",
		"  local ok, f = pcall(loadstring, src, 'probe', 't', {})",
		"  return ok and f ~= nil",
		"end",
		"info('info.VERSION', _VERSION)",
		"if type(lj) == 'table' then info('info.lj_version', lj.version) end",
		"if type(jit) == 'table' then info('info.jit_version', jit.version) end",
		"if type(ffi) == 'table' then info('info.ffi_arch', ffi.arch) end",
		"if type(jit) == 'table' then info('info.jit_arch', jit.arch) end",
		"if type(jit) == 'table' then info('info.jit_os', jit.os) end",
		"local ffi_ok, ffi_mod = pcall(require, 'ffi')",
		"if type(ffi) ~= 'table' and ffi_ok and type(ffi_mod) == 'table' then ffi = ffi_mod end",
		"local jit_util_ok, jit_util = pcall(require, 'jit.util')",
		"if type(jit) == 'table' and type(jit.util) == 'table' then jit_util_ok = true end",
	}

	local keys = {}
	for key in pairs(SYNTAX) do keys[#keys + 1] = key end
	table.sort(keys)
	for _, key in ipairs(keys) do
		local alts = SYNTAX[key]
		local parts = {}
		for _, src in ipairs(alts) do
			parts[#parts + 1] = "compiles(" .. q(src) .. ")"
		end
		lines[#lines + 1] = "report('" .. key .. "', " .. table.concat(parts, " or ") .. ")"
	end

	lines[#lines + 1] = "report('library.unpack', type(unpack) == 'function')"
	lines[#lines + 1] = "report('library.table_unpack', type(table) == 'table' and type(table.unpack) == 'function')"
	lines[#lines + 1] = "report('library.table_pack', type(table) == 'table' and type(table.pack) == 'function')"
	lines[#lines + 1] = "report('library.table_move', type(table) == 'table' and type(table.move) == 'function')"
	lines[#lines + 1] = "report('library.string_pack', type(string) == 'table' and type(string.pack) == 'function')"
	lines[#lines + 1] = "report('library.coroutine', type(coroutine) == 'table' and type(coroutine.create) == 'function')"
	lines[#lines + 1] = "report('library.utf8', type(utf8) == 'table')"
	lines[#lines + 1] = "report('library.debug', type(debug) == 'table')"
	lines[#lines + 1] = "report('library.collectgarbage', type(collectgarbage) == 'function')"
	lines[#lines + 1] = "report('library.bit', type(bit) == 'table')"
	lines[#lines + 1] = "report('ffi', type(ffi) == 'table')"
	-- These probes gate LuaJIT-*only* benchmark variants (ffi.C process
	-- namespace, callbacks, by-value aggregates), not the cdef spelling that
	-- lj's compat layer also provides.  `lj` is the explicit runtime marker;
	-- ffi.cdef exists on both runtimes now.
	lines[#lines + 1] = "report('ffi.cdef', type(lj) ~= 'table' and type(ffi) == 'table' and type(ffi.cdef) == 'function')"
	lines[#lines + 1] = "report('ffi.callback', type(lj) ~= 'table' and type(ffi) == 'table' and type(ffi.cdef) == 'function' and type(ffi.cast) == 'function')"
	lines[#lines + 1] = "report('ffi.vararg', type(lj) ~= 'table' and type(ffi) == 'table' and type(ffi.cdef) == 'function')"
	lines[#lines + 1] = "report('jit', type(jit) == 'table')"
	lines[#lines + 1] = "report('jit.region', type(lj) == 'table' and type(jit) == 'table' and type(jit._compileProto) == 'function')"
	lines[#lines + 1] = "report('jit.trace', jit_util_ok == true)"

	return table.concat(lines, "\n") .. "\n"
end

--- Parses probe output.  Returns features, info, and a list of malformed lines.
function M.parse(output)
	local features, info, malformed = {}, {}, {}
	for line in (output or ""):gmatch("[^\n]+") do
		local key, value = line:match("^([%w%._%-]+)\t(.*)$")
		if not key then
			malformed[#malformed + 1] = line
		elseif key:sub(1, 5) == "info." then
			info[key:sub(6)] = value
		elseif value == "1" then
			features[key] = true
		elseif value == "0" then
			features[key] = false
		else
			features[key] = value
		end
	end
	return features, info, malformed
end

--- Checks a requirement list against observed features.  Accepts the
--- contract's list form and the plan's map form.
function M.evaluate(requires, features)
	local missing = {}
	if type(requires) ~= "table" then return true, missing end
	local keys = {}
	if #requires > 0 then
		for _, k in ipairs(requires) do keys[#keys + 1] = k end
	else
		for k, v in pairs(requires) do
			if v then keys[#keys + 1] = k end
		end
	end
	table.sort(keys)
	for _, key in ipairs(keys) do
		if not features[key] then missing[#missing + 1] = key end
	end
	return #missing == 0, missing
end

return M
