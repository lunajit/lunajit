-- The parts of the standard library that do not need to be in C.
--
-- This chunk is compiled to bytecode at build time, embedded in the `lj`
-- binary, and run once before the user's chunk. The C primitives arrive as the
-- chunk's argument rather than as globals, so nothing lands in _G unless this
-- file puts it there.

local raw = ...

string = raw.string
type, next, unpack, error, pcall, load = raw.type, raw.next, raw.unpack, raw.error, raw.pcall, raw.load
loadstring = raw.load  -- the C load accepts both ljbc images and source
loadbc = raw.loadbc    -- like load, but returns the ljbc image (the JIT's input)
setmetatable, getmetatable, tonumber = raw.setmetatable, raw.getmetatable, raw.tonumber
rawget, rawset, rawlen, rawequal = raw.rawget, raw.rawset, raw.rawlen, raw.rawequal

local rawtostring = raw.rawtostring
local byte, char, sub = string.byte, string.char, string.sub

-- ============================================================================
-- ffi
--
-- The foreign function interface: ffi.lib() / lib:bind() / ffi.fn() /
-- ffi.struct() in vm.c. ctypes are callable and construct cdata. Arithmetic
-- on cdata keeps the cdata's type, so u32 math wraps like C. Everything below
-- this section is pure Lua on top of it.
-- ============================================================================

ffi = raw.ffi

-- jit.on()/jit.off() natives; the JIT bundle replaces this table with the
-- Lua-side jit module, which re-exposes them.
jit = raw.jit

-- The built-in types (ffi.f64, ffi.u32, ffi.ptr, ffi.str, ffi.void, ...)
-- come from the C side. Types are values: they work anywhere a type is
-- expected — ffi.cast, struct fields, ffi.fn signatures — and calling one
-- constructs a cdata. Type identity is value equality; types have no names.

--- Casts `val` to the ctype `ty` (ffi.u32, ffi.ptr, a struct type, ...).
--- Same as calling the type directly; exists for LuaJIT familiarity.
function ffi.cast(ty, val)
	return ty(val)
end

-- The one libc handle the whole standard library shares (math, os, io).
-- lj links libc and libm, so the process namespace has every symbol.
local libc = ffi.lib("c", {
	-- math
	floor = ffi.fn({ ffi.f64 }, ffi.f64), ceil = ffi.fn({ ffi.f64 }, ffi.f64),
	sqrt  = ffi.fn({ ffi.f64 }, ffi.f64), sin  = ffi.fn({ ffi.f64 }, ffi.f64),
	cos   = ffi.fn({ ffi.f64 }, ffi.f64), tan  = ffi.fn({ ffi.f64 }, ffi.f64),
	exp   = ffi.fn({ ffi.f64 }, ffi.f64), log  = ffi.fn({ ffi.f64 }, ffi.f64),
	atan  = ffi.fn({ ffi.f64 }, ffi.f64), rand = ffi.fn({}, ffi.i32),
	-- os
	clock = ffi.fn({}, ffi.i64), time = ffi.fn({ ffi.ptr }, ffi.i64),
	exit  = ffi.fn({ ffi.i32 }, ffi.void),
	-- io
	fopen   = ffi.fn({ ffi.str, ffi.str }, ffi.ptr),
	fdopen  = ffi.fn({ ffi.i32, ffi.str }, ffi.ptr),
	fclose  = ffi.fn({ ffi.ptr }, ffi.i32),
	fread   = ffi.fn({ ffi.ptr, ffi.u64, ffi.u64, ffi.ptr }, ffi.u64),
	fwrite  = ffi.fn({ ffi.ptr, ffi.u64, ffi.u64, ffi.ptr }, ffi.u64),
	fseek   = ffi.fn({ ffi.ptr, ffi.i64, ffi.i32 }, ffi.i32),
	ftell   = ffi.fn({ ffi.ptr }, ffi.i64),
	fflush  = ffi.fn({ ffi.ptr }, ffi.i32),
	fgetc   = ffi.fn({ ffi.ptr }, ffi.i32),
	setvbuf = ffi.fn({ ffi.ptr, ffi.ptr, ffi.i32, ffi.u64 }, ffi.i32),
	malloc  = ffi.fn({ ffi.u64 }, ffi.ptr),
	realloc = ffi.fn({ ffi.ptr, ffi.u64 }, ffi.ptr),
	free    = ffi.fn({ ffi.ptr }, ffi.void),
	memcpy  = ffi.fn({ ffi.ptr, ffi.ptr, ffi.u64 }, ffi.ptr),
	-- GNU libc's bounded byte search.  The explicit lengths make it safe for
	-- Lua strings containing NUL bytes.
	memmem  = ffi.fn({ ffi.ptr, ffi.u64, ffi.ptr, ffi.u64 }, ffi.ptr),
})

--- Returns an array type: `n` elements of `ty` laid out contiguously, like
--- a C `ty[n]`. Calling the type allocates zeroed owned memory (freed when
--- the array becomes unreachable) or, given a table, initializes elements
--- 0..#init-1 from it; calling it with a pointer or address views that
--- memory instead, like ffi.cast. Indexing is 0-based and bounds-checked —
--- for unchecked access, index a refined pointer (ffi.ptr(ty)) directly.
function ffi.array(ty, n)
	if type(n) ~= "number" or n < 0 or n % 1 ~= 0 then
		error("ffi.array expects a length", 2)
	end
	local ptrty = ffi.ptr(ty)
	local size = ffi.sizeof(ty) * n
	local arraymt
	arraymt = {
		__index = function(self, i)
			if type(i) ~= "number" or i % 1 ~= 0 or i < 0 or i >= n then
				error("ffi: array index out of bounds", 2)
			end
			return rawget(self, "_ptr")[i]
		end,
		__newindex = function(self, i, v)
			if type(i) ~= "number" or i % 1 ~= 0 or i < 0 or i >= n then
				error("ffi: array index out of bounds", 2)
			end
			rawget(self, "_ptr")[i] = v
		end,
		__len = function() return n end,
	}
	return setmetatable({ _type = ty, _n = n }, {
		__call = function(_, init)
			local p
			if init == nil or type(init) == "table" then
				p = ffi.cast(ptrty, libc.malloc(size > 0 and size or 1))
				ffi.gc(p, libc.free)
				ffi.fill(p, size, 0)
				if type(init) == "table" then
					local m = #init < n and #init or n
					for i = 1, m do p[i - 1] = init[i] end
				end
			else
				p = ffi.cast(ptrty, init)
			end
			return setmetatable({ _ptr = p }, arraymt)
		end,
	})
end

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

-- io.stdout exists only after the io section below runs; print looks it up
-- at call time, so this early definition is fine.
function print(...xs)
	for i = 1, xs.n do
		if i > 1 then io.stdout:write("\t") end
		io.stdout:write(tostring(xs[i]))
	end
	io.stdout:write("\n")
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

function xpcall(f, handler, ...)
	local ok, err = pcall(f, ...)
	if ok then return true, err end
	return false, handler(err)
end

-- ============================================================================
-- string.buffer
--
-- A growable byte buffer on libc memory, like LuaJIT's string.buffer.
-- Building a string with `..` allocates a fresh interned string per step,
-- which is quadratic; a buffer reserves space up front and allocates one
-- string at the end. table.concat and string.gsub build on it.
-- ============================================================================

local Buffer = {}
Buffer.__index = Buffer

-- b.ptr is the cdata that owns the block (ffi.gc frees it); b.addr is the
-- same address as a plain number, so put() does number arithmetic instead
-- of allocating a ptr cdata per call. The ffi accepts numbers as raw
-- addresses for ptr parameters.
local function bufferSetPtr(b, p)
	b.ptr = p
	b.addr = tonumber(ffi.u64(p))
end

--- Ensures room for `n` more bytes.
local function bufferReserve(b, n)
	if b.cap - b.len >= n then return end
	local cap = b.cap * 2
	while cap < b.len + n do cap *= 2 end
	ffi.gc(b.ptr, nil)   -- disarm before realloc frees the old block
	bufferSetPtr(b, ffi.gc(libc.realloc(b.ptr, cap), libc.free))
	b.cap = cap
end

local function bufferNew(size)
	size = size ?? 256
	local b = setmetatable({ len = 0, cap = size }, Buffer)
	bufferSetPtr(b, ffi.gc(libc.malloc(size), libc.free))
	return b
end

function Buffer:reserve(n)
	bufferReserve(self, n)
	return self
end

function Buffer:put(...xs)
	for i = 1, xs.n do
		local s = tostring(xs[i])
		local n = #s
		bufferReserve(self, n)
		libc.memcpy(self.addr + self.len, s, n)
		self.len += n
	end
	return self
end

function Buffer:len() return self.len end
function Buffer:reset() self.len = 0 return self end
function Buffer:tostring() return ffi.string(self.ptr, self.len) end
Buffer.__len = Buffer.len
Buffer.__tostring = Buffer.tostring

string.buffer = { new = bufferNew }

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
	i = i ?? 1
	local b = bufferNew(256)
	for k = i, j ?? #t do
		if k > i then b:put(sep) end
		b:put(tostring(t[k]))
	end
	return b:tostring()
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
--
-- The one-argument functions and rand come from libm/libc through the ffi
-- (lj links libm, so the process namespace already has every symbol).
-- ============================================================================

math = {}

math.floor, math.ceil, math.sqrt = libc.floor, libc.ceil, libc.sqrt
math.sin, math.cos, math.tan = libc.sin, libc.cos, libc.tan
math.exp, math.log, math.atan = libc.exp, libc.log, libc.atan

local floor = math.floor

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

local RAND_MAX = 2147483647   -- glibc and macOS agree

function math.random(m, n)
	local x = libc.rand() / (RAND_MAX + 1)
	if m == nil then return x end
	if n == nil then return floor(x * m) + 1 end
	return floor(m + x * (n - m + 1))
end

function math.randomseed() end

-- ============================================================================
-- os
--
-- clock, time and exit from libc through the ffi.
-- ============================================================================

os = {}

local CLOCKS_PER_SEC = ffi.os == "windows" and 1000 or 1000000

function os.clock() return libc.clock() / CLOCKS_PER_SEC end
function os.time() return libc.time(nil) end
function os.exit(code) libc.exit(code ?? 0) end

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
		-- Keep this in Lua rather than making it a VM primitive: libc is already
		-- available through ffi and a byte pointer preserves embedded NULs.
		local plen = #p
		if init > #s + 1 or plen > #s - init + 1 then return nil end
		local base = ffi.cast(ffi.ptr, s)
		local start = base + (init - 1)
		local hit = libc.memmem(start, #s - init + 1, p, plen)
		if not hit then return nil end
		-- Pointer subtraction returns a small byte offset directly, preserving
		-- ASLR bits internally instead of converting either address to a number.
		local from = init + (hit - start)
		return from, from + plen - 1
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
	local out, pos, count = bufferNew(#s), 1, 0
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
			local pb = bufferNew(#repl)
			local i = 1
			while i <= #repl do
				local c = byte(repl, i)
				if c == 37 then
					local d = byte(repl, i + 1)
					pb:put(d == 48 ? whole : (d == 37 ? "%" : tostring(vals[d - 48])))
					i += 2
				else
					pb:put(sub(repl, i, i))
					i += 1
				end
			end
			piece = pb:tostring()
		end

		out:put(sub(s, pos, from - 1), piece == nil or piece == false ? whole : tostring(piece))
		count += 1
		if to < from then
			out:put(sub(s, from, from))
			pos = from + 1
		else
			pos = to + 1
		end
		if pos > #s + 1 then break end
	end
	out:put(sub(s, pos))
	return out:tostring(), count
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
-- The LuaJIT bit library, built on ffi u32 cdata: casting to u32 gives exact
-- 32-bit wraparound that raw doubles cannot represent. Results come back as
-- signed 32-bit Lua numbers, like LuaJIT.
-- ============================================================================

bit = {}

local u32ct, i32ct = ffi.u32, ffi.i32

--- A u32 cdata as a signed 32-bit Lua number.
local function s32(x) return tonumber(i32ct(x)) end

function bit.tobit(x) return s32(u32ct(x)) end

function bit.band(a, ...xs)
	local acc = u32ct(a)
	for i = 1, xs.n do acc = acc & u32ct(xs[i]) end
	return s32(acc)
end

function bit.bor(a, ...xs)
	local acc = u32ct(a)
	for i = 1, xs.n do acc = acc | u32ct(xs[i]) end
	return s32(acc)
end

function bit.bxor(a, ...xs)
	local acc = u32ct(a)
	for i = 1, xs.n do acc = acc ~ u32ct(xs[i]) end
	return s32(acc)
end

function bit.bnot(x) return s32(~u32ct(x)) end

-- Shift counts wrap modulo 32, matching LuaJIT.
function bit.lshift(x, n) return s32(u32ct(x) << (n % 32)) end
function bit.rshift(x, n) return s32(u32ct(x) >> (n % 32)) end      -- logical
function bit.arshift(x, n) return s32(i32ct(x) ~>> (n % 32)) end    -- arithmetic

function bit.rol(x, n)
	n = n % 32
	return bit.bor(bit.lshift(x, n), bit.rshift(x, 32 - n))
end

function bit.ror(x, n) return bit.rol(x, -n) end

-- ============================================================================
-- io
--
-- Built on libc through the ffi: FILE* streams from fdopen (standard
-- descriptors) and fopen (paths). The standard streams are made unbuffered
-- so they mix safely with the VM's own writes. Buffers come from malloc and
-- become lj strings through ffi.string; like the VM arena, they are never
-- freed.
-- ============================================================================

local IO_UNBUFFERED = 2   -- _IONBF on every supported libc

-- One shared, growable read buffer.  ffi.gc hands it back to libc when the
-- buffer is collected; ensureBuf disarms the old pointer before realloc
-- frees it, then re-arms the new one.
local bufCap = 4096
local buf = ffi.gc(libc.malloc(bufCap), libc.free)

local function ensureBuf(n)
	if n > bufCap then
		ffi.gc(buf, nil)
		buf = ffi.gc(libc.realloc(buf, n), libc.free)
		bufCap = n
	end
end

local WHENCE = { set = 0, cur = 1, ['end'] = 2 }

local File = {}
File.__index = File
File.__name = "FILE*"

function File.__tostring(f)
	return f.stream and ("file (" .. tostring(f.stream) .. ")") or "file (closed)"
end

local function wrap(stream)
	return setmetatable({ stream = stream }, File)
end

local function checkOpen(f)
	if not f.stream then error("attempt to use a closed file") end
	return f.stream
end

--- Reads the whole stream in bufCap-sized chunks.
local function readAll(stream)
	local parts = {}
	while true do
		local got = libc.fread(buf, 1, bufCap, stream)
		if got == 0 then break end
		parts[#parts + 1] = ffi.string(buf, got)
		if got < bufCap then break end
	end
	return table.concat(parts)
end

--- Reads one line; keeps the newline when `keep` is set.
local function readLine(stream, keep)
	local chars = {}
	local gotAny = false
	while true do
		local ch = libc.fgetc(stream)
		if ch == -1 then break end
		gotAny = true
		if ch == 10 then
			if keep then chars[#chars + 1] = "\n" end
			break
		end
		chars[#chars + 1] = char(ch)
	end
	if not gotAny and #chars == 0 then return nil end
	return table.concat(chars)
end

--- Reads one format: "a", "l", "L", "n" (each also accepted as "*a" etc.)
--- or a byte count.
local function readOne(stream, fmt)
	if type(fmt) == "number" then
		if fmt <= 0 then return "" end
		ensureBuf(fmt)
		local got = libc.fread(buf, 1, fmt, stream)
		return got > 0 and ffi.string(buf, got) or nil
	end

	local spec = string.sub(fmt, 1, 1) == "*" ? string.sub(fmt, 2, 2) : string.sub(fmt, 1, 1)
	if spec == "a" then return readAll(stream) end
	if spec == "l" then return readLine(stream, false) end
	if spec == "L" then return readLine(stream, true) end
	if spec == "n" then
		-- Consume a numeral one byte at a time, then put back the byte that
		-- ended it.
		local text = ""
		while true do
			local ch = libc.fgetc(stream)
			if ch == -1 then break end
			local c = char(ch)
			if string.match(c, "%s") and text == "" then continue end
			if string.match(c, "[%d%.%+%-eExXaAbBcCdDfF]") then
				text ..= c
			else
				libc.fseek(stream, -1, WHENCE.cur)
				break
			end
		end
		return tonumber(text)
	end
	error("invalid format '" .. tostring(fmt) .. "'")
end

function File:read(...xs)
	local stream = checkOpen(self)
	if xs.n == 0 then return readLine(stream, false) end
	local out = {}
	for i = 1, xs.n do out[i] = readOne(stream, xs[i]) end
	return unpack(out, 1, xs.n)
end

function File:write(...xs)
	local stream = checkOpen(self)
	for i = 1, xs.n do
		local v = xs[i]
		if type(v) ~= "string" and type(v) ~= "number" then
			error("bad argument to 'write' (string expected)")
		end
		local s = tostring(v)
		libc.fwrite(s, 1, #s, stream)
	end
	return self
end

function File:lines(...xs)
	local stream = checkOpen(self)
	local fmt = xs.n > 0 ? xs[1] : "l"
	return function() return readOne(stream, fmt) end
end

function File:seek(whence, offset)
	local stream = checkOpen(self)
	local w = WHENCE[whence ?? "cur"]
	if not w then return nil, "invalid whence" end
	if libc.fseek(stream, offset ?? 0, w) ~= 0 then return nil, "seek failed" end
	return libc.ftell(stream)
end

function File:flush()
	libc.fflush(checkOpen(self))
	return self
end

function File:close()
	if self.stream then
		libc.fclose(self.stream)
		self.stream = nil
	end
	return true
end

function File:setvbuf() return true end

local function stdStream(fd, mode)
	local stream = libc.fdopen(fd, mode)
	libc.setvbuf(stream, nil, IO_UNBUFFERED, 0)
	return wrap(stream)
end

io = { stdin = stdStream(0, "r"), stdout = stdStream(1, "w"), stderr = stdStream(2, "w") }

local defaultIn, defaultOut = io.stdin, io.stdout

function io.open(path, mode)
	local stream = libc.fopen(path, mode ?? "r")
	if not stream then return nil, "cannot open " .. path end
	return wrap(stream)
end

function io.type(v)
	if type(v) ~= "table" or getmetatable(v) ~= File then return nil end
	return v.stream and "file" or "closed file"
end

function io.input(f)
	if f ~= nil then defaultIn = type(f) == "string" ? assert(io.open(f, "r")) : f end
	return defaultIn
end

function io.output(f)
	if f ~= nil then defaultOut = type(f) == "string" ? assert(io.open(f, "w")) : f end
	return defaultOut
end

function io.read(...) return defaultIn:read(...) end
function io.write(...) return defaultOut:write(...) end
function io.close(f) return (f ?? defaultOut):close() end
function io.flush() return defaultOut:flush() end

function io.lines(path, ...xs)
	if path == nil then return defaultIn:lines() end
	local f = assert(io.open(path, "r"))
	local fmt = xs.n > 0 ? xs[1] : "l"
	return function()
		local v = readOne(checkOpen(f), fmt)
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
-- Modules are loaded as compiled bytecode (.ljbc) from package.path; `load`
-- accepts both images and source, so package.preload chunks and anything
-- loadstring() produces work too.
-- ============================================================================

package = {
	path = "./?.ljbc;./?/init.ljbc",
	loaded = { bit = bit, ffi = ffi, ["string.buffer"] = string.buffer },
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
