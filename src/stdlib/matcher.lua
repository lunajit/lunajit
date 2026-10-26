local substring = string.sub

--- The capture-list snapshot a retry state restores: the entry count and the
--- indices of the entries still open ({ start, -1 }).
local function captureSnapshot(captures)
	local count = #captures
	local openCaptures
	if count > 0 then
		for index = 1, count do
			if captures[index][2] == -1 then
				if not openCaptures then openCaptures = {} end
				openCaptures[#openCaptures + 1] = index
			end
		end
	end
	return count, openCaptures
end

local function restoreCaptures(captures, count, openCaptures)
	if #captures > count then
		for index = #captures, count + 1, -1 do captures[index] = nil end
	end
	if openCaptures then
		for index = 1, #openCaptures do captures[openCaptures[index]][2] = -1 end
	end
end

--- Whether a byte matches an item's ranges before the quantifier is applied.
--- `current` is nil outside the subject or at a fractional position, and never
--- matches (negation included), exactly as the old byte table's nil did.
local function byteMatches(current, rangeLo, rangeHi, negated, rangeCount, ranges)
	if current == nil then return false end
	local matches = current >= rangeLo and current <= rangeHi
	if rangeCount > 1 then
		local index = 1
		while index < rangeCount * 2 - 2 do
			if current >= ranges[index] and current <= ranges[index + 1] then matches = true break end
			index = index + 2
		end
	end
	if negated == 1 then return not matches end
	return matches
end

--- The first match at or after `init`, as start, end and the capture list.
--- A retry state is { subjectPos, itemPos, kind, captureCount, openCaptures }:
--- kind 0 resumes at the position, kind 1 re-enters a lazy '-' item there, and
--- kind 2 is a capture-open marker whose pop ends the attempt.
---
--- `subject` is not read here; it is the backing string that keeps the
--- pointer's memory reachable for the whole call, so the collector cannot
--- reclaim it while the engine walks it.  `subjectPointer` is the subject's
--- byte pointer (0-based indexing) or, for the fractional-init compatibility
--- path, a 0-based byte table; every read is bounds-checked so a pointer is
--- never dereferenced outside the subject.
local function findCaptures(subject, subjectPointer, subjectLength, items, anchored, init)
	local captures = {}
	local itemCount = #items
	local subjectPos = init
	while true do
		local itemPos = 1
		local retries
		local attemptStart = subjectPos   -- the attempt's start, for the return
		::attempt::
		while true do
			local item = items[itemPos]
			if not item then return attemptStart, subjectPos - 1, captures end
			local kind = item[1]
			if kind == 5 then                          -- (
				local captureCount, openCaptures = captureSnapshot(captures)
				local frame = { 0, 0, 2, captureCount, openCaptures }
				if retries then retries[#retries + 1] = frame else retries = { frame } end
				captures[#captures + 1] = { subjectPos, -1 }
				itemPos = itemPos + 1
			elseif kind == 6 then                      -- )
				local open = #captures
				while open >= 1 and captures[open][2] ~= -1 do open = open - 1 end
				if open < 1 then error("invalid pattern capture")
				else captures[open][2] = subjectPos - captures[open][1] end
				itemPos = itemPos + 1
			elseif kind == 7 then                      -- %n
				local capture = captures[item[2]]
				-- Lua 5.1's check_capture rejects both a missing and a still
				-- open capture with the same message; an open one has no
				-- length to compare against.
				if not capture or capture[2] == -1 then error("invalid capture index") end
				local length = 0
				while length < capture[2] do
					-- Both reads are bounds-checked: a back-reference can point
					-- at any capture, including one that ended at the subject's
					-- edge, and an out-of-range byte reads as nil.
					local sourcePos, destPos = capture[1] + length, subjectPos + length
					local source, dest
					if sourcePos >= 1 and sourcePos <= subjectLength then source = subjectPointer[sourcePos - 1] end
					if destPos >= 1 and destPos <= subjectLength then dest = subjectPointer[destPos - 1] end
					if source ~= dest then goto fail end
					length = length + 1
				end
				subjectPos = subjectPos + length   -- 0 for an open capture, whose length is -1
				itemPos = itemPos + 1
			elseif kind == 8 then                      -- $
				if subjectPos > subjectLength then return attemptStart, subjectPos - 1, captures end
				goto fail
			else
				local quantifier = item[5]
				if quantifier == 2 or quantifier == 3 then
					-- The run of matching bytes, counted with no call per byte;
					-- the retries are armed lazily, one frame per shorter run.
					local rangeLo, rangeHi, negated, rangeCount, ranges = item[1], item[2], item[3], item[4], item[6]
					local runLength = 0
					while true do
						local position = subjectPos + runLength
						local current
						if position >= 1 and position <= subjectLength then current = subjectPointer[position - 1] end
						if not byteMatches(current, rangeLo, rangeHi, negated, rangeCount, ranges) then break end
						runLength = runLength + 1
					end
					if quantifier == 3 and runLength == 0 then goto fail end
					-- The earliest retry position, exclusive: '+' keeps one byte,
					-- so its retries stop one position later.
					local earliestRetry = quantifier == 3 ? subjectPos : subjectPos - 1
					-- A trailing quantifier arms no retry: nothing can fail after
					-- the last item.
					if itemPos < itemCount and subjectPos + runLength - 1 > earliestRetry then
						local captureCount, openCaptures = captureSnapshot(captures)
						local frame = { subjectPos + runLength - 1, itemPos + 1, 3, captureCount, openCaptures, earliestRetry }
						if retries then retries[#retries + 1] = frame else retries = { frame } end
					end
					subjectPos = subjectPos + runLength
					itemPos = itemPos + 1
				else
					-- A single-byte check: no quantifier, '?', or the lazy '-',
					-- which re-enters here from its retry state.
					local current
					if subjectPos >= 1 and subjectPos <= subjectLength then current = subjectPointer[subjectPos - 1] end
					local matches = byteMatches(current, item[1], item[2], item[3], item[4], item[6])
					if quantifier == 0 then
						if not matches then goto fail end
						subjectPos = subjectPos + 1
					elseif quantifier == 1 then
						if matches then
							if itemPos < itemCount then
								local captureCount, openCaptures = captureSnapshot(captures)
								local frame = { subjectPos, itemPos + 1, 0, captureCount, openCaptures }
								if retries then retries[#retries + 1] = frame else retries = { frame } end
							end
							subjectPos = subjectPos + 1
						end
					else                                   -- quantifier 4: the lazy '-'
						if matches and itemPos < itemCount then
							local captureCount, openCaptures = captureSnapshot(captures)
							local frame = { subjectPos + 1, itemPos, 1, captureCount, openCaptures }
							if retries then retries[#retries + 1] = frame else retries = { frame } end
						end
					end
					itemPos = itemPos + 1
				end
			end
		end
		::fail::
		local retry = retries and retries[#retries]
		if not retry then
			if anchored or attemptStart > subjectLength then return nil end
			subjectPos = attemptStart + 1
		else
			restoreCaptures(captures, retry[4], retry[5])
			retries[#retries] = nil
			if retry[3] == 2 then
				-- A capture-open marker: its subtree failed, so keep popping; a
				-- retry state armed by a quantifier sits below it.
				goto fail
			else
				subjectPos, itemPos = retry[1], retry[2]
				if retry[3] == 3 and subjectPos - 1 > retry[6] then
					-- A greedy run's retry: one byte fewer next time.
					retries[#retries + 1] = { subjectPos - 1, itemPos, 3, retry[4], retry[5], retry[6] }
				end
				goto attempt
			end
		end
	end
end

--- findCaptures for a pattern with no captures: no capture list, and no retry
--- frame allocated until a pattern position actually arms one.  `subject` is
--- only the keepalive for the pointer (see findCaptures).
local function findPlain(subject, subjectPointer, subjectLength, items, anchored, init)
	local itemCount = #items
	local subjectPos = init
	while true do
		local itemPos = 1
		local retries
		local attemptStart = subjectPos
		::attempt::
		while true do
			local item = items[itemPos]
			if not item then return attemptStart, subjectPos - 1 end
			local kind = item[1]
			if kind == 8 then                          -- $
				if subjectPos > subjectLength then return attemptStart, subjectPos - 1 end
				goto fail
			else
				local quantifier = item[5]
				if quantifier == 2 or quantifier == 3 then
					local rangeLo, rangeHi, negated, rangeCount, ranges = item[1], item[2], item[3], item[4], item[6]
					local runLength = 0
					while true do
						local position = subjectPos + runLength
						local current
						if position >= 1 and position <= subjectLength then current = subjectPointer[position - 1] end
						if not byteMatches(current, rangeLo, rangeHi, negated, rangeCount, ranges) then break end
						runLength = runLength + 1
					end
					if quantifier == 3 and runLength == 0 then goto fail end
					local earliestRetry = quantifier == 3 ? subjectPos : subjectPos - 1
					if itemPos < itemCount and subjectPos + runLength - 1 > earliestRetry then
						local retry = { subjectPos + runLength - 1, itemPos + 1, 3, earliestRetry }
						if retries then retries[#retries + 1] = retry else retries = { retry } end
					end
					subjectPos = subjectPos + runLength
					itemPos = itemPos + 1
				else
					local current
					if subjectPos >= 1 and subjectPos <= subjectLength then current = subjectPointer[subjectPos - 1] end
					local matches = byteMatches(current, item[1], item[2], item[3], item[4], item[6])
					if quantifier == 0 then
						if not matches then goto fail end
						subjectPos = subjectPos + 1
					elseif quantifier == 1 then
						if matches then
							if itemPos < itemCount then
								local retry = { subjectPos, itemPos + 1, 0 }
								if retries then retries[#retries + 1] = retry else retries = { retry } end
							end
							subjectPos = subjectPos + 1
						end
					else                                   -- quantifier 4: the lazy '-'
						if matches and itemPos < itemCount then
							local retry = { subjectPos + 1, itemPos, 1 }
							if retries then retries[#retries + 1] = retry else retries = { retry } end
						end
					end
					itemPos = itemPos + 1
				end
			end
		end
		::fail::
		local retry = retries and retries[#retries]
		if not retry then
			if anchored or attemptStart > subjectLength then return nil end
			subjectPos = attemptStart + 1
		else
			retries[#retries] = nil
			subjectPos, itemPos = retry[1], retry[2]
			if retry[3] == 3 and subjectPos - 1 > retry[4] then
				-- A greedy run's retry: one byte fewer next time.
				retries[#retries + 1] = { subjectPos - 1, itemPos, 3, retry[4] }
			end
			goto attempt
		end
	end
end

--- The captures of a match as (start, end) substrings; the whole match when the
--- pattern opened none.  Capture positions index the same subject string the
--- pointer was taken from, so the caller keeps that string referenced.
local function captureValues(subject, captures, from, to)
	local values = { n = 0 }
	for index = 1, #captures do
		local capture = captures[index]
		-- A pattern can end while a capture is still open.  Lua only notices
		-- when it materializes the captures, which is here.
		if capture[2] == -1 then error("unfinished capture") end
		values[index] = substring(subject, capture[1], capture[1] + capture[2] - 1)
		values.n = index
	end
	if values.n == 0 then
		values[1] = substring(subject, from, to)
		values.n = 1
	end
	return values
end

--- The three single-item gmatch scanners: a negated range, a plain range, and
--- a multi-range set, each with a greedy '*' or '+' quantifier.  One dispatcher
--- picks the closure; it returns nil for any item the scanners do not cover, so
--- gmatch falls back to the generic engine.
local function singleItemScanner(subject, subjectPointer, subjectLength, item)
	local quantifier = item[5]
	if quantifier ~= 2 and quantifier ~= 3 then return nil end
	local rangeLo, rangeHi, negated, rangeCount, ranges = item[1], item[2], item[3], item[4], item[6]
	local scanPos = 1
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
		-- A set: the first range is in rangeLo/rangeHi, the rest in `ranges`.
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

return {
	findCaptures = findCaptures,
	findPlain = findPlain,
	captureValues = captureValues,
	singleItemScanner = singleItemScanner,
}
