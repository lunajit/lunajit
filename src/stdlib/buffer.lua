local libc = ...

local Buffer = {}
Buffer.__index = Buffer

-- A refined byte pointer, allocated once: ffi.ptr(ffi.u8) makes a ctype, and
-- putRange would otherwise make a fresh one per call.
local BYTE_POINTER_TYPE = ffi.ptr(ffi.u8)

-- buffer.address is the block address as a plain number: the ffi takes numbers
-- as raw addresses, so put() does arithmetic instead of allocating a cdata.
local function bufferSetPointer(buffer, pointer)
	buffer.pointer = pointer
	buffer.address = tonumber(ffi.u64(pointer))
end

--- Ensures room for `count` more bytes.
local function bufferReserve(buffer, count)
	if buffer.capacity - buffer.length >= count then return end
	-- A zero capacity has no doubling fixed point: 0 * 2 is still 0, so the
	-- growth loop below would never end.  Start it at one byte instead.
	local capacity = buffer.capacity * 2
	if capacity < 1 then capacity = 1 end
	while capacity < buffer.length + count do capacity *= 2 end
	ffi.gc(buffer.pointer, nil)   -- disarm before realloc frees the old block
	bufferSetPointer(buffer, ffi.gc(libc.realloc(buffer.pointer, capacity), libc.free))
	buffer.capacity = capacity
end

local function bufferNew(size)
	size = size ?? 256
	-- gsub sizes its output from the subject, so an empty subject asks for 0.
	-- malloc(0) may legally return NULL and a zero capacity has no doubling
	-- fixed point; one byte keeps both well-defined.
	if size == 0 then size = 1 end
	local buffer = setmetatable({ length = 0, capacity = size }, Buffer)
	bufferSetPointer(buffer, ffi.gc(libc.malloc(size), libc.free))
	return buffer
end

function Buffer:reserve(count)
	bufferReserve(self, count)
	return self
end

--- Appends a string without coercion: the callers that must not run a
--- __tostring metamethod (table.concat's elements) come through here.
local function bufferPutRaw(buffer, text)
	local length = #text
	bufferReserve(buffer, length)
	libc.memcpy(buffer.address + buffer.length, text, length)
	buffer.length += length
end

function Buffer:put(...values)
	for i = 1, values.n do
		bufferPutRaw(self, tostring(values[i]))
	end
	return self
end

--- Appends `text[from..to]` (1-based, inclusive) with a single memcpy.  The
--- range is checked rather than clamped: a caller that wants string.sub's
--- clamping skips the call when the range is empty, which keeps a wrong range
--- a bug instead of silently copying the wrong bytes.
local function bufferPutRange(buffer, text, from, to)
	local count = to - from + 1
	if count <= 0 then return end
	if from < 1 or to > #text then error("buffer: putRange range out of bounds", 3) end
	bufferReserve(buffer, count)
	libc.memcpy(buffer.address + buffer.length, ffi.cast(BYTE_POINTER_TYPE, text) + (from - 1), count)
	buffer.length += count
end

function Buffer:putRange(text, from, to)
	bufferPutRange(self, text, from, to)
	return self
end

function Buffer:len() return self.length end
function Buffer:reset() self.length = 0 return self end
function Buffer:tostring() return ffi.string(self.pointer, self.length) end
Buffer.__len = Buffer.len
Buffer.__tostring = Buffer.tostring

string.buffer = { new = bufferNew }

return bufferNew, bufferReserve
