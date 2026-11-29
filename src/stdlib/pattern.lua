local byte = string.byte

-- Loaded before string.lua installs its index-checking wrapper: the matcher's
-- positions are always finite integers, so the native entry is exact.
local nativeSub = string.sub

-- One refined byte-pointer ctype for every subject view: ffi.ptr(ffi.u8)
-- allocates a ctype object, and the pointer view is taken per engine call.
local BYTE_POINTER_TYPE = ffi.ptr(ffi.u8)
local lastSubject, lastSubjectPointer

--- The subject as an ffi byte pointer.  The cached string key keeps the bytes
--- alive for as long as the pointer is cached, so the pointer never dangles.
local function subjectPointer(subject)
	if subject ~= lastSubject then
		lastSubjectPointer = ffi.cast(BYTE_POINTER_TYPE, subject)
		lastSubject = subject
	end
	return lastSubjectPointer
end

--- Decodes a string into an array of its bytes in 64-byte chunks (string.byte
--- returns at most NRET values).  `offset` 0 is the 1-based array pattern text
--- compiles through, -1 the 0-based view a fractional init needs.
local function decodeBytes(text, offset)
	local length = #text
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

--- The subject read view and length, valid while the caller keeps `subject`
--- referenced.  A fractional init is not a byte position, and those reads used
--- to answer nil, so that path keeps a byte table.  A non-string subject
--- collapses to empty at `#subject` 0, else it raises the old string.byte error.
local function subjectView(subject, init)
	local length = #subject
	if type(subject) == "string" then
		if init % 1 == 0 then return subjectPointer(subject), length end
		return decodeBytes(subject, -1), length
	end
	if length > 0 then byte(subject, 1, 1) end
	return nil, length
end

-- The byte ranges of the classes %a %c %d %l %p %s %u %w %x, keyed by the
-- lowercase class byte: an uppercase class is the complement, and an unlisted
-- class byte is a literal.
local CHARACTER_CLASSES = {
	[97] = { 65, 90, 97, 122 }, [99] = { 0, 31, 127, 127 },
	[100] = { 48, 57 }, [108] = { 97, 122 },
	[112] = { 33, 47, 58, 64, 91, 96, 123, 126 },
	[115] = { 9, 13, 32, 32 }, [117] = { 65, 90 },
	[119] = { 48, 57, 65, 90, 97, 122 }, [120] = { 48, 57, 65, 70, 97, 102 },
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

--- Compiles a pattern's bytes into the items the matcher walks: { rangeLo,
--- rangeHi, negated, rangeCount, quantifier, extraRanges } (quantifier 0 none,
--- 1 '?', 2 '*', 3 '+', 4 '-'), or { 5 } '(', { 6 } ')', { 7, n } %n, { 8 } '$'.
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

-- `^$()%.[]*+-?`: a pattern with none of these bytes is a literal, so
-- find/match can search it with memmem instead of compiling items.
local MAGIC_BYTES = {
	[36] = true, [37] = true, [40] = true, [41] = true, [42] = true, [43] = true,
	[45] = true, [46] = true, [63] = true, [91] = true, [93] = true, [94] = true,
}

--- Whether every byte of a pattern matches itself.
local function isLiteral(patternText)
	for position = 1, #patternText do
		if MAGIC_BYTES[byte(patternText, position)] then return false end
	end
	return true
end

-- The native scanner's parameters, packed once per pattern: the header
-- { quantifier, negation, anchored, capture } then the flat class ranges.
local char, concat = string.char, table.concat

local function packBytes(bytes)
	local parts = {}
	for index = 1, #bytes, 32 do
		parts[#parts + 1] = char(unpack(bytes, index,
			index + 31 < #bytes and index + 31 or #bytes))
	end
	return concat(parts)
end

local function packScan(item, anchored, capture)
	local bytes = { item[5], item[3], anchored, capture, item[1], item[2] }
	local extra = item[6]
	for index = 1, #extra do bytes[index + 6] = extra[index] end
	return packBytes(bytes)
end

local function packedItem(item)   -- no anchor or capture: a run test
	local packed = item.packed
	if not packed then
		packed = packScan(item, 0, 0)
		item.packed = packed
	end
	return packed
end

-- Programs repeat a handful of pattern strings, and decoding + compiling one
-- per call is the largest part of a short match.  One bounded cache entry holds
-- the descriptor below; clearing it at the limit keeps memory bounded.  A
-- pattern string is interned, so a lookup compares pointers.
local CACHE_LIMIT = 64
local cache, cacheCount = {}, 0
-- The single-item fast path reads only this table: pattern text to its packed
-- scan string, so that path pays one lookup, not a descriptor and two fields.
local scanCache = {}

--- The compiled descriptor for a string pattern.  Fields: literal (no magic byte,
--- so memmem answers it; items stay nil until the engine path asks), empty (the
--- empty pattern, which memmem disagrees about past the subject's end),
--- items/anchored/captures, scan (the single range item a native scan answers,
--- packed; nil otherwise), zero (scan's item is bare), capture (that item sits
--- inside the pattern's only capture, so the match text is the capture text).
local function compileEntry(patternText)
	local descriptor
	if isLiteral(patternText) then
		descriptor = { literal = true, empty = #patternText == 0 }
	else
		local items, anchored, captures = compilePattern(decodeBytes(patternText, 0))
		descriptor = { items = items, anchored = anchored, captures = captures }
		local item, capture
		if #items == 1 then
			item = items[1]
		elseif #items == 3 and items[1][1] == 5 and items[3][1] == 6 then
			item, capture = items[2], true
		end
		if item and #item == 6 then
			local quantifier = item[5]
			if quantifier == 0 or quantifier == 2 or quantifier == 3 then
				descriptor.capture = capture
				descriptor.zero = quantifier == 0
				if anchored or capture then
					descriptor.scan = packScan(item, anchored and 1 or 0,
						capture and 1 or 0)
				else
					descriptor.scan = packedItem(item)
				end
			end
		end
	end
	-- Cleared in place: match.lua's hot paths hold these tables themselves, so
	-- a rebind would leave them reading a dead map.
	if cacheCount >= CACHE_LIMIT then
		for key in next, cache do cache[key] = nil end
		for key in next, scanCache do scanCache[key] = nil end
		cacheCount = 0
	end
	cache[patternText] = descriptor
	if descriptor.scan then scanCache[patternText] = descriptor.scan end
	cacheCount = cacheCount + 1
	return descriptor
end

local function entry(patternText)   -- cache lookup for the slow paths
	if type(patternText) ~= "string" then return nil end
	return cache[patternText] or compileEntry(patternText)
end

--- The items/anchored/captures an engine walk needs; a literal descriptor
--- compiles on first engine use, and a non-string pattern compiles here (with
--- the old error).
local function programItems(descriptor, patternText)
	if descriptor then
		local items = descriptor.items
		if items then return items, descriptor.anchored, descriptor.captures end
		local anchored, captures
		items, anchored, captures = compilePattern(decodeBytes(patternText, 0))
		descriptor.items, descriptor.anchored, descriptor.captures =
			items, anchored, captures
		return items, anchored, captures
	end
	return compilePattern(decodeBytes(patternText, 0))
end

return {
	cache = cache,
	scanCache = scanCache,
	entry = entry,
	substring = nativeSub,
	subjectPointer = subjectPointer,
	subjectView = subjectView,
	programItems = programItems,
	packRanges = packedItem,
}
