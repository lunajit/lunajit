local libc, bufferNew, pattern, matcher = ...
local byte, char, substring = string.byte, string.char, string.sub
local stringBytes, compilePattern = pattern.stringBytes, pattern.compilePattern
local findCaptures, findPlain, captureValues = matcher.findCaptures, matcher.findPlain, matcher.captureValues

function string.len(text) return #text end

function string.rep(text, count, separator)
	count = math.floor(tonumber(count) or error("string.rep expects a number", 2))
	if count <= 0 then return "" end
	local separatorLength = separator ~= nil and #tostring(separator) or 0
	local output = bufferNew(#text * count + separatorLength * (count - 1))
	for index = 1, count do
		if index > 1 and separatorLength > 0 then output:put(separator) end
		output:put(text)
	end
	return output:tostring()
end

function string.reverse(text)
	local length = #text
	local output = bufferNew(length)
	for index = length, 1, -1 do output:put(substring(text, index, index)) end
	return output:tostring()
end

local function shiftCase(text, from, to, delta)
	local output = bufferNew(#text)
	for index = 1, #text do
		local current = byte(text, index)
		output:put((current >= from and current <= to) ? char(current + delta) : substring(text, index, index))
	end
	return output:tostring()
end

function string.upper(text) return shiftCase(text, 97, 122, -32) end
function string.lower(text) return shiftCase(text, 65, 90, 32) end

local function normalizeInit(init, length)
	init = init ?? 1
	if init < 0 then init = length + init + 1 end
	if init < 1 then init = 1 end
	return init
end

function string.find(subject, patternText, init, plain)
	init = normalizeInit(init, #subject)
	if plain then
		local patternLength = #patternText
		if init > #subject + 1 or patternLength > #subject - init + 1 then return nil end
		local base = ffi.cast(ffi.ptr, subject)
		local start = base + (init - 1)
		local hit = libc.memmem(start, #subject - init + 1, patternText, patternLength)
		if not hit then return nil end
		-- Pointer subtraction gives the byte offset without converting an address
		-- to a number, which keeps the ASLR bits internal.
		local from = init + (hit - start)
		return from, from + patternLength - 1
	end
	local subjectBytes, subjectLength = stringBytes(subject)
	local items, anchored, hasCaptures = compilePattern(stringBytes(patternText))
	local from, to
	if hasCaptures then
		local captures
		from, to, captures = findCaptures(subjectBytes, subjectLength, items, anchored, init)
		if not from then return nil end
		if #captures == 0 then return from, to end
		local values = captureValues(subject, captures, from, to)
		return from, to, unpack(values, 1, values.n)
	end
	from, to = findPlain(subjectBytes, subjectLength, items, anchored, init)
	if not from then return nil end
	return from, to
end

function string.match(subject, patternText, init)
	local subjectBytes, subjectLength = stringBytes(subject)
	local items, anchored, hasCaptures = compilePattern(stringBytes(patternText))
	local start = normalizeInit(init, #subject)
	if not hasCaptures then
		local from, to = findPlain(subjectBytes, subjectLength, items, anchored, start)
		if not from then return nil end
		return substring(subject, from, to)
	end
	local from, to, captures = findCaptures(subjectBytes, subjectLength, items, anchored, start)
	if not from then return nil end
	local values = captureValues(subject, captures, from, to)
	return unpack(values, 1, values.n)
end

function string.gmatch(subject, patternText)
	-- The pattern compiles once; one of the iterators below then scans.
	local items, anchored, hasCaptures = compilePattern(stringBytes(patternText))
	local scanPos = 1
	if not hasCaptures then
		-- A single greedy class item (e.g. "[^,]+", "%d*") scans with the item's
		-- fields as plain locals, without walking the items or calling the
		-- matcher per match.
		if not anchored and #items == 1 then
			local item = items[1]
			local quantifier = item[5]
			if quantifier == 2 or quantifier == 3 then
				local subjectLength = #subject
				local subjectPointer = ffi.cast(ffi.ptr(ffi.u8), subject)
				local rangeLo, rangeHi, negated, rangeCount, ranges = item[1], item[2], item[3], item[4], item[6]
				-- The match is handed back through `found` and a break, not a
				-- return, which would keep the JIT from compiling the loop.
				if rangeCount == 1 and negated == 1 then
					-- A negated range: the bytes outside [rangeLo, rangeHi].
					return function()
						local found
						while scanPos <= subjectLength + 1 do
							local runLength = 0
							while true do
								if scanPos + runLength > subjectLength then break end
								local current = subjectPointer[scanPos + runLength - 1]
								if current >= rangeLo and current <= rangeHi then break end
								runLength = runLength + 1
							end
							local from = scanPos
							if quantifier == 3 and runLength == 0 then
								-- '+' needs at least one byte: skip and rescan.
								scanPos = scanPos + 1
							else
								scanPos = scanPos + (runLength > 0 and runLength or 1)
								found = substring(subject, from, from + runLength - 1)
								break
							end
						end
						return found
					end
				elseif rangeCount == 1 then
					-- A plain range: the bytes inside [rangeLo, rangeHi].
					return function()
						local found
						while scanPos <= subjectLength + 1 do
							local runLength = 0
							while true do
								if scanPos + runLength > subjectLength then break end
								local current = subjectPointer[scanPos + runLength - 1]
								if current < rangeLo or current > rangeHi then break end
								runLength = runLength + 1
							end
							local from = scanPos
							if quantifier == 3 and runLength == 0 then
								scanPos = scanPos + 1
							else
								scanPos = scanPos + (runLength > 0 and runLength or 1)
								found = substring(subject, from, from + runLength - 1)
								break
							end
						end
						return found
					end
				else
					-- A set: the first range is in rangeLo/rangeHi, the rest in
					-- `ranges`.
					return function()
						local found
						while scanPos <= subjectLength + 1 do
							local runLength = 0
							while true do
								if scanPos + runLength > subjectLength then break end
								local current = subjectPointer[scanPos + runLength - 1]
								local matches = current >= rangeLo and current <= rangeHi
								local index = 1
								while index < rangeCount * 2 - 2 do
									if current >= ranges[index] and current <= ranges[index + 1] then matches = true break end
									index = index + 2
								end
								if negated == 1 then matches = not matches end
								if not matches then break end
								runLength = runLength + 1
							end
							local from = scanPos
							if quantifier == 3 and runLength == 0 then
								scanPos = scanPos + 1
							else
								scanPos = scanPos + (runLength > 0 and runLength or 1)
								found = substring(subject, from, from + runLength - 1)
								break
							end
						end
						return found
					end
				end
			end
		end
		-- The generic scan needs the subject's bytes, decoded lazily so the fast
		-- paths above never copy it.
		local subjectBytes, subjectLength = stringBytes(subject)
		return function()
			while scanPos <= subjectLength + 1 do
				local from, to = findPlain(subjectBytes, subjectLength, items, anchored, scanPos)
				if not from then return nil end
				scanPos = to < from ? from + 1 : to + 1
				local matched = substring(subject, from, to)
				return matched
			end
		end
	end
	local subjectBytes, subjectLength = stringBytes(subject)
	return function()
		while scanPos <= subjectLength + 1 do
			local from, to, captures = findCaptures(subjectBytes, subjectLength, items, anchored, scanPos)
			if not from then return nil end
			scanPos = to < from ? from + 1 : to + 1
			local values = captureValues(subject, captures, from, to)
			return unpack(values, 1, values.n)
		end
	end
end

function string.gsub(subject, patternText, replacement, limit)
	limit = limit ?? -1
	local subjectBytes, subjectLength = stringBytes(subject)
	local items, anchored, hasCaptures = compilePattern(stringBytes(patternText))
	local output, scanPos, count = bufferNew(#subject), 1, 0
	while count ~= limit do
		local from, to
		local captures
		if hasCaptures then
			from, to, captures = findCaptures(subjectBytes, subjectLength, items, anchored, scanPos)
		else
			from, to = findPlain(subjectBytes, subjectLength, items, anchored, scanPos)
		end
		if not from then break end
		-- nil for a capture-free pattern, where values[1] would be the whole
		-- match anyway.
		local values = hasCaptures and captureValues(subject, captures, from, to) or nil
		local wholeMatch = substring(subject, from, to)

		local piece
		if type(replacement) == "function" then
			if values then piece = replacement(unpack(values, 1, values.n)) else piece = replacement(wholeMatch) end
		elseif type(replacement) == "table" then
			if values then piece = replacement[values[1]] else piece = replacement[wholeMatch] end
		else
			local replacementBuffer = bufferNew(#replacement)
			local index = 1
			while index <= #replacement do
				local current = byte(replacement, index)
				if current == 37 then
					local directive = byte(replacement, index + 1)
					replacementBuffer:put(directive == 48 ? wholeMatch : (directive == 37 ? "%" : tostring(values and values[directive - 48])))
					index += 2
				else
					replacementBuffer:put(substring(replacement, index, index))
					index += 1
				end
			end
			piece = replacementBuffer:tostring()
		end

		output:put(substring(subject, scanPos, from - 1), piece == nil or piece == false ? wholeMatch : tostring(piece))
		count += 1
		if to < from then
			output:put(substring(subject, from, from))
			scanPos = from + 1
		else
			scanPos = to + 1
		end
		if scanPos > #subject + 1 then break end
	end
	output:put(substring(subject, scanPos))
	return output:tostring(), count
end
