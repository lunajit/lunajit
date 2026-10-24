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

--- The first match at or after `init`, as start, end and the capture list.
--- A retry state is { subjectPos, itemPos, kind, captureCount, openCaptures }:
--- kind 0 resumes at the position, kind 1 re-enters a lazy '-' item there, and
--- kind 2 is a capture-open marker whose pop ends the attempt.
local function findCaptures(subjectBytes, subjectLength, items, anchored, init)
	local captures = {}
	local itemCount = #items
	local subjectPos = init
	while true do
		local itemPos = 1
		local retries = {}
		local attemptStart = subjectPos   -- the attempt's start, for the return
		::attempt::
		while true do
			local item = items[itemPos]
			if not item then return attemptStart, subjectPos - 1, captures end
			local kind = item[1]
			if kind == 5 then                          -- (
				retries[#retries + 1] = { 0, 0, 2, captureSnapshot(captures) }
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
				if not capture then error("invalid capture index") end
				local length = 0
				while length < capture[2] do
					if subjectBytes[capture[1] + length] ~= subjectBytes[subjectPos + length] then goto fail end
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
						local current = subjectBytes[subjectPos + runLength]
						if current == nil then break end
						local matches = current >= rangeLo and current <= rangeHi
						if rangeCount > 1 then
							local index = 1
							while index < rangeCount * 2 - 2 do
								if current >= ranges[index] and current <= ranges[index + 1] then matches = true break end
								index = index + 2
							end
						end
						if negated == 1 then matches = not matches end
						if not matches then break end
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
						retries[#retries + 1] = { subjectPos + runLength - 1, itemPos + 1, 3, captureCount, openCaptures, earliestRetry }
					end
					subjectPos = subjectPos + runLength
					itemPos = itemPos + 1
				else
					-- A single-byte check: no quantifier, '?', or the lazy '-',
					-- which re-enters here from its retry state.
					local current = subjectBytes[subjectPos]
					local matches = false
					if current ~= nil then
						matches = current >= item[1] and current <= item[2]
						local rangeCount = item[4]
						if rangeCount > 1 then
							local ranges = item[6]
							local index = 1
							while index < rangeCount * 2 - 2 do
								if current >= ranges[index] and current <= ranges[index + 1] then matches = true break end
								index = index + 2
							end
						end
						if item[3] == 1 then matches = not matches end
					end
					if quantifier == 0 then
						if not matches then goto fail end
						subjectPos = subjectPos + 1
					elseif quantifier == 1 then
						if matches then
							if itemPos < itemCount then retries[#retries + 1] = { subjectPos, itemPos + 1, 0, captureSnapshot(captures) } end
							subjectPos = subjectPos + 1
						end
					else                                   -- quantifier 4: the lazy '-'
						if matches then
							if itemPos < itemCount then retries[#retries + 1] = { subjectPos + 1, itemPos, 1, captureSnapshot(captures) } end
						end
					end
					itemPos = itemPos + 1
				end
			end
		end
		::fail::
		local retry = retries[#retries]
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
--- frame allocated until a pattern position actually arms one.
local function findPlain(subjectBytes, subjectLength, items, anchored, init)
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
						local current = subjectBytes[subjectPos + runLength]
						if current == nil then break end
						local matches = current >= rangeLo and current <= rangeHi
						if rangeCount > 1 then
							local index = 1
							while index < rangeCount * 2 - 2 do
								if current >= ranges[index] and current <= ranges[index + 1] then matches = true break end
								index = index + 2
							end
						end
						if negated == 1 then matches = not matches end
						if not matches then break end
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
					local current = subjectBytes[subjectPos]
					local matches = false
					if current ~= nil then
						matches = current >= item[1] and current <= item[2]
						local rangeCount = item[4]
						if rangeCount > 1 then
							local ranges = item[6]
							local index = 1
							while index < rangeCount * 2 - 2 do
								if current >= ranges[index] and current <= ranges[index + 1] then matches = true break end
								index = index + 2
							end
						end
						if item[3] == 1 then matches = not matches end
					end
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
						if matches then
							if itemPos < itemCount then
								local retry = { subjectPos + 1, itemPos, 1 }
								if retries then retries[#retries + 1] = retry else retries = { retry } end
							end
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
--- pattern opened none.
local function captureValues(subject, captures, from, to)
	local values = { n = 0 }
	for index = 1, #captures do
		values[index] = substring(subject, captures[index][1], captures[index][1] + captures[index][2] - 1)
		values.n = index
	end
	if values.n == 0 then
		values[1] = substring(subject, from, to)
		values.n = 1
	end
	return values
end

return {
	findCaptures = findCaptures,
	findPlain = findPlain,
	captureValues = captureValues,
}
