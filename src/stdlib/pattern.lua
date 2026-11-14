local byte = string.byte

-- One refined byte-pointer ctype for every subject view: ffi.ptr(ffi.u8)
-- allocates a ctype object, and find/match/gsub would otherwise make a fresh
-- one per call.
local BYTE_POINTER_TYPE = ffi.ptr(ffi.u8)

-- The last subject string and its byte pointer.  Casting a string to a pointer
-- is the most expensive part of a short pattern call, and callers usually pass
-- the same subject repeatedly.  The cached string key keeps the bytes alive
-- for as long as the pointer is cached, so the pointer can never dangle.
local lastSubject, lastSubjectPointer

--- The subject as an ffi byte pointer.  Kept separate from subjectView so
--- gmatch's single-item scanners get the same cached pointer type.
local function subjectPointer(subject)
	if subject ~= lastSubject then
		lastSubjectPointer = ffi.cast(BYTE_POINTER_TYPE, subject)
		lastSubject = subject
	end
	return lastSubjectPointer
end

--- Decodes a string into an array of its bytes: string.byte returns at most
--- NRET values per call, so long strings decode in 64-byte chunks.  `offset`
--- selects the table's base: 0 is a 1-based array for pattern text, -1 is the
--- 0-based view the fractional-init compatibility path needs.
local function decodeBytes(text, offset)
	local length = #text
	-- Preallocated: the fill below assigns by index, and growing the table by
	-- doubling would copy the whole array repeatedly.
	local bytes = table.new(length)
	local position = 1
	while position <= length do
		local last = position + 63 < length and position + 63 or length
		local chunk = { byte(text, position, last) }
		for index = 1, #chunk do bytes[position + index - 1 + offset] = chunk[index] end
		position = last + 1
	end
	return bytes
end

--- Pattern text is compiled through a 1-based byte array.
local function stringBytes(text)
	return decodeBytes(text, 0), #text
end

--- The 0-based byte array for the fractional-init compatibility path: the old
--- table answered a fractional index with nil, and a table keeps that exact
--- behavior without a per-read integrality test.
local function byteView(text)
	return decodeBytes(text, -1)
end

--- The subject read view: a pointer to the subject's bytes and its length, both
--- valid for the duration of the call because the caller keeps `subject`
--- referenced.  The pointer is never converted to a number.
---
--- A fractional `init` is not a byte position: the matcher used to answer such
--- reads with nil, so that (rare) path keeps a 0-based byte table instead.  A
--- non-string subject collapses to an empty subject when its old `#subject`
--- was zero; anything longer reproduced the old string.byte error, which is
--- raised here before the matcher runs.
local function subjectView(subject, init)
	local length = #subject
	if type(subject) == "string" then
		if init % 1 == 0 then
			return subjectPointer(subject), length
		end
		return byteView(subject), length
	end
	if length > 0 then byte(subject, 1, 1) end
	return nil, length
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
			-- A '%' at the end of the pattern used to reach classRanges with a
			-- nil byte and fail with a comparison error.  Lua's malformed
			-- pattern message names the real problem.
			if classByte == nil then error("malformed pattern (ends with '%')") end
			if classByte >= 49 and classByte <= 57 then   -- %1 .. %9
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
					-- As in Lua 5.1's classend, an escape at the end of a set
					-- leaves the set unclosed; it is not a pattern-level '%'.
					if patternBytes[scan + 1] == nil then
						error("malformed pattern (missing ']')")
					end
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

-- The bytes that give a Lua pattern meaning: `^$()%.[]*+-?`.  A pattern with
-- none of them is a literal, and `find`/`match` can search it with memmem
-- instead of compiling and walking items.
local MAGIC_BYTES = {
	[36] = true,   -- $
	[37] = true,   -- %
	[40] = true,   -- (
	[41] = true,   -- )
	[42] = true,   -- *
	[43] = true,   -- +
	[45] = true,   -- -
	[46] = true,   -- .
	[63] = true,   -- ?
	[91] = true,   -- [
	[93] = true,   -- ]
	[94] = true,   -- ^
}

--- Whether a pattern is a literal string: it holds no magic byte, so every
--- byte matches itself.  A non-string is not routed here, even though the
--- pattern engine tolerates some; keeping it on the engine preserves its
--- behavior.
local function isLiteral(patternText)
	if type(patternText) ~= "string" then return false end
	for position = 1, #patternText do
		if MAGIC_BYTES[byte(patternText, position)] then return false end
	end
	return true
end

-- Programs repeat a handful of pattern strings, and decoding + compiling one
-- per call was the largest part of a short match.  One bounded cache entry
-- holds the literal answer and the compiled items; dropping the whole map at
-- the limit keeps memory bounded.
local CACHE_LIMIT = 64
local describeCache, describeCount = {}, 0

--- The cache entry pieces for `patternText`, or nil for a non-string.
--- Returns literal, items, anchored, hasCaptures.
local function describe(patternText)
	if type(patternText) ~= "string" then return nil end
	local entry = describeCache[patternText]
	if entry then
		return entry.literal, entry.items, entry.anchored, entry.hasCaptures
	end
	local items, anchored, hasCaptures = compilePattern(stringBytes(patternText))
	local literal = isLiteral(patternText)
	if describeCount >= CACHE_LIMIT then describeCache = {} describeCount = 0 end
	describeCache[patternText] = {
		literal = literal, items = items, anchored = anchored, hasCaptures = hasCaptures,
	}
	describeCount = describeCount + 1
	return literal, items, anchored, hasCaptures
end

-- Packed class ranges and the single-item shapes the native scanner handles.
local char, concat = string.char, table.concat

local function packRanges(item)
	if item.packed then return item.packed end
	local bytes = { item[1], item[2] }
	local extra = item[6]
	for index = 1, #extra do bytes[index + 2] = extra[index] end
	local parts = {}
	for index = 1, #bytes, 32 do
		local last = index + 31 < #bytes and index + 31 or #bytes
		parts[#parts + 1] = char(unpack(bytes, index, last))
	end
	item.packed = concat(parts)
	return item.packed
end

--- A pattern that is one bare, '*' or '+' range item: the native one-item
--- scan can answer find/match without walking the engine.
local function singleItem(items)
	if #items ~= 1 then return nil end
	local item = items[1]
	if #item ~= 6 then return nil end
	local quantifier = item[5]
	if quantifier == 0 or quantifier == 2 or quantifier == 3 then return item end
	return nil
end

--- The item inside `(<item>)`, when the capture covers the whole pattern.
local function singleCaptureItem(items)
	if #items ~= 3 then return nil end
	local opened, item, closed = items[1], items[2], items[3]
	if opened[1] ~= 5 or closed[1] ~= 6 or #item ~= 6 then return nil end
	local quantifier = item[5]
	if quantifier == 0 or quantifier == 2 or quantifier == 3 then return item end
	return nil
end

return {
	stringBytes = stringBytes,
	subjectPointer = subjectPointer,
	subjectView = subjectView,
	compilePattern = compilePattern,
	isLiteral = isLiteral,
	describe = describe,
	packRanges = packRanges,
	singleItem = singleItem,
	singleCaptureItem = singleCaptureItem,
}
