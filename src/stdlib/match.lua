local libc, bufferNew, pattern, matcher, scanBytes = ...
local byte = string.byte
local subjectView, programItems = pattern.subjectView, pattern.programItems
-- Loaded before string.lua wraps string.sub; our positions are finite ints.
local substring = pattern.substring
local findCaptures, findPlainEngine, captureValues =
	matcher.findCaptures, matcher.findPlain, matcher.captureValues
local patternCache, patternEntry, scanCache =
	pattern.cache, pattern.entry, pattern.scanCache
-- The literal search.  A plain find's whole budget is one function call plus
-- one native call, so it has its own entry instead of a dispatcher mode.
local findPlainNative = string._find_plain

local function normalizeInit(init, length)
	init = init ?? 1
	if init < 0 then init = length + init + 1 end
	if init < 1 then init = 1 end
	return init
end

--- The last subject a fast path learned was a string: `type` costs a native
--- call (~25 ns here, as much as the native search) and callers repeat their
--- subject, so a remembered string turns the test into a pointer comparison.
local stringSubject = ""

--- The plain search for the shapes the native entry does not answer (a
--- fractional init or a non-string subject): the pointer route.  Normalized.
local function findLiteral(subject, literal, init)
	local patternLength = #literal
	if init > #subject + 1 or patternLength > #subject - init + 1 then return nil end
	local base = pattern.subjectPointer(subject)
	local start = base + (init - 1)
	local hit = libc.memmem(start, #subject - init + 1, literal, patternLength)
	if not hit then return nil end
	-- Pointer subtraction gives the byte offset without converting an address
	-- to a number, which keeps the ASLR bits internal.
	local from = init + (hit - start)
	return from, from + patternLength - 1
end

local function plainSlow(subject, patternText, init)   -- _find_plain's fallback
	return findLiteral(subject, patternText, normalizeInit(init, #subject))
end
string._set_plain(plainSlow)

--- The engine walk behind find: positions, and capture values when any.
local function engineFind(subject, items, anchored, captures, init)
	local subjectPointer, subjectLength = subjectView(subject, init)
	if captures then
		local from, to, captureList =
			findCaptures(subject, subjectPointer, subjectLength, items, anchored, init)
		if not from then return nil end
		if #captureList == 0 then return from, to end
		local values = captureValues(subject, captureList, from, to)
		return from, to, unpack(values, 1, values.n)
	end
	local from, to = findPlainEngine(subject, subjectPointer, subjectLength, items, anchored, init)
	if not from then return nil end
	return from, to
end

--- The engine's match: the captures when any, else the whole match text.
local function engineMatch(subject, items, anchored, captures, init)
	local subjectPointer, subjectLength = subjectView(subject, init)
	if captures then
		local from, to, captureList =
			findCaptures(subject, subjectPointer, subjectLength, items, anchored, init)
		if not from then return nil end
		local values = captureValues(subject, captureList, from, to)
		return unpack(values, 1, values.n)
	end
	local from, to = findPlainEngine(subject, subjectPointer, subjectLength, items, anchored, init)
	if not from then return nil end
	return substring(subject, from, to)
end

function string.find(subject, patternText, init, plain)
	-- A plain call is the literal search alone, answered natively.
	if plain then return findPlainNative(subject, patternText, init) end
	local scan = scanCache[patternText or false]
	if scan and (subject == stringSubject or type(subject) == "string")
		and (init == nil or init % 1 == 0) then
		stringSubject = subject
		return scanBytes(1, subject, init, scan)
	end
	local descriptor = patternEntry(patternText)
	local start = init ?? 1
	if start < 0 then start = #subject + start + 1 end
	if start < 1 then start = 1 end
	if descriptor and (subject == stringSubject or type(subject) == "string")
		and start % 1 == 0 then
		stringSubject = subject
		if descriptor.literal and not (descriptor.empty and start > #subject + 1) then
			return findPlainNative(subject, patternText, start)
		end
	end
	local items, anchored, captures = programItems(descriptor, patternText)
	return engineFind(subject, items, anchored, captures, start)
end

function string.match(subject, patternText, init)
	local scan = scanCache[patternText or false]
	if scan and (subject == stringSubject or type(subject) == "string")
		and (init == nil or init % 1 == 0) then
		stringSubject = subject
		return scanBytes(2, subject, init, scan)
	end
	local descriptor = patternEntry(patternText)
	if not descriptor then
		-- A non-string pattern compiles (and raises) before init is read.
		local items, anchored, captures = programItems(nil, patternText)
		return engineMatch(subject, items, anchored, captures,
			normalizeInit(init, #subject))
	end
	local start = init ?? 1
	if start < 0 then start = #subject + start + 1 end
	if start < 1 then start = 1 end
	if (subject == stringSubject or type(subject) == "string") and start % 1 == 0 then
		stringSubject = subject
		if descriptor.literal and not (descriptor.empty and start > #subject + 1) then
			if findPlainNative(subject, patternText, start) then return patternText end
			return nil
		end
	end
	local items, anchored, captures = programItems(descriptor, patternText)
	return engineMatch(subject, items, anchored, captures, start)
end

function string.gmatch(subject, patternText)
	local descriptor = patternText ~= nil and patternCache[patternText]
	if not descriptor then descriptor = patternEntry(patternText) end
	local scan = descriptor and descriptor.scan
	if scan and not descriptor.capture and not descriptor.anchored then
		-- A single bare/'*'/'+' class item scans in C, one token per call.
		local position = 1
		return function()
			local piece, nextPosition = scanBytes(3, subject, position, scan)
			if piece == nil then return nil end
			position = nextPosition
			return piece
		end
	end
	if descriptor and descriptor.literal and #patternText > 0
		and (subject == stringSubject or type(subject) == "string") then
		stringSubject = subject
		-- A literal yields itself: no match text is allocated per iteration.
		local literal = patternText
		local position = 1
		return function()
			local from, to = findPlainNative(subject, literal, position)
			if not from then return nil end
			position = to + 1
			return literal
		end
	end
	local items, anchored, captures = programItems(descriptor, patternText)
	local subjectPointer, subjectLength = subjectView(subject, 1)
	local scanPos = 1
	if not captures then
		return function()
			while scanPos <= subjectLength + 1 do
				local from, to = findPlainEngine(subject, subjectPointer, subjectLength,
					items, anchored, scanPos)
				if not from then return nil end
				scanPos = to < from ? from + 1 : to + 1
				return substring(subject, from, to)
			end
		end
	end
	return function()
		while scanPos <= subjectLength + 1 do
			local from, to, captureList = findCaptures(subject, subjectPointer,
				subjectLength, items, anchored, scanPos)
			if not from then return nil end
			scanPos = to < from ? from + 1 : to + 1
			local values = captureValues(subject, captureList, from, to)
			return unpack(values, 1, values.n)
		end
	end
end

--- A parsed replacement template.  Each part is { kind, ... }: 1 literal text,
--- 2 %0, 3 %%, 4 a %1..%9 reference.  Validation stays at match time.
local function parseReplacement(replacement)
	local parts = {}
	local length = #replacement
	local index, literalStart = 1, 1
	while index <= length do
		if byte(replacement, index) == 37 then
			if literalStart < index then
				parts[#parts + 1] = { 1, substring(replacement, literalStart, index - 1) }
			end
			local directive = byte(replacement, index + 1)
			if directive == 48 then
				parts[#parts + 1] = { 2 }
			elseif directive == 37 then
				parts[#parts + 1] = { 3 }
			else
				parts[#parts + 1] = { 4, directive }
			end
			index += 2
			literalStart = index
		else
			index += 1
		end
	end
	if literalStart <= length then
		parts[#parts + 1] = { 1, substring(replacement, literalStart) }
	end
	return parts
end

--- Appends a parsed replacement to `output`, copying subject ranges directly.
local function appendTemplate(output, subject, parts, hasCaptures, captures, from, to)
	for partIndex = 1, #parts do
		local part = parts[partIndex]
		local kind = part[1]
		if kind == 1 then
			output:put(part[2])
		elseif kind == 2 then
			if to >= from then output:putRange(subject, from, to) end
		elseif kind == 3 then
			output:put("%")
		else
			-- Only %1..%9 reach here.  The old path indexed past the capture
			-- list and printed tostring(nil) as "nil"; Lua raises instead.
			local directive = part[2]
			if not directive or directive < 49 or directive > 57 then
				error("invalid use of '%'")
			end
			local captureIndex = directive - 48
			local capture = hasCaptures and captures[captureIndex] or nil
			if not capture then error("invalid capture index") end
			if capture[2] == -1 then error("unfinished capture") end
			output:putRange(subject, capture[1], capture[1] + capture[2] - 1)
		end
	end
end

function string.gsub(subject, patternText, replacement, limit)
	limit = limit ?? -1
	-- The native gsub entries take a verbatim replacement and a numeric limit.
	local replacementType = type(replacement)
	local descriptor
	if (subject == stringSubject or type(subject) == "string")
		and replacementType == "string"
		and type(limit) == "number" and not findPlainNative(replacement, "%", 1) then
		stringSubject = subject
		descriptor = patternText ~= nil and patternCache[patternText]
		if not descriptor then descriptor = patternEntry(patternText) end
		if descriptor then
			if descriptor.literal then
				if not descriptor.empty then
					return scanBytes(5, subject, patternText, replacement, limit)
				end
			elseif descriptor.zero then
				return scanBytes(4, subject, replacement, descriptor.scan, limit)
			end
		end
	end
	local subjectPointer, subjectLength = subjectView(subject, 1)
	if not descriptor then
		descriptor = patternText ~= nil and patternCache[patternText]
		if not descriptor then descriptor = patternEntry(patternText) end
	end
	local items, anchored, hasCaptures = programItems(descriptor, patternText)
	local output, scanPos, count = bufferNew(#subject), 1, 0
	local template
	while count ~= limit do
		local from, to
		local captures
		if hasCaptures then
			from, to, captures = findCaptures(subject, subjectPointer, subjectLength, items, anchored, scanPos)
		else
			from, to = findPlainEngine(subject, subjectPointer, subjectLength, items, anchored, scanPos)
		end
		if not from then break end
		-- The old path materialized the whole match here, so a non-string
		-- subject raised before any replacement ran; only that error is kept.
		if type(subject) ~= "string" then substring(subject, from, to) end

		local piece
		if replacementType == "function" then
			-- nil for a capture-free pattern, where values[1] would be the
			-- whole match anyway.
			local values = hasCaptures and captureValues(subject, captures, from, to) or nil
			if values then piece = replacement(unpack(values, 1, values.n))
			else piece = replacement(substring(subject, from, to)) end
		elseif replacementType == "table" then
			local values = hasCaptures and captureValues(subject, captures, from, to) or nil
			if values then piece = replacement[values[1]]
			else piece = replacement[substring(subject, from, to)] end
		else
			-- Parsed on the first match, so a bad replacement still only fails
			-- when something is actually replaced.
			template = template or parseReplacement(replacement)
		end

		if from > scanPos then output:putRange(subject, scanPos, from - 1) end
		if template then
			appendTemplate(output, subject, template, hasCaptures, captures, from, to)
		else
			-- A nil/false result keeps the whole match; otherwise the result's
			-- tostring is appended.
			output:put(piece == nil or piece == false ? substring(subject, from, to) : tostring(piece))
		end
		count += 1
		if to < from then
			if from <= subjectLength then output:putRange(subject, from, from) end
			scanPos = from + 1
		else
			scanPos = to + 1
		end
		if scanPos > subjectLength + 1 then break end
	end
	-- The old tail called sub() even when nothing matched, rejecting a
	-- non-string subject.
	if type(subject) ~= "string" then substring(subject, scanPos) end
	if scanPos <= subjectLength then output:putRange(subject, scanPos, subjectLength) end
	return output:tostring(), count
end
