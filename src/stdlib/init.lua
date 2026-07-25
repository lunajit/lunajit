-- The parts of the standard library that do not need to be in C.
--
-- This chunk is compiled to bytecode at build time, embedded in the `lj`
-- binary, and run once before the user's chunk. The C primitives arrive as the
-- chunk's argument rather than as globals, so nothing lands in _G unless this
-- file puts it there.

local raw = ...

string, math, os = raw.string, raw.math, raw.os
type, next, unpack, error, pcall, load = raw.type, raw.next, raw.unpack, raw.error, raw.pcall, raw.load
setmetatable, getmetatable, tonumber = raw.setmetatable, raw.getmetatable, raw.tonumber
rawget, rawset, rawlen, rawequal = raw.rawget, raw.rawset, raw.rawlen, raw.rawequal

local rawtostring = raw.rawtostring
local rawfile = raw.file
local byte, char, sub = string.byte, string.char, string.sub
local floor = math.floor

-- ============================================================================
-- Base
-- ============================================================================

function tostring(v)
	local mt = getmetatable(v)
	if mt then
		local f = mt.__tostring
		if f then return f(v) end
	end
	return rawtostring(v)
end

function print(...xs)
	for i = 1, xs.n do
		if i > 1 then rawfile.write(1, "\t") end
		rawfile.write(1, tostring(xs[i]))
	end
	rawfile.write(1, "\n")
end

function assert(v, msg)
	if not v then error(msg ?? "assertion failed!") end
	return v
end

function select(k, ...xs)
	if k == "#" then return xs.n end
	if k < 0 then k = xs.n + k + 1 end
	return unpack(xs, k, xs.n)
end

function ipairs(t)
	return function(t, i)
		i = i + 1
		local v = t[i]
		if v ~= nil then return i, v end
	end, t, 0
end

function pairs(t)
	local mt = getmetatable(t)
	if mt then
		local f = mt.__pairs
		if f then return f(t) end
	end
	return next, t, nil
end

function xpcall(f, handler, ...xs)
	local ok, err = pcall(f, unpack(xs, 1, xs.n))
	if ok then return true, err end
	return false, handler(err)
end

-- ============================================================================
-- table
-- ============================================================================

table = { unpack = unpack }

function table.pack(...xs) return xs end

function table.insert(t, a, b)
	if b == nil then
		t[#t + 1] = a
		return
	end
	for i = #t, a, -1 do t[i + 1] = t[i] end
	t[a] = b
end

function table.remove(t, pos)
	local n = #t
	pos = pos ?? n
	if n == 0 then return nil end
	local v = t[pos]
	for i = pos, n - 1 do t[i] = t[i + 1] end
	t[n] = nil
	return v
end

function table.concat(t, sep, i, j)
	sep = sep ?? ""
	local out = ""
	for k = i ?? 1, j ?? #t do
		if k > (i ?? 1) then out ..= sep end
		out ..= tostring(t[k])
	end
	return out
end

local function defaultLess(a, b) return a < b end

--- In-place insertion sort: small, stable, and fast enough for now.
function table.sort(t, cmp)
	cmp = cmp ?? defaultLess
	for i = 2, #t do
		local v = t[i]
		local j = i - 1
		while j >= 1 and cmp(v, t[j]) do
			t[j + 1] = t[j]
			j -= 1
		end
		t[j + 1] = v
	end
end

-- ============================================================================
-- math
-- ============================================================================

math.pi = 3.141592653589793
math.huge = 1 / 0
math.maxinteger = 9007199254740992
math.mininteger = -9007199254740992

function math.abs(x) return x < 0 ? -x : x end
function math.fmod(a, b) return a - floor(a / b) * b end
function math.pow(a, b) return a ^ b end
function math.tointeger(x) return floor(x) == x ? floor(x) : nil end
function math.type(x) return type(x) ~= "number" ? nil : (floor(x) == x ? "integer" : "float") end

function math.min(...xs)
	local m = xs[1]
	for i = 2, xs.n do if xs[i] < m then m = xs[i] end end
	return m
end

function math.max(...xs)
	local m = xs[1]
	for i = 2, xs.n do if xs[i] > m then m = xs[i] end end
	return m
end

function math.randomseed() end

-- ============================================================================
-- string
-- ============================================================================

function string.len(s) return #s end

function string.rep(s, n, sep)
	local out = ""
	for i = 1, n do
		if i > 1 and sep then out ..= sep end
		out ..= s
	end
	return out
end

function string.reverse(s)
	local out = ""
	for i = #s, 1, -1 do out ..= sub(s, i, i) end
	return out
end

local function shiftCase(s, from, to, delta)
	local out = ""
	for i = 1, #s do
		local c = byte(s, i)
		out ..= (c >= from and c <= to) ? char(c + delta) : sub(s, i, i)
	end
	return out
end

function string.upper(s) return shiftCase(s, 97, 122, -32) end
function string.lower(s) return shiftCase(s, 65, 90, 32) end

-- ============================================================================
-- string patterns
--
-- Supports classes (%a %c %d %l %p %s %u %w %x and their negations), sets
-- with ranges and '^' negation, the quantifiers * + - ?, the anchors ^ $,
-- captures, and %1..%9 back-references.
-- ============================================================================

local function classMatch(c, cl)
	if c == nil then return false end
	local lower = cl >= 97 and cl <= 122
	local base = lower ? cl : cl + 32
	local res
	if base == 97 then res = (c >= 65 and c <= 90) or (c >= 97 and c <= 122)      -- %a
	elseif base == 100 then res = c >= 48 and c <= 57                             -- %d
	elseif base == 108 then res = c >= 97 and c <= 122                            -- %l
	elseif base == 115 then res = c == 32 or (c >= 9 and c <= 13)                 -- %s
	elseif base == 117 then res = c >= 65 and c <= 90                             -- %u
	elseif base == 119 then res = (c >= 48 and c <= 57) or (c >= 65 and c <= 90) or (c >= 97 and c <= 122)
	elseif base == 99 then res = c < 32 or c == 127                               -- %c
	elseif base == 112 then res = (c >= 33 and c <= 47) or (c >= 58 and c <= 64) or (c >= 91 and c <= 96) or (c >= 123 and c <= 126)
	elseif base == 120 then res = (c >= 48 and c <= 57) or (c >= 65 and c <= 70) or (c >= 97 and c <= 102)
	else return c == cl
	end
	return lower ? res : not res
end

--- End index (exclusive) of the pattern item that starts at `pi`.
local function itemEnd(p, pi)
	local c = byte(p, pi)
	if c == 37 then return pi + 2 end                       -- %x
	if c ~= 91 then return pi + 1 end                       -- single char
	pi += 1
	if byte(p, pi) == 94 then pi += 1 end                   -- [^
	if byte(p, pi) == 93 then pi += 1 end                   -- a ']' first is literal
	while byte(p, pi) ~= 93 do
		if byte(p, pi) == nil then error("malformed pattern (missing ']')") end
		if byte(p, pi) == 37 then pi += 1 end
		pi += 1
	end
	return pi + 1
end

local function single(s, si, p, pi, ep)
	local c = byte(s, si)
	if c == nil then return false end
	local pc = byte(p, pi)
	if pc == 46 then return true end                        -- .
	if pc == 37 then return classMatch(c, byte(p, pi + 1)) end
	if pc ~= 91 then return pc == c end

	-- set
	local i = pi + 1
	local negate = false
	if byte(p, i) == 94 then negate = true i += 1 end
	local found = false
	while i < ep - 1 do
		local a = byte(p, i)
		if a == 37 then
			if classMatch(c, byte(p, i + 1)) then found = true end
			i += 2
		elseif byte(p, i + 1) == 45 and i + 2 < ep - 1 then
			if c >= a and c <= byte(p, i + 2) then found = true end
			i += 3
		else
			if a == c then found = true end
			i += 1
		end
	end
	return negate ? not found : found
end

local match  -- forward declaration; recursive

--- Matches pattern `p` at position `si`; returns the end position or nil.
--- `caps` accumulates {start, len} pairs.
match = function(s, si, p, pi, caps)
	if pi > #p then return si end

	local pc = byte(p, pi)
	if pc == 40 then                                        -- (
		caps[#caps + 1] = { si, -1 }
		local e = match(s, si, p, pi + 1, caps)
		if not e then caps[#caps] = nil end
		return e
	end
	if pc == 41 then                                        -- )
		for i = #caps, 1, -1 do
			if caps[i][2] == -1 then
				caps[i][2] = si - caps[i][1]
				local e = match(s, si, p, pi + 1, caps)
				if not e then caps[i][2] = -1 end
				return e
			end
		end
		error("invalid pattern capture")
	end
	if pc == 36 and pi == #p then                           -- $ at the end
		return si > #s ? si : nil
	end
	if pc == 37 then
		local nc = byte(p, pi + 1)
		if nc and nc >= 49 and nc <= 57 then                -- %1 .. %9
			local cap = caps[nc - 48]
			if not cap then error("invalid capture index") end
			local text = sub(s, cap[1], cap[1] + cap[2] - 1)
			if sub(s, si, si + #text - 1) == text then
				return match(s, si + #text, p, pi + 2, caps)
			end
			return nil
		end
	end

	local ep = itemEnd(p, pi)
	local suffix = byte(p, ep)
	local ok = single(s, si, p, pi, ep)

	if suffix == 63 then                                    -- ?
		if ok then
			local e = match(s, si + 1, p, ep + 1, caps)
			if e then return e end
		end
		return match(s, si, p, ep + 1, caps)
	end
	if suffix == 42 or suffix == 43 then                    -- * and +
		local count = 0
		if suffix == 43 then
			if not ok then return nil end
			si += 1
			count = 1
		end
		local n = 0
		while single(s, si + n, p, pi, ep) do n += 1 end
		while n >= 0 do
			local e = match(s, si + n, p, ep + 1, caps)
			if e then return e end
			n -= 1
		end
		return nil
	end
	if suffix == 45 then                                    -- - (lazy)
		while true do
			local e = match(s, si, p, ep + 1, caps)
			if e then return e end
			if not single(s, si, p, pi, ep) then return nil end
			si += 1
		end
	end

	if not ok then return nil end
	return match(s, si + 1, p, ep, caps)
end

--- Runs the match loop from `init`, returning start, stop, captures table.
local function doFind(s, p, init)
	local anchored = byte(p, 1) == 94
	local pi = anchored ? 2 : 1
	local si = init
	while true do
		local caps = {}
		local e = match(s, si, p, pi, caps)
		if e then return si, e - 1, caps end
		if anchored or si > #s then return nil end
		si += 1
	end
end

local function capValues(s, caps, from, to)
	local out = { n = 0 }
	for i = 1, #caps do
		out[i] = sub(s, caps[i][1], caps[i][1] + caps[i][2] - 1)
		out.n = i
	end
	if out.n == 0 then
		out[1] = sub(s, from, to)
		out.n = 1
	end
	return out
end

local function normInit(init, len)
	init = init ?? 1
	if init < 0 then init = len + init + 1 end
	if init < 1 then init = 1 end
	return init
end

function string.find(s, p, init, plain)
	init = normInit(init, #s)
	if plain then
		for i = init, #s - #p + 1 do
			if sub(s, i, i + #p - 1) == p then return i, i + #p - 1 end
		end
		return nil
	end
	local from, to, caps = doFind(s, p, init)
	if not from then return nil end
	if #caps == 0 then return from, to end
	local vals = capValues(s, caps, from, to)
	return from, to, unpack(vals, 1, vals.n)
end

function string.match(s, p, init)
	local from, to, caps = doFind(s, p, normInit(init, #s))
	if not from then return nil end
	local vals = capValues(s, caps, from, to)
	return unpack(vals, 1, vals.n)
end

function string.gmatch(s, p)
	local pos = 1
	return function()
		while pos <= #s + 1 do
			local from, to, caps = doFind(s, p, pos)
			if not from then return nil end
			pos = to < from ? from + 1 : to + 1
			local vals = capValues(s, caps, from, to)
			return unpack(vals, 1, vals.n)
		end
	end
end

function string.gsub(s, p, repl, limit)
	limit = limit ?? -1
	local out, pos, count = "", 1, 0
	while count ~= limit do
		local from, to, caps = doFind(s, p, pos)
		if not from then break end
		local vals = capValues(s, caps, from, to)
		local whole = sub(s, from, to)

		local piece
		if type(repl) == "function" then
			piece = repl(unpack(vals, 1, vals.n))
		elseif type(repl) == "table" then
			piece = repl[vals[1]]
		else
			piece = ""
			local i = 1
			while i <= #repl do
				local c = byte(repl, i)
				if c == 37 then
					local d = byte(repl, i + 1)
					piece ..= d == 48 ? whole : (d == 37 ? "%" : tostring(vals[d - 48]))
					i += 2
				else
					piece ..= sub(repl, i, i)
					i += 1
				end
			end
		end

		out ..= sub(s, pos, from - 1) .. (piece == nil or piece == false ? whole : tostring(piece))
		count += 1
		if to < from then
			out ..= sub(s, from, from)
			pos = from + 1
		else
			pos = to + 1
		end
		if pos > #s + 1 then break end
	end
	return out .. sub(s, pos), count
end

-- ============================================================================
-- string.format
-- ============================================================================

local function pad(text, width, left, zero)
	while #text < width do
		text = left ? text .. " " : (zero ? "0" .. text : " " .. text)
	end
	return text
end

local function toHex(n, upper)
	if n == 0 then return "0" end
	local digits = upper ? "0123456789ABCDEF" : "0123456789abcdef"
	local out = ""
	n = floor(n)
	while n > 0 do
		local d = n % 16
		out = sub(digits, d + 1, d + 1) .. out
		n = floor(n / 16)
	end
	return out
end

function string.format(fmt, ...xs)
	local out, i, argi = "", 1, 1
	while i <= #fmt do
		local c = byte(fmt, i)
		if c ~= 37 then
			out ..= sub(fmt, i, i)
			i += 1
			continue
		end

		i += 1
		if byte(fmt, i) == 37 then
			out ..= "%"
			i += 1
			continue
		end

		local left, zero = false, false
		while byte(fmt, i) == 45 or byte(fmt, i) == 48 do
			if byte(fmt, i) == 45 then left = true else zero = true end
			i += 1
		end
		local width = 0
		while byte(fmt, i) and byte(fmt, i) >= 48 and byte(fmt, i) <= 57 do
			width = width * 10 + (byte(fmt, i) - 48)
			i += 1
		end
		local prec = -1
		if byte(fmt, i) == 46 then
			i += 1
			prec = 0
			while byte(fmt, i) and byte(fmt, i) >= 48 and byte(fmt, i) <= 57 do
				prec = prec * 10 + (byte(fmt, i) - 48)
				i += 1
			end
		end

		local spec = sub(fmt, i, i)
		i += 1
		local v = xs[argi]
		argi += 1

		local text
		if spec == "s" then
			text = tostring(v)
			if prec >= 0 then text = sub(text, 1, prec) end
		elseif spec == "d" or spec == "i" then
			text = tostring(floor(v))
		elseif spec == "c" then
			text = char(v)
		elseif spec == "x" or spec == "X" then
			text = toHex(v, spec == "X")
		elseif spec == "q" then
			text = '"' .. string.gsub(string.gsub(tostring(v), '\\', '\\\\'), '"', '\\"') .. '"'
		elseif spec == "f" or spec == "g" or spec == "e" then
			text = tostring(v)
			if prec >= 0 and spec == "f" then
				local scale = 10 ^ prec
				local rounded = floor(v * scale + 0.5) / scale
				text = tostring(rounded)
				local dot = string.find(text, ".", 1, true)
				if prec > 0 then
					if not dot then text ..= "." dot = #text end
					while #text - dot < prec do text ..= "0" end
				end
			end
		else
			error("invalid format option '" .. spec .. "'")
		end
		out ..= pad(text, width, left, zero)
	end
	return out
end

-- ============================================================================
-- bit
--
-- Pure-Lua implementation of the LuaJIT bit library on top of lj's bitwise
-- operators, so code written against `require("bit")` (like the compiler's
-- bytecode serializer) runs unchanged on the lj VM.
-- ============================================================================

bit = {}

--- Folds `op` over `xs`; used by the multi-argument bit operations.
local function bitFold(op, xs)
	local acc = xs[1] ?? 0
	for i = 2, xs.n do acc = op(acc, xs[i]) end
	return acc
end

function bit.band(...xs) return bitFold(function(a, b) return a & b end, xs) end
function bit.bor(...xs)  return bitFold(function(a, b) return a | b end, xs) end
function bit.bxor(...xs) return bitFold(function(a, b) return a ~ b end, xs) end
function bit.bnot(x)     return ~x end
function bit.lshift(x, n) return x << n end
function bit.rshift(x, n) return x >> n end    -- logical
function bit.arshift(x, n) return x ~>> n end  -- arithmetic

--- Low 32 bits as a signed integer, like LuaJIT's bit.tobit.
function bit.tobit(x)
	x = x % 4294967296
	return x >= 2147483648 ? x - 4294967296 : x
end

--- Rotate `x` left by `n` bits (32-bit semantics).
function bit.rol(x, n)
	n = n % 32
	local lo = x % 4294967296
	return ((lo << n) % 4294967296) | (lo >> (32 - n))
end

function bit.ror(x, n) return bit.rol(x, -n) end

-- ============================================================================
-- io
--
-- The C side hands out integer file handles; everything below is the usual
-- Lua file-object API built on top of them.
-- ============================================================================

local File = {}
File.__index = File
File.__name = "FILE*"

function File.__tostring(f)
	return f.id ? "file (" .. f.id .. ")" : "file (closed)"
end

local function wrap(id)
	return setmetatable({ id = id }, File)
end

local function checkOpen(f)
	if not f.id then error("attempt to use a closed file") end
	return f.id
end

--- Reads one format: "a", "l", "L", "n" (each also accepted as "*a" etc.)
--- or a byte count.
local function readOne(id, fmt)
	if type(fmt) == "number" then return rawfile.read(id, fmt) end

	local spec = string.sub(fmt, 1, 1) == "*" ? string.sub(fmt, 2, 2) : string.sub(fmt, 1, 1)
	if spec == "a" then return rawfile.readall(id) end
	if spec == "l" then return rawfile.readline(id, false) end
	if spec == "L" then return rawfile.readline(id, true) end
	if spec == "n" then
		-- Consume a numeral one byte at a time, then put back the byte that
		-- ended it.
		local text = ""
		while true do
			local c = rawfile.read(id, 1)
			if c == nil then break end
			if string.match(c, "%s") and text == "" then continue end
			if string.match(c, "[%d%.%+%-eExXaAbBcCdDfF]") then
				text ..= c
			else
				rawfile.seek(id, "cur", -1)
				break
			end
		end
		return tonumber(text)
	end
	error("invalid format '" .. tostring(fmt) .. "'")
end

function File:read(...xs)
	local id = checkOpen(self)
	if xs.n == 0 then return rawfile.readline(id, false) end
	local out = {}
	for i = 1, xs.n do out[i] = readOne(id, xs[i]) end
	return unpack(out, 1, xs.n)
end

function File:write(...xs)
	local id = checkOpen(self)
	for i = 1, xs.n do
		local v = xs[i]
		if type(v) ~= "string" and type(v) ~= "number" then
			error("bad argument to 'write' (string expected)")
		end
		rawfile.write(id, v)
	end
	return self
end

function File:lines(...xs)
	local id = checkOpen(self)
	local fmt = xs.n > 0 ? xs[1] : "l"
	return function() return readOne(id, fmt) end
end

function File:seek(whence, offset)
	return rawfile.seek(checkOpen(self), whence ?? "cur", offset ?? 0)
end

function File:flush()
	rawfile.flush(checkOpen(self))
	return self
end

function File:close()
	if self.id then
		rawfile.close(self.id)
		self.id = nil
	end
	return true
end

function File:setvbuf() return true end

io = { stdin = wrap(0), stdout = wrap(1), stderr = wrap(2) }

local defaultIn, defaultOut = io.stdin, io.stdout

function io.open(path, mode)
	local id, err = rawfile.open(path, mode ?? "r")
	if not id then return nil, err end
	return wrap(id)
end

function io.type(v)
	if type(v) ~= "table" or getmetatable(v) ~= File then return nil end
	return v.id ? "file" : "closed file"
end

function io.input(f)
	if f ~= nil then defaultIn = type(f) == "string" ? assert(io.open(f, "r")) : f end
	return defaultIn
end

function io.output(f)
	if f ~= nil then defaultOut = type(f) == "string" ? assert(io.open(f, "w")) : f end
	return defaultOut
end

function io.read(...xs) return defaultIn:read(unpack(xs, 1, xs.n)) end
function io.write(...xs) return defaultOut:write(unpack(xs, 1, xs.n)) end
function io.close(f) return (f ?? defaultOut):close() end
function io.flush() return defaultOut:flush() end

function io.lines(path, ...xs)
	if path == nil then return defaultIn:lines() end
	local f = assert(io.open(path, "r"))
	local fmt = xs.n > 0 ? xs[1] : "l"
	return function()
		local v = readOne(f.id, fmt)
		if v == nil then f:close() end
		return v
	end
end

--- Not part of Lua's io, but handy and used by require().
function io.readfile(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local body = f:read("a")
	f:close()
	return body
end

function io.writefile(path, body)
	local f = io.open(path, "wb")
	if not f then return false end
	f:write(body)
	f:close()
	return true
end

-- ============================================================================
-- package / require
--
-- Modules are loaded as compiled bytecode: `load` takes an ljbc image, not
-- source, because compiling source needs the compiler itself, which does not
-- run on lj yet. Build modules with `lj compile mod.lua`.
-- ============================================================================

package = {
	path = "./?.ljbc;./?/init.ljbc",
	loaded = { bit = bit },
	preload = {},
}

function loadfile(path)
	local image = io.readfile(path)
	if not image then return nil, "cannot open " .. path end
	return load(image, path)
end

function dofile(path)
	local fn, err = loadfile(path)
	if not fn then error(err) end
	return fn()
end

--- Turns "a.b" into every candidate path in package.path.
local function searchPaths(name)
	local base = string.gsub(name, "%.", "/")
	local paths = {}
	for pattern in string.gmatch(package.path, "[^;]+") do
		paths[#paths + 1] = string.gsub(pattern, "%?", base)
	end
	return paths
end

function require(name)
	local cached = package.loaded[name]
	if cached ~= nil then return cached end

	local fn = package.preload[name]
	if not fn then
		local tried = {}
		for _, path in ipairs(searchPaths(name)) do
			local image = io.readfile(path)
			if image then
				local chunk, err = load(image, path)
				if not chunk then error("error loading module '" .. name .. "': " .. err) end
				fn = chunk
				break
			end
			tried[#tried + 1] = "no file '" .. path .. "'"
		end
		if not fn then
			error("module '" .. name .. "' not found:\n\t" .. table.concat(tried, "\n\t"))
		end
	end

	local result = fn(name)
	if result == nil then result = true end
	package.loaded[name] = result
	return result
end
