local libc = ...

-- A buffer is a facade: its authoritative state lives in a private table
-- captured by the dispatcher closure below and is not reachable by writing a
-- table field.  `length` is validated on assignment; `capacity`, `pointer` and
-- `address` are read-only.  `rawset` can shadow a field but cannot reach the
-- state, so the P0-4 overflows (length = -8, capacity = 1000000) fail closed
-- instead of reaching memcpy.
local Buffer = {}

-- A refined byte pointer, allocated once: ffi.ptr(ffi.u8) makes a ctype, and
-- putRange would otherwise make a fresh one per call.
local BYTE_POINTER_TYPE = ffi.ptr(ffi.u8)

-- Lengths are integers in [0, MAX_SIZE].  The cap keeps length + count exact
-- in a double, keeps the doubling loop finite, and stays inside ffi.string's
-- uint32_t length on every target.
local MAX_SIZE = 0x7fffffff

-- Key of the per-buffer dispatcher.  It is a private object: a table field
-- write cannot name it, and the function it guards only performs validated
-- operations, so finding or replacing it cannot forge the allocation.
local DISPATCH_KEY = {}

local rawget, rawset, setmetatable = rawget, rawset, setmetatable
local tonumber, tostring, type, error = tonumber, tostring, type, error

--- A finite integer-valued number, or nil for NaN, fractions and non-numbers.
local function exactNumber(value)
	local number = tonumber(value)
	if not number or number ~= number or number % 1 ~= 0 then return nil end
	return number
end

--- A count that can index an allocation: an exact integer in [0, MAX_SIZE].
local function exactCount(value)
	local number = exactNumber(value)
	if not number or number < 0 or number > MAX_SIZE then return nil end
	return number
end

-- Creates the state and returns its dispatcher.  Every command re-checks the
-- invariants that the Lua-visible fields can only change through this closure.
--
-- The mutable fields live in one table.  The helpers below receive that table
-- as an argument instead of capturing it as a mutable upvalue: a JIT-compiled
-- caller writes its stale copy of a shared scalar upvalue back after a callee
-- (reserve) updated it, which reverted the pointer to a block realloc had
-- already freed and made the next realloc a double free.  The dispatcher's
-- `state` upvalue is never reassigned, so only the table's fields change.
local function newDispatch(buffer, size)
	local pointer = libc.malloc(size)
	-- The ffi returns nil for a null pointer (boxPtr), not a zero cdata.  Test
	-- truthiness rather than `pointer == nil`: a JIT-compiled `== nil` against
	-- a freshly boxed ffi result miscompiles the following stores (the same
	-- class as P0-6), which reverted the buffer's pointer after growth.
	if not pointer then error("buffer: out of memory") end
	local address = tonumber(ffi.u64(pointer))
	if address == 0 then error("buffer: out of memory") end
	local state = {
		length = 0,
		capacity = size,
		allocated = size,
		pointer = ffi.gc(pointer, libc.free),
		address = address,
	}

	local function checkState(state)
		local length, capacity, allocated = state.length, state.capacity, state.allocated
		if length < 0 or length > capacity or capacity > allocated then
			error("buffer: corrupt state")
		end
	end

	--- Ensures room for `count` more bytes.
	local function reserve(state, count)
		count = exactNumber(count)
		if not count or count > MAX_SIZE then
			error("buffer: reserve count out of bounds", 3)
		end
		if count <= 0 then return end
		checkState(state)
		local length, capacity = state.length, state.capacity
		local needed = length + count
		if needed > MAX_SIZE then error("buffer: size out of bounds", 3) end
		if capacity - length >= count then return end
		-- A zero capacity has no doubling fixed point: 0 * 2 is still 0, so the
		-- growth loop below would never end.  Start it at one byte instead.
		local grown = capacity * 2
		if grown < 1 then grown = 1 end
		while grown < needed do grown *= 2 end
		if grown > MAX_SIZE then grown = needed end
		ffi.gc(state.pointer, nil)   -- disarm before realloc frees the old block
		local fresh = libc.realloc(state.pointer, grown)
		-- Truthiness, not `fresh == nil`: the compiled `== nil` on an ffi
		-- result loses the following stores to the state table (newDispatch).
		if not fresh then
			-- realloc failed: the old block is still live, so re-arm its
			-- finalizer and report a catchable error instead of keeping NULL.
			ffi.gc(state.pointer, libc.free)
			error("buffer: out of memory", 3)
		end
		local freshAddress = tonumber(ffi.u64(fresh))
		if freshAddress == 0 then
			ffi.gc(state.pointer, libc.free)
			error("buffer: out of memory", 3)
		end
		state.pointer = ffi.gc(fresh, libc.free)
		state.address = freshAddress
		state.capacity = grown
		state.allocated = grown
	end

	--- Appends a string without coercion: the callers that must not run a
	--- __tostring metamethod (table.concat's elements) come through here.
	local function append(state, text)
		local count = #text
		checkState(state)
		reserve(state, count)
		libc.memcpy(state.address + state.length, text, count)
		state.length = state.length + count
	end

	--- Appends `text[from..to]` (1-based, inclusive) with a single memcpy.  The
	--- range is checked rather than clamped: a caller that wants string.sub's
	--- clamping skips the call when the range is empty, which keeps a wrong
	--- range a bug instead of silently copying the wrong bytes.
	local function appendRange(state, text, from, to)
		local count = to - from + 1
		if count <= 0 then return end
		if from < 1 or to > #text or from % 1 ~= 0 or to % 1 ~= 0 or count ~= count then
			error("buffer: putRange range out of bounds", 3)
		end
		checkState(state)
		reserve(state, count)
		libc.memcpy(state.address + state.length,
			ffi.cast(BYTE_POINTER_TYPE, text) + (from - 1), count)
		state.length = state.length + count
	end

	local function setLength(state, value)
		local number = exactCount(value)
		if not number or number > state.allocated then
			error("buffer: length must be an integer within the allocation", 3)
		end
		state.length = number
	end

	return function(command, first, second, third)
		if command == "get" then
			if first == "length" then return state.length end
			if first == "capacity" then return state.capacity end
			if first == "pointer" then return state.pointer end
			if first == "address" then return state.address end
			return nil
		elseif command == "set" then
			if first == "length" then
				setLength(state, second)
			elseif first == "capacity" or first == "pointer" or first == "address" then
				error("buffer: " .. first .. " is read-only", 3)
			else
				-- Ordinary keys stay ordinary table fields; nothing here names state.
				rawset(buffer, first, second)
			end
		elseif command == "put" then
			local values = first
			for i = 1, values.n do append(state, tostring(values[i])) end
		elseif command == "putRange" then
			appendRange(state, first, second, third)
		elseif command == "reserve" then
			reserve(state, first)
		elseif command == "len" then
			return state.length
		elseif command == "reset" then
			state.length = 0
		elseif command == "tostring" then
			checkState(state)
			return ffi.string(state.pointer, state.length)
		else
			error("buffer: unknown operation", 3)
		end
	end
end

local function dispatchOf(buffer)
	local dispatch = rawget(buffer, DISPATCH_KEY)
	if type(dispatch) ~= "function" then error("buffer: invalid buffer object", 2) end
	return dispatch
end

-- Reads see methods first, then the four state views.  A write of `length` is
-- validated by the dispatcher; `capacity`, `pointer` and `address` are refused.
local function bufferIndex(buffer, key)
	local method = Buffer[key]
	if method ~= nil then return method end
	local dispatch = rawget(buffer, DISPATCH_KEY)
	if type(dispatch) ~= "function" then return nil end
	return dispatch("get", key)
end

local function bufferNewIndex(buffer, key, value)
	dispatchOf(buffer)("set", key, value)
end

local function bufferLen(buffer) return dispatchOf(buffer)("len") end
local function bufferToString(buffer) return dispatchOf(buffer)("tostring") end

local function bufferNew(size)
	if size == nil then size = 256 end
	size = exactCount(size)
	if not size then error("buffer: size out of bounds", 2) end
	-- malloc(0) may legally return NULL and a zero capacity has no doubling
	-- fixed point; one byte keeps both well-defined.
	if size == 0 then size = 1 end
	local buffer = setmetatable({}, {
		__index = bufferIndex,
		__newindex = bufferNewIndex,
		__len = bufferLen,
		__tostring = bufferToString,
	})
	rawset(buffer, DISPATCH_KEY, newDispatch(buffer, size))
	return buffer
end

function Buffer:reserve(count)
	dispatchOf(self)("reserve", count)
	return self
end

function Buffer:put(...values)
	dispatchOf(self)("put", values)
	return self
end

function Buffer:putRange(text, from, to)
	dispatchOf(self)("putRange", text, from, to)
	return self
end

function Buffer:len() return dispatchOf(self)("len") end
function Buffer:reset() dispatchOf(self)("reset") return self end
function Buffer:tostring() return dispatchOf(self)("tostring") end

local function bufferReserve(buffer, count)
	dispatchOf(buffer)("reserve", count)
end

string.buffer = { new = bufferNew }

return bufferNew, bufferReserve
