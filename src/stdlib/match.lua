local libc, bufferNew, pattern, matcher, scanBytes = ...
local byte, substring = string.byte, string.sub
local stringBytes, subjectView, compilePattern, describe =
	pattern.stringBytes, pattern.subjectView, pattern.compilePattern, pattern.describe
local findCaptures, findPlain, captureValues =
	matcher.findCaptures, matcher.findPlain, matcher.captureValues
local packRanges, singleItem, singleCaptureItem =
	pattern.packRanges, pattern.singleItem, pattern.singleCaptureItem

local function normalizeInit(init, length)
	init = init ?? 1
	if init < 0 then init = length + init + 1 end
	if init < 1 then init = 1 end
	return init
end

--- The plain search: the native memmem route for the string shapes, and the
--- pointer route for the shapes it does not represent.  `init` is normalized.
local function findLiteral(subject, literal, init)
	if type(subject) == "string" and type(literal) == "string" and init % 1 == 0 then
		local from, to = scanBytes("plain", subject, literal, init)
		if not from then return nil end
		return from, to
	end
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

--- Whether a call may take the literal path.  A magic-free string is a
--- literal, but an empty pattern is left to the engine past the subject's end:
--- the engine reports a match there, while memmem reports none.  A fractional
--- init also stays on the engine, where subjectView gives the matcher a
--- 0-based byte table rather than a pointer.
local function takeLiteralPath(subject, patternText, init, literal)
	return type(subject) == "string" and literal
		and init % 1 == 0
		and (#patternText ~= 0 or init <= #subject + 1)
end

--- describe()'s cached pieces, with the old direct compile for a non-string
--- pattern so that shape keeps its exact error.
local function describePattern(patternText)
	local literal, items, anchored, hasCaptures = describe(patternText)
	if items then return literal, items, anchored, hasCaptures end
	items, anchored, hasCaptures = compilePattern(stringBytes(patternText))
	return false, items, anchored, hasCaptures
end

function string.find(subject, patternText, init, plain)
	init = normalizeInit(init, #subject)
	if plain then return findLiteral(subject, patternText, init) end
	local literal, items, anchored, hasCaptures = describePattern(patternText)
	if takeLiteralPath(subject, patternText, init, literal) then
		return findLiteral(subject, patternText, init)
	end
	-- One bare/'*'/'+' item (optionally wrapped in one capture) is a single
	-- native item scan, not an engine walk.
	local nativeView = type(subject) == "string" and init % 1 == 0
	if nativeView then
		local item = hasCaptures and singleCaptureItem(items) or singleItem(items)
		if item then
			local from, to = scanBytes("pos", subject, init, item[5], item[3],
				packRanges(item), anchored and 1 or 0)
			if not from then return nil end
			if not hasCaptures then return from, to end
			return from, to, substring(subject, from, to)
		end
	end
	local subjectPointer, subjectLength = subjectView(subject, init)
	local from, to
	if hasCaptures then
		local captures
		from, to, captures = findCaptures(subject, subjectPointer, subjectLength, items, anchored, init)
		if not from then return nil end
		if #captures == 0 then return from, to end
		local values = captureValues(subject, captures, from, to)
		return from, to, unpack(values, 1, values.n)
	end
	from, to = findPlain(subject, subjectPointer, subjectLength, items, anchored, init)
	if not from then return nil end
	return from, to
end

function string.match(subject, patternText, init)
	-- The subject's length comes first, so a non-string subject fails here,
	-- before any subject view is taken.
	local length = #subject
	local literal, items, anchored, hasCaptures = describePattern(patternText)
	if type(subject) == "string" and literal then
		local start = normalizeInit(init, length)
		if start % 1 == 0 and (#patternText ~= 0 or start <= length + 1) then
			local from, to = findLiteral(subject, patternText, start)
			if not from then return nil end
			-- The whole match is the literal itself.
			return patternText
		end
	end
	local start = normalizeInit(init, length)
	if type(subject) == "string" and start % 1 == 0 then
		local item = hasCaptures and singleCaptureItem(items) or singleItem(items)
		if item then
			local matched = scanBytes("str", subject, start, item[5], item[3],
				packRanges(item), anchored and 1 or 0)
			if matched == nil then return nil end
			return matched
		end
	end
	local subjectPointer, subjectLength = subjectView(subject, start)
	if not hasCaptures then
		local from, to = findPlain(subject, subjectPointer, subjectLength, items, anchored, start)
		if not from then return nil end
		return substring(subject, from, to)
	end
	local from, to, captures = findCaptures(subject, subjectPointer, subjectLength, items, anchored, start)
	if not from then return nil end
	local values = captureValues(subject, captures, from, to)
	return unpack(values, 1, values.n)
end

function string.gmatch(subject, patternText)
	-- The pattern compiles once; one of the iterators below then scans.
	local _, items, anchored, hasCaptures = describePattern(patternText)
	local scanPos = 1
	if not hasCaptures then
		-- A single greedy class item -- "[^,]+", "%d*", "%a+" -- scans in C
		-- through packed ranges; the iterator needs no engine walk.
		if not anchored and #items == 1 then
			local item = items[1]
			local quantifier = item[5]
			if (quantifier == 2 or quantifier == 3) and #item == 6 then
				local packed = packRanges(item)
				local negated = item[3]
				local position = 1
				return function()
					local piece, nextPos = scanBytes("gmatch", subject, position,
						quantifier, negated, packed)
					if piece == nil then return nil end
					position = nextPos
					return piece
				end
			end
		end
		-- The generic scan reads the subject through a pointer, never a copy.
		local subjectPointer, subjectLength = subjectView(subject, 1)
		return function()
			while scanPos <= subjectLength + 1 do
				local from, to = findPlain(subject, subjectPointer, subjectLength, items, anchored, scanPos)
				if not from then return nil end
				scanPos = to < from ? from + 1 : to + 1
				local matched = substring(subject, from, to)
				return matched
			end
		end
	end
	local subjectPointer, subjectLength = subjectView(subject, 1)
	return function()
		while scanPos <= subjectLength + 1 do
			local from, to, captures = findCaptures(subject, subjectPointer, subjectLength, items, anchored, scanPos)
			if not from then return nil end
			scanPos = to < from ? from + 1 : to + 1
			local values = captureValues(subject, captures, from, to)
			return unpack(values, 1, values.n)
		end
	end
end

--- A parsed replacement template.  Each part is { kind, ... }: kind 1 is
--- literal text (the text follows), 2 is %0 (the whole match), 3 is %%, and 4
--- is a %1..%9 reference (the raw directive byte follows, or nothing at the end
--- of the string).  Validation stays at match time, so a bad directive only
--- fails once something is actually replaced.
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

--- Appends a parsed replacement to `output`.  Literal parts and capture
--- references copy subject ranges directly, so a string replacement allocates
--- neither a per-match buffer nor the whole match.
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
	-- The native gsub entries take a verbatim replacement and a numeric limit;
	-- a template ('%'), a function/table replacement, or a non-number limit
	-- keeps the Lua walk.
	local replacementType = type(replacement)
	if type(subject) == "string" and type(replacement) == "string"
		and type(limit) == "number" and not replacement:find("%", 1, true) then
		local literal, items, anchored, hasCaptures = describePattern(patternText)
		if not hasCaptures then
			if literal and #patternText > 0 then
				return scanBytes("gsubliteral", subject, patternText, replacement, limit)
			end
			local item = singleItem(items)
			if item and item[5] == 0 then
				return scanBytes("gsubitem", subject, replacement, packRanges(item),
					item[3], anchored and 1 or 0, limit)
			end
		end
	end
	-- Classified once: the replacement kind cannot change during the scan, so
	-- the per-match type tests and template parsing are gone.
	local subjectPointer, subjectLength = subjectView(subject, 1)
	local _, items, anchored, hasCaptures = describePattern(patternText)
	local output, scanPos, count = bufferNew(#subject), 1, 0
	local template
	while count ~= limit do
		local from, to
		local captures
		if hasCaptures then
			from, to, captures = findCaptures(subject, subjectPointer, subjectLength, items, anchored, scanPos)
		else
			from, to = findPlain(subject, subjectPointer, subjectLength, items, anchored, scanPos)
		end
		if not from then break end
		-- The old path materialized the whole match for every replacement kind,
		-- so a non-string subject raised here before any replacement ran.  Only
		-- the error is kept; a string subject takes the template/range path and
		-- allocates nothing.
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
			-- The exact expression the per-match path used, precedence included:
			-- the ternary binds tighter than `or`, so a nil result puts "true",
			-- false keeps the whole match, and a function/table result's
			-- tostring runs once per match.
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
	-- The old tail appended sub(subject, scanPos), which rejected a non-string
	-- subject even when nothing matched.
	if type(subject) ~= "string" then substring(subject, scanPos) end
	if scanPos <= subjectLength then output:putRange(subject, scanPos, subjectLength) end
	return output:tostring(), count
end
