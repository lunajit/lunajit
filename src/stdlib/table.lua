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

--- In-place insertion sort.
function table.sort(elements, comparator)
	comparator = comparator ?? defaultLess
	for index = 2, #elements do
		local value = elements[index]
		local scan = index - 1
		while scan >= 1 and comparator(value, elements[scan]) do
			elements[scan + 1] = elements[scan]
			scan -= 1
		end
		elements[scan + 1] = value
	end
end
