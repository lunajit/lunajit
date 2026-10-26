-- Only the primitives table is needed now: the ffi/buffer arguments init.lua
-- still passes are a leftover of the Lua concat that moved into C.
local raw = ...

table = {
	unpack = unpack,
	new = raw.table.new,
	-- The join runs in C (vm/libs.c's nativeTableConcat): the Lua version this
	-- replaced issued one native type() call and two ffi memcpy calls per
	-- element, which was half of the `strings` benchmark.  Reads are raw, the
	-- rendering is rawtostring's, and the errors are the same strings.
	concat = raw.table.concat,
	clone = raw.table.clone,
	seal = raw.table.seal,
	freeze = raw.table.freeze,
}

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
