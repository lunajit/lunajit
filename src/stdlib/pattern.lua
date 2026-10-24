local byte = string.byte

--- Decodes a string into a 1-based array of its bytes: string.byte returns at
--- most NRET values per call, so long strings decode in 64-byte chunks.
local function stringBytes(subject)
	local length = #subject
	-- Preallocated: the matcher fills the array by index, and growing it by
	-- doubling would copy the whole table repeatedly.
	local bytes = table.new(length)
	local position = 1
	while position <= length do
		local last = position + 63 < length and position + 63 or length
		local chunk = { byte(subject, position, last) }
		for index = 1, #chunk do bytes[position + index - 1] = chunk[index] end
		position = last + 1
	end
	return bytes, length
end

-- The byte ranges of the classes %a %c %d %l %p %s %u %w %x, keyed by the
-- lowercase class byte: an uppercase class is the complement, and an unlisted
-- class byte is a literal.
local CHARACTER_CLASSES = {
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

--- The flat ranges { first, last, first, last, ... } the class byte matches.
local function classRanges(classByte)
	local offset = classByte >= 97 and classByte <= 122 and 0 or 32
	local ranges = CHARACTER_CLASSES[classByte + offset]
	if not ranges then return { classByte, classByte } end
	if offset == 0 then return ranges end
	local complement = {}
	local previous = -1
	for index = 1, #ranges, 2 do
		local first, last = ranges[index], ranges[index + 1]
		if first > previous + 1 then
			complement[#complement + 1] = previous + 1
			complement[#complement + 1] = first - 1
		end
		previous = last
	end
	if previous < 255 then
		complement[#complement + 1] = previous + 1
		complement[#complement + 1] = 255
	end
	return complement
end

--- A matchable item from flat ranges; `negated` is 1 for a '^' set or %X class.
local function rangesItem(ranges, negated)
	local item = { ranges[1], ranges[2], negated, #ranges / 2, 0, {} }
	if #ranges > 2 then
		for index = 3, #ranges do item[6][index - 2] = ranges[index] end
	end
	return item
end

--- Compiles a pattern's bytes into the items the matcher walks.  An item is
--- { rangeLo, rangeHi, negated, rangeCount, quantifier, extraRanges }, with
--- quantifier 0 none, 1 '?', 2 '*', 3 '+', 4 '-'; the items without a range are
--- { 5 } '(', { 6 } ')', { 7, n } %n and { 8 } '$'.
local function compilePattern(patternBytes)
	local patternLength = #patternBytes
	local anchored = patternLength >= 1 and patternBytes[1] == 94
	local items = {}
	local position = anchored ? 2 : 1
	-- A pattern that can open a capture (a `(` or a %n back-reference) needs the
	-- capture machinery; one without them never touches it.
	local hasCaptures = false
	while position <= patternLength do
		local current = patternBytes[position]
		local item
		if current == 40 then                          -- (
			item = { 5 }
			hasCaptures = true
			position = position + 1
		elseif current == 41 then                      -- )
			item = { 6 }
			position = position + 1
		elseif current == 36 and position == patternLength then   -- a trailing '$'
			item = { 8 }
			position = position + 1
		elseif current == 37 then                      -- %
			local classByte = patternBytes[position + 1]
			if classByte and classByte >= 49 and classByte <= 57 then   -- %1 .. %9
				item = { 7, classByte - 48 }
				hasCaptures = true
			else
				item = rangesItem(classRanges(classByte), 0)
			end
			position = position + 2
		elseif current == 91 then                      -- a set
			local scan = position + 1
			local negated = 0
			if patternBytes[scan] == 94 then negated = 1 scan = scan + 1 end
			local ranges = {}
			if patternBytes[scan] == 93 then           -- a leading ']' is literal
				ranges[#ranges + 1] = 93
				ranges[#ranges + 1] = 93
				scan = scan + 1
			end
			while patternBytes[scan] ~= 93 do
				if patternBytes[scan] == nil then error("malformed pattern (missing ']')") end
				local first = patternBytes[scan]
				if first == 37 then
					local classBytes = classRanges(patternBytes[scan + 1])
					for index = 1, #classBytes, 2 do
						ranges[#ranges + 1] = classBytes[index]
						ranges[#ranges + 1] = classBytes[index + 1]
					end
					scan = scan + 2
				elseif patternBytes[scan + 1] == 45 and patternBytes[scan + 2] ~= 93 then   -- a-b
					ranges[#ranges + 1] = first
					ranges[#ranges + 1] = patternBytes[scan + 2]
					scan = scan + 3
				else
					ranges[#ranges + 1] = first
					ranges[#ranges + 1] = first
					scan = scan + 1
				end
			end
			item = rangesItem(ranges, negated)
			position = scan + 1
		elseif current == 46 then                      -- . matches any byte
			item = { 0, 255, 0, 1, 0, {} }
			position = position + 1
		else                                           -- a literal byte
			item = { current, current, 0, 1, 0, {} }
			position = position + 1
		end
		local quantifier = patternBytes[position]
		if quantifier == 63 and #item == 6 then item[5] = 1 position = position + 1
		elseif quantifier == 42 and #item == 6 then item[5] = 2 position = position + 1
		elseif quantifier == 43 and #item == 6 then item[5] = 3 position = position + 1
		elseif quantifier == 45 and #item == 6 then item[5] = 4 position = position + 1
		end
		items[#items + 1] = item
	end
	return items, anchored, hasCaptures
end

return { stringBytes = stringBytes, compilePattern = compilePattern }
