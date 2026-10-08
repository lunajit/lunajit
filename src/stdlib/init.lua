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

--- The identity of this runtime.  Both names are deliberately lj's own: the
--- Lua-side jit bundle decides whether it is running on lj or on the host
--- toolchain by testing `jit.version == nil` (see src/jit/init.lua), so
--- claiming LuaJIT's field name here would send the bundle down its
--- host path and leave the VM with no jit._hot to call.
_VERSION = "lj"
lj = { version = "0.1.0" }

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
	getenv = ffi.fn({ ffi.str }, ffi.str),
	remove = ffi.fn({ ffi.str }, ffi.i32), rename = ffi.fn({ ffi.str, ffi.str }, ffi.i32),
	strlen = ffi.fn({ ffi.str }, ffi.u64),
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

--- Appends a string without coercion: table.concat's elements render
--- through rawtostring, never a __tostring metamethod.
local function bufferPutRaw(b, s)
	local n = #s
	bufferReserve(b, n)
	libc.memcpy(b.addr + b.len, s, n)
	b.len += n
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

table = {
	unpack = unpack,
	new = raw.table.new,
	clone = raw.table.clone,
	seal = raw.table.seal,
	freeze = raw.table.freeze,
}

--- (uint32_t)x for the concat index arguments: coerce, truncate, wrap,
--- exactly like the C (uint32_t)toNum the native used.  The truncation uses
--- the VM's own % operator (never math.floor: a chunk being compiled may
--- have shadowed it, and this runs at compile time — the asm and the JIT
--- use table.concat).
local function u32(x, what)
	x = tonumber(x)
	if not x then error(what, 3) end
	return (x - x % 1) % 4294967296
end

--- Concatenates t[i] .. sep .. t[i+1] .. in raw order.  Elements and the
--- separator render like tostring without __tostring (numbers, nil,
--- booleans, cdata, and the "table: ptr" form for everything else), and
--- the reads are raw: no __index / __len metamethods.  Pure Lua, building
--- into one buffer so the result is a single allocation.
---
--- A plain table (no metatable) is indexed raw, so t[k] is exact and the
--- JIT's compiled GETTAB fast path inlines the array load; metatabled
--- tables take the rawget path.  The buffer state lives in locals so the
--- hot loop makes no table accesses of its own — the memcpy is the only
--- call per piece, and it resolves to a bare machine-code call (libc is an
--- upvalue the JIT reflects at compile time).
---
--- Sizing the buffer up front from a first pass over the elements was tried
--- and measured *slower* — 215 us/rep against 190 for this grow-as-you-go
--- version over 5000 pieces (docs/jit.md).  That pass costs one array load,
--- one `type` test and one `#` per element, which is more than the ten
--- `realloc`s and the per-piece capacity test it removes.
function table.concat(t, sep, i, j)
	if type(t) ~= "table" then error("table.concat expects a table", 2) end
	sep = sep ?? ""
	i = i ?? 1
	j = j ?? rawlen(t)
	if type(sep) ~= "string" then sep = rawtostring(sep) end
	i = u32(i, "table.concat index expects a number")
	j = u32(j, "table.concat index expects a number")
	local out = bufferNew(64)
	local mt = getmetatable(t)
	local addr, len, cap = out.addr, out.len, out.cap
	local nsep = #sep
	for k = i, j do
		if k ~= i and nsep > 0 then
			if len + nsep > cap then
				out.len = len   -- bufferReserve measures from the field
				bufferReserve(out, nsep)
				addr, cap = out.addr, out.cap   -- len is unchanged by a grow
			end
			libc.memcpy(addr + len, sep, nsep)
			len = len + nsep
		end
		local v
		if mt then v = rawget(t, k) else v = t[k] end
		if type(v) ~= "string" then v = rawtostring(v) end
		local n = #v
		if len + n > cap then
			out.len = len
			bufferReserve(out, n)
			addr, cap = out.addr, out.cap
		end
		libc.memcpy(addr + len, v, n)
		len = len + n
	end
	out.len = len
	return out:tostring()
end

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
-- clock, time, exit, getenv, remove and rename from libc through the ffi.
-- ============================================================================

os = {}

local CLOCKS_PER_SEC = ffi.os == "windows" and 1000 or 1000000

function os.clock() return libc.clock() / CLOCKS_PER_SEC end
function os.time() return libc.time(nil) end
function os.exit(code) libc.exit(code ?? 0) end

--- The value of an environment variable, or nil when it is not set.  libc's
--- getenv returns a NUL-terminated C string, which ffi.string copies; the
--- length comes from strlen because the value is not known to be NUL-free.
function os.getenv(name)
	local p = libc.getenv(name)
	if not p or p == 0 then return nil end
	return ffi.string(p, libc.strlen(p))
end

function os.remove(path) return libc.remove(path) == 0 end
function os.rename(from, to) return libc.rename(from, to) == 0 end

-- ============================================================================
-- string
-- ============================================================================

function string.len(s) return #s end

-- These three build their result through a string.buffer, not by `..=` in the
-- loop.  Concatenating is quadratic: every step copies everything written so
-- far, so `string.rep("x", 80000)` spent 3.5 seconds and allocated 3.2 GB of
-- intermediate strings where one allocation is needed.  The rule in
-- docs/rationale.md says exactly this, and these three were the standard
-- library's own counter-examples to it.
function string.rep(s, n, sep)
	n = math.floor(tonumber(n) or error("string.rep expects a number", 2))
	if n <= 0 then return "" end
	local seplen = sep ~= nil and #tostring(sep) or 0
	local out = bufferNew(#s * n + seplen * (n - 1))
	for i = 1, n do
		if i > 1 and seplen > 0 then out:put(sep) end
		out:put(s)
	end
	return out:tostring()
end

function string.reverse(s)
	local n = #s
	local out = bufferNew(n)
	for i = n, 1, -1 do out:put(sub(s, i, i)) end
	return out:tostring()
end

local function shiftCase(s, from, to, delta)
	local out = bufferNew(#s)
	for i = 1, #s do
		local c = byte(s, i)
		out:put((c >= from and c <= to) ? char(c + delta) : sub(s, i, i))
	end
	return out:tostring()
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

--- Decodes a string into a 1-based array of byte values.  string.byte
--- returns at most NRET values per call, so long strings decode in 64-byte
--- chunks; the matcher then scans the array, never crossing into a C call
--- per byte.  Returns the array and its length.
local function strBytes(s)
	local len = #s
	-- Preallocate: the matcher's scan fills the array by index, and the
	-- doubling realloc chain would copy the whole table several times.
	local t = table.new(len)
	local i = 1
	while i <= len do
		local j = i + 63 < len and i + 63 or len
		local vals = { byte(s, i, j) }
		for k = 1, #vals do t[i + k - 1] = vals[k] end
		i = j + 1
	end
	return t, len
end

-- ============================================================================
-- Pattern matching
--
-- A pattern is compiled once into an item list, then matched by a single
-- loop (doFind). The scan never calls a helper per byte, so it is fast both
-- interpreted and jitted: the JIT compiles doFind into one machine-code
-- loop with no calls on the hot path.
--
-- A matchable item is { lo, hi, neg, nr, q, ranges }: the first byte range
-- inline, the extra ranges (when nr > 1) in `ranges`, neg negates the whole
-- class, and q is the quantifier: 0 none, 1 '?', 2 '*', 3 '+', 4 '-'.  The
-- remaining items are { 5 } for '(', { 6 } for ')', { 7, n } for the %n
-- back-reference, and { 8 } for a trailing '$'.
--
-- Backtracking is explicit: a stack of retry states { si, pi, kind, nc,
-- opens }.  kind 0 resumes at (si, pi), kind 1 re-enters a lazy '-' item at
-- si, kind 2 is a capture-open marker whose pop ends the attempt.  The
-- capture snapshot (the count and the indices of the still-open captures at
-- push time) restores the capture list when a retry runs.
-- ============================================================================

-- Byte ranges of the classes %a %c %d %l %p %s %u %w %x, keyed by the
-- lowercase class byte. An uppercase class is the complement (the caller
-- negates it); an unknown class is a literal of that byte, exactly like
-- classMatch's fallthrough.
local CLASSES = {
	[97]  = { 65, 90, 97, 122 },                   -- %a
	[99]  = { 0, 31, 127, 127 },                   -- %c
	[100] = { 48, 57 },                            -- %d
	[108] = { 97, 122 },                           -- %l
	[112] = { 33, 47, 58, 64, 91, 96, 123, 126 },  -- %p
	[115] = { 9, 13, 32, 32 },                     -- %s
	[117] = { 65, 90 },                            -- %u
	[119] = { 48, 57, 65, 90, 97, 122 },           -- %w
	[120] = { 48, 57, 65, 70, 97, 102 },           -- %x
}

--- The flat ranges { lo, hi, lo, hi, ... } the class byte cl matches.  An
--- uppercase class returns the complement (everything the lowercase class
--- does not); an unknown class is a literal.  A trailing '%' (cl == nil)
--- raises the same comparison error classMatch would.
---@param cl number?
---@return number[]
local function classRanges(cl)
	local lo = cl >= 97 and cl <= 122 and 0 or 32
	local base = cl + lo
	local rs = CLASSES[base]
	if not rs then return { cl, cl } end
	if lo == 0 then return rs end
	local out = {}
	local prev = -1
	for k = 1, #rs, 2 do
		local a, b = rs[k], rs[k + 1]
		if a > prev + 1 then
			out[#out + 1] = prev + 1
			out[#out + 1] = a - 1
		end
		prev = b
	end
	if prev < 255 then
		out[#out + 1] = prev + 1
		out[#out + 1] = 255
	end
	return out
end

--- A matchable item from flat ranges { lo, hi, lo, hi, ... }.
---@param rs number[]
---@param neg number  1 to negate the whole class (a '^' set or %X class)
---@return table
local function rangesItem(rs, neg)
	local it = { rs[1], rs[2], neg, #rs / 2, 0, {} }
	if #rs > 2 then
		for j = 3, #rs do it[6][j - 2] = rs[j] end
	end
	return it
end

--- Compiles a pattern's bytes into the item list doFind walks.
---@param pb number[]  the pattern's bytes (from strBytes)
---@return table items
---@return boolean anchored
local function compilePattern(pb)
	local n = #pb
	local anchored = n >= 1 and pb[1] == 94
	local items = {}
	local i = anchored ? 2 : 1
	-- Whether the pattern can open captures (a `(` or a %n back-reference):
	-- a pattern without them never needs the capture machinery.
	local hasCaps = false
	while i <= n do
		local c = pb[i]
		local it
		if c == 40 then                          -- (
			it = { 5 }
			hasCaps = true
			i = i + 1
		elseif c == 41 then                      -- )
			it = { 6 }
			i = i + 1
		elseif c == 36 and i == n then           -- a '$' at the very end
			it = { 8 }
			i = i + 1
		elseif c == 37 then                      -- %
			local d = pb[i + 1]
			if d and d >= 49 and d <= 57 then    -- %1 .. %9
				it = { 7, d - 48 }
				hasCaps = true
			else
				it = rangesItem(classRanges(d), 0)
			end
			i = i + 2
		elseif c == 91 then                      -- a set
			local j = i + 1
			local neg = 0
			if pb[j] == 94 then neg = 1 j = j + 1 end
			local rs = {}
			if pb[j] == 93 then                  -- a leading ']' is literal
				rs[#rs + 1] = 93
				rs[#rs + 1] = 93
				j = j + 1
			end
			while pb[j] ~= 93 do
				if pb[j] == nil then error("malformed pattern (missing ']')") end
				local a = pb[j]
				if a == 37 then
					local cr = classRanges(pb[j + 1])
					for k = 1, #cr, 2 do
						rs[#rs + 1] = cr[k]
						rs[#rs + 1] = cr[k + 1]
					end
					j = j + 2
				elseif pb[j + 1] == 45 and pb[j + 2] ~= 93 then   -- a-b
					rs[#rs + 1] = a
					rs[#rs + 1] = pb[j + 2]
					j = j + 3
				else
					rs[#rs + 1] = a
					rs[#rs + 1] = a
					j = j + 1
				end
			end
			it = rangesItem(rs, neg)
			i = j + 1
		elseif c == 46 then                      -- . matches any byte
			it = { 0, 255, 0, 1, 0, {} }
			i = i + 1
		else                                     -- a literal byte
			it = { c, c, 0, 1, 0, {} }
			i = i + 1
		end
		local q = pb[i]
		if q == 63 and #it == 6 then it[5] = 1 i = i + 1
		elseif q == 42 and #it == 6 then it[5] = 2 i = i + 1
		elseif q == 43 and #it == 6 then it[5] = 3 i = i + 1
		elseif q == 45 and #it == 6 then it[5] = 4 i = i + 1
		end
		items[#items + 1] = it
	end
	return items, anchored, hasCaps
end

--- The capture-list snapshot for a retry state: the entry count and the
--- indices of the entries still open ({start, -1}).  On a retry, capsRestore
--- drops the entries appended after the snapshot and re-opens the rest.
---@return number nc
---@return number[]? opens
local function capsSnap(caps)
	local nc = #caps
	local opens
	if nc > 0 then
		for i = 1, nc do
			if caps[i][2] == -1 then
				if not opens then opens = {} end
				opens[#opens + 1] = i
			end
		end
	end
	return nc, opens
end

local function capsRestore(caps, nc, opens)
	if #caps > nc then
		for i = #caps, nc + 1, -1 do caps[i] = nil end
	end
	if opens then
		for j = 1, #opens do caps[opens[j]][2] = -1 end
	end
end

---@param sb number[]  the subject's bytes
---@param slen number
---@param items table  from compilePattern
---@param anchored boolean
---@param init number
local function doFind(sb, slen, items, anchored, init)
	local caps = {}
	local nitems = #items
	local si = init
	while true do
		local pi = 1
		local stack = {}
		local start = si   -- the attempt's start, for the return
		-- One attempt at position si: walk the items.  A failed check jumps
		-- to fail, which pops the next retry state; when the stack empties
		-- the attempt gives up and the scan moves to si + 1.
		::attempt::
		while true do
			local it = items[pi]
			if not it then return start, si - 1, caps end
			local kind = it[1]
			if kind == 5 then                          -- (
				stack[#stack + 1] = { 0, 0, 2, capsSnap(caps) }
				caps[#caps + 1] = { si, -1 }
				pi = pi + 1
			elseif kind == 6 then                      -- )
				local i = #caps
				while i >= 1 and caps[i][2] ~= -1 do i = i - 1 end
				if i < 1 then error("invalid pattern capture")
				else caps[i][2] = si - caps[i][1] end
				pi = pi + 1
			elseif kind == 7 then                      -- %n
				local cap = caps[it[2]]
				if not cap then error("invalid capture index") end
				local k = 0
				while k < cap[2] do
					if sb[cap[1] + k] ~= sb[si + k] then goto fail end
					k = k + 1
				end
				si = si + k   -- k, not cap[2]: an open capture (len -1) matches empty
				pi = pi + 1
			elseif kind == 8 then                      -- $
				if si > slen then return start, si - 1, caps end
				goto fail
			else
				local q = it[5]
				if q == 2 or q == 3 then
					-- Count the run of matching bytes (the hot loop: no calls
					-- per byte), then consume it.  The retries are armed
					-- lazily: one frame per shorter run, re-armed when it is
					-- popped, so a greedy run over the whole subject costs a
					-- single allocation no matter how long it is.
					local lo1, hi1, neg, nr, ranges = it[1], it[2], it[3], it[4], it[6]
					local n2 = 0
					while true do
						local c = sb[si + n2]
						if c == nil then break end
						local ok = c >= lo1 and c <= hi1
						if nr > 1 then
							local j = 1
							while j < nr * 2 - 2 do
								if c >= ranges[j] and c <= ranges[j + 1] then ok = true break end
								j = j + 2
							end
						end
						if neg == 1 then ok = not ok end
						if not ok then break end
						n2 = n2 + 1
					end
					if q == 3 and n2 == 0 then goto fail end
					-- lo: the last retry position, exclusive ('+' keeps one
					-- byte, so its retries stop one position later).
					local lo = q == 3 ? si : si - 1
					-- A trailing quantifier arms no retry: nothing can fail after
					-- the last item, so the retry state is dead weight.
					if pi < nitems and si + n2 - 1 > lo then
						local nc, opens = capsSnap(caps)
						stack[#stack + 1] = { si + n2 - 1, pi + 1, 3, nc, opens, lo }
					end
					si = si + n2
					pi = pi + 1
				else
					-- A single-byte check: no quantifier, '?', or the lazy '-'
					-- (which leaves the byte and re-enters here from its retry
					-- state when the shorter run fails).
					local c = sb[si]
					local ok = false
					if c ~= nil then
						ok = c >= it[1] and c <= it[2]
						local nr = it[4]
						if nr > 1 then
							local ranges = it[6]
							local j = 1
							while j < nr * 2 - 2 do
								if c >= ranges[j] and c <= ranges[j + 1] then ok = true break end
								j = j + 2
							end
						end
						if it[3] == 1 then ok = not ok end
					end
					if q == 0 then
						if not ok then goto fail end
						si = si + 1
					elseif q == 1 then
						if ok then
							if pi < nitems then stack[#stack + 1] = { si, pi + 1, 0, capsSnap(caps) } end
							si = si + 1
						end
					else                                   -- q == 4: the lazy '-'
						if ok then
							if pi < nitems then stack[#stack + 1] = { si + 1, pi, 1, capsSnap(caps) } end
						end
					end
					pi = pi + 1
				end
			end
		end
		::fail::
		local f = stack[#stack]
		if not f then
			if anchored or start > slen then return nil end
			si = start + 1
		else
			capsRestore(caps, f[4], f[5])
			stack[#stack] = nil
			if f[3] == 2 then
				-- A capture-open marker: its subtree failed.  Keep popping;
				-- the attempt only ends when the stack empties (the retry
				-- states a quantifier armed sit below this marker).
				goto fail
			else
				si, pi = f[1], f[2]
				if f[3] == 3 and si - 1 > f[6] then
					-- A greedy run's retry: try one byte fewer next time.
					stack[#stack + 1] = { si - 1, pi, 3, f[4], f[5], f[6] }
				end
				goto attempt
			end
		end
	end
end

--- doFind for patterns with no captures (see compilePattern): no capture
--- table, no capsSnap/capsRestore, and a lazy retry stack, so a simple
--- pattern's matches run with no per-match allocation at all.
---@param sb number[]
---@param slen number
---@param items table
---@param anchored boolean
---@param init number
---@return number? start
---@return number? to
local function doFindPlain(sb, slen, items, anchored, init)
	local nitems = #items
	local si = init
	while true do
		local pi = 1
		local stack
		local start = si
		::attempt::
		while true do
			local it = items[pi]
			if not it then return start, si - 1 end
			local kind = it[1]
			if kind == 8 then                          -- $
				if si > slen then return start, si - 1 end
				goto fail
			else
				local q = it[5]
				if q == 2 or q == 3 then
					-- Count the run of matching bytes, then consume it.
					local lo1, hi1, neg, nr, ranges = it[1], it[2], it[3], it[4], it[6]
					local n2 = 0
					while true do
						local c = sb[si + n2]
						if c == nil then break end
						local ok = c >= lo1 and c <= hi1
						if nr > 1 then
							local j = 1
							while j < nr * 2 - 2 do
								if c >= ranges[j] and c <= ranges[j + 1] then ok = true break end
								j = j + 2
							end
						end
						if neg == 1 then ok = not ok end
						if not ok then break end
						n2 = n2 + 1
					end
					if q == 3 and n2 == 0 then goto fail end
					local lo = q == 3 ? si : si - 1
					-- A trailing quantifier arms no retry: nothing can fail after
					-- the last item, so the retry state is dead weight.
					if pi < nitems and si + n2 - 1 > lo then
						local f = { si + n2 - 1, pi + 1, 3, lo }
						if stack then stack[#stack + 1] = f else stack = { f } end
					end
					si = si + n2
					pi = pi + 1
				else
					-- A single-byte check: no quantifier, '?', or the lazy '-'
					local c = sb[si]
					local ok = false
					if c ~= nil then
						ok = c >= it[1] and c <= it[2]
						local nr = it[4]
						if nr > 1 then
							local ranges = it[6]
							local j = 1
							while j < nr * 2 - 2 do
								if c >= ranges[j] and c <= ranges[j + 1] then ok = true break end
								j = j + 2
							end
						end
						if it[3] == 1 then ok = not ok end
					end
					if q == 0 then
						if not ok then goto fail end
						si = si + 1
					elseif q == 1 then
						if ok then
							if pi < nitems then
								local f = { si, pi + 1, 0 }
								if stack then stack[#stack + 1] = f else stack = { f } end
							end
							si = si + 1
						end
					else                                   -- q == 4: the lazy '-'
						if ok then
							if pi < nitems then
								local f = { si + 1, pi, 1 }
								if stack then stack[#stack + 1] = f else stack = { f } end
							end
						end
					end
					pi = pi + 1
				end
			end
		end
		::fail::
		local f = stack and stack[#stack]
		if not f then
			if anchored or start > slen then return nil end
			si = start + 1
		else
			stack[#stack] = nil
			si, pi = f[1], f[2]
			if f[3] == 3 and si - 1 > f[4] then
				-- A greedy run's retry: try one byte fewer next time.
				stack[#stack + 1] = { si - 1, pi, 3, f[4] }
			end
			goto attempt
		end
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
	local sb, slen = strBytes(s)
	local items, anchored, hasCaps = compilePattern(strBytes(p))
	local from, to
	if hasCaps then
		local caps
		from, to, caps = doFind(sb, slen, items, anchored, init)
		if not from then return nil end
		if #caps == 0 then return from, to end
		local vals = capValues(s, caps, from, to)
		return from, to, unpack(vals, 1, vals.n)
	end
	from, to = doFindPlain(sb, slen, items, anchored, init)
	if not from then return nil end
	return from, to
end

function string.match(s, p, init)
	local sb, slen = strBytes(s)
	local items, anchored, hasCaps = compilePattern(strBytes(p))
	local start = normInit(init, #s)
	if not hasCaps then
		local from, to = doFindPlain(sb, slen, items, anchored, start)
		if not from then return nil end
		return sub(s, from, to)
	end
	local from, to, caps = doFind(sb, slen, items, anchored, start)
	if not from then return nil end
	local vals = capValues(s, caps, from, to)
	return unpack(vals, 1, vals.n)
end

function string.gmatch(s, p)
	-- The pattern compiles once; the iterator then scans the subject.  A
	-- pattern without captures gets a lean iterator: no capture table, no
	-- capValues/unpack per match, just the matched substring.
	local items, anchored, hasCaps = compilePattern(strBytes(p))
	local pos = 1
	if not hasCaps then
		-- A single greedy class item (e.g. "[^,]+", "%d*"): scan with the
		-- item's fields as plain locals, no items-table walk, no retry stack,
		-- and no per-match doFindPlain call. The class shape is known here, so
		-- the neg/ranges checks hoist out of the per-byte loop into the choice
		-- of loop body; the common single-range shapes scan with two compares
		-- per byte.
		if not anchored and #items == 1 then
			local it = items[1]
			local q = it[5]
			if q == 2 or q == 3 then
				-- The scan reads the subject's own bytes through a pointer
				-- (zero-copy): the interpreter and the JIT both fast-path a
				-- byte-pointer cdata index to a raw load.
				local slen = #s
				local sbp = ffi.cast(ffi.ptr(ffi.u8), s)
				local lo1, hi1, neg, nr, ranges = it[1], it[2], it[3], it[4], it[6]
				if nr == 1 and neg == 1 then
					-- A negated range (e.g. "[^,]+"): match bytes outside [lo1, hi1].
					-- sbp is zero-based (sbp[0] is the first byte), so position i
					-- lives at sbp[i - 1].  A libc memchr per match was tried twice
					-- and measured slower both times: the ffi call is a foreign
					-- call, and its marshalling costs more per match than the
					-- per-byte scan it replaces, while the per-byte scan is
					-- inline loads.  The second attempt ran the scan through a
					-- refined pointer and a bounded memchr over the *delimiter*
					-- (the natural shape for "[^X]+"): 46 us for one match,
					-- 12.4 ms for the benchmark's 5000.  Do not retry without a
					-- compiled iterator to call memchr from.
					-- The match is handed back through `got` and a single
					-- break rather than an early return: both a return and a
					-- `return sub(...)` (a CALL with c == 0) inside the loop
					-- body keep a region from compiling, so the scan above
					-- stayed interpreted while the loop was hot.
					return function()
						local got
						while pos <= slen + 1 do
							local n2 = 0
							while true do
								if pos + n2 > slen then break end
								local c = sbp[pos + n2 - 1]
								if c >= lo1 and c <= hi1 then break end
								n2 = n2 + 1
							end
							local from = pos
							if q == 3 and n2 == 0 then
								-- '+' needs at least one byte: skip and rescan.
								pos = pos + 1
							else
								pos = pos + (n2 > 0 and n2 or 1)
								got = sub(s, from, from + n2 - 1)
								break
							end
						end
						return got
					end
				elseif nr == 1 then
					-- A plain range (e.g. "%d+"): match bytes inside [lo1, hi1].
					-- Same shape as the negated range above: see the note there.
					return function()
						local got
						while pos <= slen + 1 do
							local n2 = 0
							while true do
								if pos + n2 > slen then break end
								local c = sbp[pos + n2 - 1]
								if c < lo1 or c > hi1 then break end
								n2 = n2 + 1
							end
							local from = pos
							if q == 3 and n2 == 0 then
								pos = pos + 1
							else
								pos = pos + (n2 > 0 and n2 or 1)
								got = sub(s, from, from + n2 - 1)
								break
							end
						end
						return got
					end
				else
					-- A set with ranges: the first range is in lo1/hi1, the walk
					-- adds the rest (ranges holds the pairs after the first).
					-- Same shape as the negated range above: see the note there.
					return function()
						local got
						while pos <= slen + 1 do
							local n2 = 0
							while true do
								if pos + n2 > slen then break end
								local c = sbp[pos + n2 - 1]
								local ok = c >= lo1 and c <= hi1
								local j = 1
								while j < nr * 2 - 2 do
									if c >= ranges[j] and c <= ranges[j + 1] then ok = true break end
									j = j + 2
								end
								if neg == 1 then ok = not ok end
								if not ok then break end
								n2 = n2 + 1
							end
							local from = pos
							if q == 3 and n2 == 0 then
								pos = pos + 1
							else
								pos = pos + (n2 > 0 and n2 or 1)
								got = sub(s, from, from + n2 - 1)
								break
							end
						end
						return got
					end
				end
			end
		end
		-- The generic scan needs a decodable byte array: build it lazily, so
		-- the fast path above never copies the subject.
		local sb, slen = strBytes(s)
		return function()
			while pos <= slen + 1 do
				local from, to = doFindPlain(sb, slen, items, anchored, pos)
				if not from then return nil end
				pos = to < from ? from + 1 : to + 1
				local r = sub(s, from, to)   -- one value: see the note above
				return r
			end
		end
	end
	local sb, slen = strBytes(s)
	return function()
		while pos <= slen + 1 do
			local from, to, caps = doFind(sb, slen, items, anchored, pos)
			if not from then return nil end
			pos = to < from ? from + 1 : to + 1
			local vals = capValues(s, caps, from, to)
			return unpack(vals, 1, vals.n)
		end
	end
end

function string.gsub(s, p, repl, limit)
	limit = limit ?? -1
	local sb, slen = strBytes(s)
	local items, anchored, hasCaps = compilePattern(strBytes(p))
	local out, pos, count = bufferNew(#s), 1, 0
	while count ~= limit do
		local from, to
		local caps
		if hasCaps then
			from, to, caps = doFind(sb, slen, items, anchored, pos)
		else
			from, to = doFindPlain(sb, slen, items, anchored, pos)
		end
		if not from then break end
		-- The captures table (nil for a capture-free pattern, where vals[1]
		-- would just be the whole match).
		local vals = hasCaps and capValues(s, caps, from, to) or nil
		local whole = sub(s, from, to)

		local piece
		if type(repl) == "function" then
			if vals then piece = repl(unpack(vals, 1, vals.n)) else piece = repl(whole) end
		elseif type(repl) == "table" then
			if vals then piece = repl[vals[1]] else piece = repl[whole] end
		else
			local pb = bufferNew(#repl)
			local i = 1
			while i <= #repl do
				local c = byte(repl, i)
				if c == 37 then
					local d = byte(repl, i + 1)
					pb:put(d == 48 ? whole : (d == 37 ? "%" : tostring(vals and vals[d - 48])))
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

--- Turns "a.b" into every candidate path in the module search path.
---
--- LUA_PATH overrides package.path when set and non-empty, as it does for PUC
--- Lua and LuaJIT.  lj's own modules are compiled into the binary and reach
--- require() through package.preload, so this only affects user code — but a
--- Lua that silently ignores LUA_PATH surprises anyone embedding lj in a
--- larger tool.
local function searchPaths(name)
	local base = string.gsub(name, "%.", "/")
	local path = package.path
	local override = os.getenv and os.getenv("LUA_PATH")
	if override and override ~= "" then path = override end
	local paths = {}
	for pattern in string.gmatch(path, "[^;]+") do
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
