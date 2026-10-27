-- Differential harness: run one Lua chunk on lj and on LuaJIT and compare the
-- observable result.
--
-- This is the host-side half of the FFI test plan (§17.2).  It is deliberately
-- small and dependency-light: the lj side compiles with the repository's own
-- compiler and feeds the bytecode to `LJ_VM`; the LuaJIT side writes a
-- temporary source file and runs `luajit` (override with the `LUAJIT`
-- environment variable).
--
-- Two rules matter for FFI cases:
--
--   * `tostring` output of an FFI numeric value is lj-defined and is NOT a
--     parity target (FFI_PLAN.md §2.2.1).  A differential case prints values
--     through `tonumber`, explicit arithmetic, byte comparisons or
--     `ffi.string`; never compare the numeric display itself.
--   * A known divergence is a committed expectation, not a wildcard.  If a
--     case marked `known_divergence` starts matching LuaJIT, that is a
--     failure: the entry is stale and must be removed.
--
-- Lua 5.1 compatible; the host is LuaJIT (lde test) but nothing here depends on
-- LuaJIT-only syntax.

local M = {}

-- ---------------------------------------------------------------- locations

--- Directory of this file, used only to find the repository root when the
--- harness is loaded by absolute path.  Relative loads leave it at ".".
local function here()
	local source = debug.getinfo(1, "S").source
	if source:sub(1, 1) == "@" then source = source:sub(2) end
	return source:match("^(.*)/[^/]+$") or "."
end

local HARNESS_DIR = here() -- tests/ffi or an absolute equivalent
local REPO_ROOT = HARNESS_DIR:match("^(.*)/tests/ffi$") or "."

M.repo_root = REPO_ROOT
M.vm = os.getenv("LJ_VM") or (REPO_ROOT ~= "." and (REPO_ROOT .. "/vm/target/lj") or "vm/target/lj")
M.luajit = os.getenv("LUAJIT") or os.getenv("LUAJIT_BIN") or "luajit"

function M.setVm(path)
	M.vm = path
end

function M.setLuaJit(path)
	M.luajit = path
	M._available = {}
end

-- ---------------------------------------------------------------- normalizing

-- Error categories are compared instead of the full message: lj and LuaJIT
-- word the same failure differently, and traceback paths differ.
local ERROR_CATEGORIES = {
	{ "syntax", "syntax error" },
	{ "syntax", "unexpected symbol" },
	{ "syntax", "unexpected token" },
	{ "syntax", "malformed number" },
	{ "syntax", "unfinished string" },
	{ "syntax", "unexpected end of file" },
	{ "symbol", "not found" },
	{ "symbol", "undefined symbol" },
	{ "symbol", "cannot resolve" },
	{ "library", "cannot open library" },
	{ "library", "cannot load" },
	{ "declaration", "missing declaration" },
	{ "declaration", "no declaration" },
	{ "declaration", "undeclared" },
	{ "field", "no such field" },
	{ "field", "unknown struct field" },
	{ "type", "cannot convert" },
	{ "type", "bad argument" },
	{ "type", "type mismatch" },
	{ "type", "attempt to" },
	{ "type", "must be a ctype" },
	{ "type", "argument expected" },
	{ "type", "expects a " },
	{ "arity", "wrong number of arguments" },
	{ "memory", "out of memory" },
	{ "abort", "assertion failed" },
}

--- Maps a process' stderr to a small, comparable category.
---@param stderr string?
---@return string
function M.errorCategory(stderr)
	local text = tostring(stderr or ""):lower()
	for _, entry in ipairs(ERROR_CATEGORIES) do
		if text:find(entry[2], 1, true) then return entry[1] end
	end
	return "runtime"
end

--- Normalizes a capture for comparison.  Options:
---   addresses     normalize pointer-looking `0x...` (default true)
---   address_digits minimum hex digits treated as an address (default 8)
---   temp_paths    replace /tmp/... paths (default true)
---   line_numbers  replace `:123:` with `:<LINE>:` (default false; only
---                 meaningful for diagnostics, not for program output)
---   trim          strip trailing whitespace (default true)
---@param text string?
---@param opts table?
---@return string
function M.normalize(text, opts)
	opts = opts or {}
	text = tostring(text or ""):gsub("\r\n", "\n")
	if opts.trim ~= false then text = text:gsub("%s+$", "") end
	if opts.addresses ~= false then
		local digits = opts.address_digits or 8
		text = text:gsub("0x(%x+)", function(hex)
			if #hex >= digits then return "0xADDR" end
			return "0x" .. hex
		end)
	end
	if opts.temp_paths ~= false then
		text = text:gsub("/tmp/[%w%._%-]+", "<TMP>")
	end
	if opts.line_numbers then
		text = text:gsub(":%d+:", ":<LINE>:")
	end
	return text
end

-- ---------------------------------------------------------------- lj side

--- Compiles source with lj's own front-end.
---@param source string
---@param name string?
---@return string? bytecode
---@return string? error
function M.compile(source, name)
	local ok, bytecodeOrErr = pcall(function()
		local lex = require("lj.compiler.lexer")
		local parse = require("lj.compiler.parser")
		local compile = require("lj.compiler.codegen")
		name = name or "<diff>"
		local proto = compile(parse(lex(source, name), name))
		if not proto then error("compilation produced no chunk", 0) end
		return proto:bytecode()
	end)
	if not ok then return nil, tostring(bytecodeOrErr) end
	return bytecodeOrErr
end

local function processModule()
	return require("process")
end

local function copyEnv(env)
	local out = {}
	for k, v in pairs(env or {}) do out[k] = v end
	return out
end

local function runResult(code, stdout, stderr)
	local result = {
		code = code,
		stdout = stdout or "",
		stderr = stderr or "",
	}
	if code == nil then
		result.ok = false
		result.category = "spawn"
	elseif code == 0 then
		result.ok = true
		result.category = "ok"
	else
		result.ok = false
		result.category = M.errorCategory(result.stderr)
	end
	return result
end

--- Runs `source` on the lj VM.  Returns a result table; never throws for a
--- guest failure.
---   opts.jit   true (default) or false: omit / set LJ_NOJIT
---   opts.env   extra environment
---   opts.name  chunk name in compile errors
---@param source string
---@param opts table?
---@return table
function M.runLj(source, opts)
	opts = opts or {}
	local bytecode, err = M.compile(source, opts.name)
	if not bytecode then
		return {
			code = 1,
			ok = false,
			category = "syntax",
			stdout = "",
			stderr = err,
		}
	end

	local process = processModule()
	local env = copyEnv(opts.env)
	local command, args
	if opts.jit == false then
		env.LJ_NOJIT = "1"
		command, args = M.vm, { "-" }
	else
		-- The VM treats even an empty LJ_NOJIT as "interpreter only", so the
		-- only way to guarantee JIT-on is to remove an inherited value.  The
		-- shell is POSIX on every host the FFI tests target.
		command = "sh"
		args = { "-c", 'unset LJ_NOJIT; exec "$0" -', M.vm }
	end
	local code, stdout, stderr = process.exec(command, args, {
		stdin = bytecode,
		env = env,
		cwd = opts.cwd,
	})
	return runResult(code, stdout, stderr)
end

-- ---------------------------------------------------------------- LuaJIT side

local function availableCache()
	M._available = M._available or {}
	return M._available
end

--- True when the configured LuaJIT binary can be executed.
---@param bin string?
---@return boolean
function M.available(bin)
	bin = bin or M.luajit
	local cache = availableCache()
	if cache[bin] ~= nil then return cache[bin] end
	local ok, code = pcall(function()
		local process = processModule()
		return (process.exec(bin, { "-v" }))
	end)
	local usable = ok and code == 0
	cache[bin] = usable
	return usable
end

local function writeTempSource(source)
	local path = os.tmpname()
	local f, err = io.open(path, "wb")
	if not f then return nil, err end
	local ok, werr = f:write(source)
	f:close()
	if ok == nil then
		os.remove(path)
		return nil, werr
	end
	return path
end

--- Runs `source` on LuaJIT from a temporary file.  Skips (category
--- "unavailable") when LuaJIT is not installed.
---   opts.jit     true (default) or false: `-joff`
---   opts.env     extra environment
---   opts.luajit  binary override
---@param source string
---@param opts table?
---@return table
function M.runLuaJit(source, opts)
	opts = opts or {}
	local bin = opts.luajit or M.luajit
	if not M.available(bin) then
		return {
			code = 127,
			ok = false,
			category = "unavailable",
			unavailable = true,
			stdout = "",
			stderr = "luajit not found (set LUAJIT to its path)",
		}
	end

	local path, err = writeTempSource(source)
	if not path then
		return {
			code = 1,
			ok = false,
			category = "spawn",
			stdout = "",
			stderr = "cannot write temporary source: " .. tostring(err),
		}
	end

	local args = {}
	if opts.jit == false then args[#args + 1] = "-joff" end
	args[#args + 1] = path

	local process = processModule()
	local code, stdout, stderr = process.exec(bin, args, {
		env = copyEnv(opts.env),
		cwd = opts.cwd,
	})
	os.remove(path)
	return runResult(code, stdout, stderr)
end

-- ---------------------------------------------------------------- comparison

--- Compares two run results.  Failures compare their error category, not the
--- exact diagnostic; successes compare normalized stdout.  Returns ok plus a
--- human-readable reason on mismatch.
---@param a table
---@param b table
---@param opts table?
---@return boolean
---@return string?
function M.compare(a, b, opts)
	if a.unavailable or b.unavailable then
		return false, "runtime unavailable"
	end
	if a.ok ~= b.ok then
		return false, "exit status differs (lj=" .. tostring(a.code)
			.. ", luajit=" .. tostring(b.code) .. ")"
	end
	if not a.ok then
		if a.category ~= b.category then
			return false, "error category differs (" .. tostring(a.category)
				.. " vs " .. tostring(b.category) .. ")"
		end
		return true
	end
	local left = M.normalize(a.stdout, opts)
	local right = M.normalize(b.stdout, opts)
	if left ~= right then
		return false, "stdout differs\n  lj:      " .. left:gsub("\n", "\n           ")
			.. "\n  luajit:  " .. right:gsub("\n", "\n           ")
	end
	return true
end

--- Runs each case on both runtimes.
---
--- A case is:
---   { name=..., source=..., jit=true|false, env={...},
---     known_divergence=true|string|{reason=...}, skip=true|string }
---
--- Options:
---   jit        true (default), false, or "both"
---   env        extra environment for both runtimes
---   normalize  options passed to M.normalize
---   luajit     LuaJIT binary
---   available  false forces every case to skip (used by the harness tests)
---   runLj / runLuaJit  injectable runners for testing this harness itself
---
--- Returns `results, summary`; summary has pass/fail/known/skip/total counts.
---@param cases table[]
---@param opts table?
---@return table[]
---@return table
function M.cases(cases, opts)
	opts = opts or {}
	local results = {}

	local modes
	if opts.jit == "both" then
		modes = { true, false }
	elseif opts.jit == nil then
		modes = { true }
	else
		modes = { opts.jit and true or false }
	end

	local luajitAvailable
	if opts.available ~= nil then
		luajitAvailable = opts.available
	elseif opts.runLuaJit then
		luajitAvailable = true -- an injected runner needs no binary
	else
		luajitAvailable = M.available(opts.luajit)
	end

	local runLj = opts.runLj
	if not runLj then
		runLj = function(source, caseOpts) return M.runLj(source, caseOpts) end
	end
	local runLuaJit = opts.runLuaJit
	if not runLuaJit then
		runLuaJit = function(source, caseOpts) return M.runLuaJit(source, caseOpts) end
	end

	local normalizeOpts = opts.normalize

	for _, case in ipairs(cases) do
		local name = case.name or case.id or case.source
		local source = case.source or case.lua
		local known = case.known_divergence
		if known == nil then known = case.known end
		local knownReason = known
		if type(known) == "table" then knownReason = known.reason or true end
		local skip = case.skip or case.skip_reason
		local caseModes = modes
		if case.jit == "both" then
			caseModes = { true, false }
		elseif case.jit ~= nil then
			caseModes = { case.jit and true or false }
		end

		for _, jit in ipairs(caseModes) do
			local mode = jit and "jit" or "int"
			local entry = {
				name = name,
				mode = mode,
				status = "pass",
			}
			results[#results + 1] = entry

			if skip then
				entry.status = "skip"
				entry.reason = type(skip) == "string" and skip
					or "case marked skip"
			elseif not luajitAvailable then
				entry.status = "skip"
				entry.reason = "LuaJIT is not available (set LUAJIT)"
			elseif type(source) ~= "string" then
				entry.status = "fail"
				entry.reason = "case has no source string"
			else
				local caseEnv = copyEnv(opts.env)
				for k, v in pairs(case.env or {}) do caseEnv[k] = v end
				local runOpts = {
					jit = jit,
					env = caseEnv,
					name = "<diff:" .. tostring(name) .. ">",
					cwd = opts.cwd,
					vm = opts.vm,
					luajit = opts.luajit,
				}

				local okLeft, left = pcall(runLj, source, runOpts)
				if not okLeft or type(left) ~= "table" then
					left = {
						ok = false,
						code = 1,
						category = "harness",
						stdout = "",
						stderr = "lj runner failed: " .. tostring(left),
					}
				end
				local okRight, right = pcall(runLuaJit, source, runOpts)
				if not okRight or type(right) ~= "table" then
					right = {
						ok = false,
						code = 1,
						category = "harness",
						stdout = "",
						stderr = "LuaJIT runner failed: " .. tostring(right),
					}
				end
				entry.lj = left
				entry.luajit = right

				if left.unavailable or right.unavailable then
					entry.status = "skip"
					entry.reason = "LuaJIT is not available (set LUAJIT)"
				else
					local same, why = M.compare(left, right, normalizeOpts)
					if same then
						if known then
							entry.status = "fail"
							entry.reason = "known divergence no longer reproduces"
								.. (knownReason and type(knownReason) == "string"
									and (": " .. knownReason) or "")
						else
							entry.status = "pass"
						end
					elseif known then
						entry.status = "known"
						entry.reason = type(knownReason) == "string" and knownReason
							or "known divergence"
					else
						entry.status = "fail"
						entry.reason = why
					end
				end
			end
		end
	end

	local summary = { pass = 0, fail = 0, known = 0, skip = 0, total = #results }
	for _, entry in ipairs(results) do
		summary[entry.status] = (summary[entry.status] or 0) + 1
	end
	results.summary = summary
	return results, summary
end

--- Convenience: run one case and return its single-mode result.
---@param case table
---@param opts table?
---@return table
function M.case(case, opts)
	local results = M.cases({ case }, opts or { jit = false })
	return results[1]
end

return M
