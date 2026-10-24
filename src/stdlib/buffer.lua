local libc = ...

local Buffer = {}
Buffer.__index = Buffer

-- buffer.address is the block address as a plain number: the ffi takes numbers
-- as raw addresses, so put() does arithmetic instead of allocating a cdata.
local function bufferSetPointer(buffer, pointer)
	buffer.pointer = pointer
	buffer.address = tonumber(ffi.u64(pointer))
end

--- Ensures room for `count` more bytes.
local function bufferReserve(buffer, count)
	if buffer.capacity - buffer.length >= count then return end
	local capacity = buffer.capacity * 2
	while capacity < buffer.length + count do capacity *= 2 end
	ffi.gc(buffer.pointer, nil)   -- disarm before realloc frees the old block
	bufferSetPointer(buffer, ffi.gc(libc.realloc(buffer.pointer, capacity), libc.free))
	buffer.capacity = capacity
end

local function bufferNew(size)
	size = size ?? 256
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

function Buffer:len() return self.length end
function Buffer:reset() self.length = 0 return self end
function Buffer:tostring() return ffi.string(self.pointer, self.length) end
Buffer.__len = Buffer.len
Buffer.__tostring = Buffer.tostring

string.buffer = { new = bufferNew }

return bufferNew, bufferReserve
