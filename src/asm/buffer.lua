-- The assembler's byte buffer and output stage.  Only this module knows how
-- bytes are stored: an ffi array under LuaJIT, a malloc'd block under lj's
-- ffi, and a plain table under PUC Lua.  u8/un/pos below are the only code
-- that knows which; the other asm modules bind them to locals once at load
-- time, so emitting a byte never crosses a module boundary.
--
-- The rest of the assembler lives in encode.lua (REX/ModRM/SIB), mem.lua
-- (data movement and integer ALU), sse.lua (scalar double and conversions)
-- and control.lua (stack, calls, jumps and labels); init.lua assembles them
-- into the `lj.asm` table.  UNITS.md U28.

local M = {}

-- A single table representation was measured against the native one on the
-- assembler's ~100-op chunk workload (200 compiles): the table buffer was
-- 60-78% slower on lj and ~6% slower on the LuaJIT host, so the branches stay.
local ffiLibc
local function libc()
	if not ffiLibc then
		ffiLibc = ffi.lib("c", {
			malloc = ffi.fn({ ffi.u64 }, ffi.ptr),
			realloc = ffi.fn({ ffi.ptr, ffi.u64 }, ffi.ptr),
			free = ffi.fn({ ffi.ptr }, ffi.void),
		})
	end
	return ffiLibc
end

--- Creates the storage half of an assembler; init.lua adds the metatable.
---@return table
function M.new()
	local a = { labels = {}, fixups = {} }
	if type(ffi) == "table" and type(ffi.new) == "function" then
		a.buf, a.cap, a.len = ffi.new("uint8_t[4096]"), 4096, 0
	elseif type(ffi) == "table" and type(ffi.lib) == "function" then
		local c = libc()
		a.buf = ffi.gc(ffi.cast(ffi.ptr(ffi.u8), c.malloc(4096)), c.free)
		a.realloc, a.free, a.cap, a.len = c.realloc, c.free, 4096, 0
	else
		a.byteTable, a.len = {}, 0
	end
	return a
end

-- ---------------------------------------------------------------- bytes

-- Grow the ffi buffer until `need` more bytes fit. Doubling matches the old
-- per-byte growth in u8: starting from a full buffer the resulting capacity is
-- the same. The finalizer is disarmed around realloc because the block may
-- move, and the old address must not be freed afterwards.
local function reserve(a, need)
	local cap = a.cap
	repeat cap = cap * 2 until cap >= a.len + need
	if a.realloc then
		ffi.gc(a.buf, nil)
		a.buf = ffi.gc(ffi.cast(ffi.ptr(ffi.u8), a.realloc(a.buf, cap)), a.free)
	else
		local grown = ffi.new("uint8_t[?]", cap)
		ffi.copy(grown, a.buf, a.len)
		a.buf = grown
	end
	a.cap = cap
end

--- Appends one byte.
function M.u8(a, v)
	if v < 0 or v > 255 then v = v % 256 end
	if a.buf then
		if a.len == a.cap then reserve(a, 1) end
		a.buf[a.len] = v
		a.len = a.len + 1
	else
		a.len = a.len + 1
		a.byteTable[a.len] = v
	end
end

-- Little-endian, n bytes, wrapping mod 2^(8n): Lua's % is non-negative, so a
-- negative operand produces the right two's-complement bytes. Writes the
-- bytes in place and advances a.len once; this is the innermost compile-time
-- path, so it deliberately avoids n calls into u8.
--- Appends `v` as n little-endian bytes.
function M.un(a, v, n)
	if a.buf then
		local i = a.len
		if i + n > a.cap then reserve(a, n) end
		for k = 0, n - 1 do
			local lo = v % 256
			a.buf[i + k] = lo
			v = (v - lo) / 256
		end
		a.len = i + n
	else
		local i = a.len + 1
		for k = 0, n - 1 do
			local lo = v % 256
			a.byteTable[i + k] = lo
			v = (v - lo) / 256
		end
		a.len = i + n - 1
	end
end

--- Current code length.
function M.pos(a) return a.len or #a.byteTable end

-- Register object to its number; plain numbers (opcode extensions) pass through.
---@param r any
---@return any
function M.rn(r) return type(r) == "table" and r.n or r end

---@param v number
---@return boolean
function M.fits8(v) return v >= -128 and v <= 127 end
---@param v number
---@return boolean
function M.fits32(v) return v >= -2147483648 and v <= 2147483647 end

-- ---------------------------------------------------------------- output

--- Current code length (alias of pos).
M.size = M.pos

--- Patches the label fixups. rel32 is relative to the end of the operand.
local function resolve(a)
	for _, fixup in ipairs(a.fixups) do
		local target = a.labels[fixup.name]
		if not target then error("asm: undefined label '" .. fixup.name .. "'") end
		local rel = target - (fixup.at + 4)
		for i = 0, 3 do
			local lo = rel % 256
			if a.buf then a.buf[fixup.at + i] = lo else a.byteTable[fixup.at + 1 + i] = lo end
			rel = (rel - lo) / 256
		end
	end
	a.fixups = {}
end

-- One single-character string per byte value: bytes() concatenates these
-- rather than string.char(unpack(...)), because lj's native unpack caps its
-- argument count and would silently truncate a larger chunk of code.
local CHAR = {}
for i = 0, 255 do CHAR[i] = string.char(i) end

--- Applies the fixups and returns the code as a string.
function M.bytes(a)
	resolve(a)
	if a.buf then return ffi.string(a.buf, a.len) end
	local t = {}
	for i = 1, a.len do t[i] = CHAR[a.byteTable[i]] end
	return table.concat(t)
end

--- The code as spaced hex, for tests and debugging.
function M.hex(a)
	resolve(a)
	local t = {}
	if a.buf then
		for i = 0, a.len - 1 do t[i + 1] = string.format("%02x", a.buf[i]) end
	else
		for i = 1, a.len do t[i] = string.format("%02x", a.byteTable[i]) end
	end
	return table.concat(t, " ")
end

return M
