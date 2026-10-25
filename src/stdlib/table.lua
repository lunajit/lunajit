local raw, libc, bufferNew, bufferReserve = ...
local rawtostring = raw.rawtostring

table = {
	unpack = unpack,
	new = raw.table.new,
	clone = raw.table.clone,
	seal = raw.table.seal,
	freeze = raw.table.freeze,
}

-- Coerces a concat index like the C (uint32_t) it replaced.  Not math.floor,
-- which a chunk being compiled may have shadowed.
local function concatIndex(value, message)
	value = tonumber(value)
	if not value then error(message, 3) end
	return (value - value % 1) % 4294967296
end

--- Concatenates elements[firstIndex] .. separator .. ... in raw order, with the
--- raw reads and the rawtostring rendering of the C it replaced.
function table.concat(elements, separator, firstIndex, lastIndex)
	if type(elements) ~= "table" then error("table.concat expects a table", 2) end
	separator = separator ?? ""
	firstIndex = firstIndex ?? 1
	lastIndex = lastIndex ?? rawlen(elements)
	if type(separator) ~= "string" then separator = rawtostring(separator) end
	firstIndex = concatIndex(firstIndex, "table.concat index expects a number")
	lastIndex = concatIndex(lastIndex, "table.concat index expects a number")
	local output = bufferNew(64)
	-- A plain table is indexed directly so the JIT inlines the array load; a
	-- metatabled one has to go through rawget.
	local metatable = getmetatable(elements)
	local address, length, capacity = output.address, output.length, output.capacity
	local separatorLength = #separator
	for index = firstIndex, lastIndex do
		if index ~= firstIndex and separatorLength > 0 then
			if length + separatorLength > capacity then
				output.length = length   -- bufferReserve measures from the field
				bufferReserve(output, separatorLength)
				address, capacity = output.address, output.capacity
			end
			libc.memcpy(address + length, separator, separatorLength)
			length = length + separatorLength
		end
		local value
		if metatable then value = rawget(elements, index) else value = elements[index] end
		if type(value) ~= "string" then value = rawtostring(value) end
		local pieceLength = #value
		if length + pieceLength > capacity then
			output.length = length
			bufferReserve(output, pieceLength)
			address, capacity = output.address, output.capacity
		end
		libc.memcpy(address + length, value, pieceLength)
		length = length + pieceLength
	end
	output.length = length
	return output:tostring()
end

function table.pack(...values) return values end

--- Appends `positionOrValue`, or inserts `value` at it.
function table.insert(elements, positionOrValue, value)
	if value == nil then
		elements[#elements + 1] = positionOrValue
		return
	end
	for index = #elements, positionOrValue, -1 do elements[index + 1] = elements[index] end
	elements[positionOrValue] = value
end

function table.remove(elements, position)
	local count = #elements
	position = position ?? count
	if count == 0 then return nil end
	local removed = elements[position]
	for index = position, count - 1 do elements[index] = elements[index + 1] end
	elements[count] = nil
	return removed
end

local function defaultLess(left, right) return left < right end

--- Restores the max-heap property of elements[root] inside elements[root..last],
--- comparing with `comparator`.  Iterative: the loop replaces the recursion so
--- the sort needs no stack and no copy of the array.
local function siftDown(elements, root, last, comparator)
	local value = elements[root]
	while true do
		local child = root + root
		if child > last then break end
		local right = child + 1
		-- Take the larger of the two children, if there are two.
		if right <= last and comparator(elements[child], elements[right]) then
			child = right
		end
		if not comparator(value, elements[child]) then break end
		elements[root] = elements[child]
		root = child
	end
	elements[root] = value
end

--- In-place heapsort: O(n log n) in the worst case, O(1) extra memory, no
--- recursion.  Equal elements are not stable; the Lua contract leaves their
--- relative order unspecified.
function table.sort(elements, comparator)
	comparator = comparator ?? defaultLess
	local count = #elements
	-- floor(count / 2), without math.floor, which a chunk being compiled may
	-- have shadowed.
	local root = (count - count % 2) / 2
	while root >= 1 do
		siftDown(elements, root, count, comparator)
		root -= 1
	end
	local last = count
	while last > 1 do
		elements[1], elements[last] = elements[last], elements[1]
		last -= 1
		siftDown(elements, 1, last, comparator)
	end
end
