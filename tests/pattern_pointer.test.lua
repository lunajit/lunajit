-- The pattern matcher reads subjects through an ffi byte pointer plus a length
-- instead of decoding them into a byte table (U20/S2), and the three gmatch
-- single-item scanners live in matcher.lua behind one dispatcher (U20/S5).
--
-- This test keeps a copy of the pre-refactor byte-table engine and compares it
-- against the shipped string functions over a corpus of fixed and generated
-- subjects, patterns and init offsets: empty matches, captures, %n
-- back-references, anchors, NUL/high bytes, and fractional inits.

local test    = require("lde-test")
local lex     = require("lj.compiler.lexer")
local parse   = require("lj.compiler.parser")
local compile = require("lj.compiler.codegen")
local process = require("process")

local VM      = os.getenv("LJ_VM") or "vm/target/lj"

---@param src string
---@return string
local function out(src)
	local proto = compile(parse(lex(src, "<test>"), "<test>"))
	local code, stdout, stderr = process.exec(VM, { "-" }, { stdin = proto:bytecode() })
	if code ~= 0 then error(stderr or "vm failed") end
	return ((stdout or ""):gsub("\n$", ""))
end

local program = [==[
local refByte, refSub, refChar = string.byte, string.sub, string.char
local format = string.format
local escape

-- ============================================================================
-- Reference engine: the byte-table implementation this refactor replaced.
-- ============================================================================

--- Decodes a string into a 1-based array of its bytes.
local function refStringBytes(subject)
	local length = #subject
	local bytes = table.new(length)
	local position = 1
	while position <= length do
		local last = position + 63 < length and position + 63 or length
		local chunk = { refByte(subject, position, last) }
		for index = 1, #chunk do bytes[position + index - 1] = chunk[index] end
		position = last + 1
	end
	return bytes, length
end

local REF_CHARACTER_CLASSES = {
	[97]  = { 65, 90, 97, 122 },
	[99]  = { 0, 31, 127, 127 },
	[100] = { 48, 57 },
	[108] = { 97, 122 },
	[112] = { 33, 47, 58, 64, 91, 96, 123, 126 },
	[115] = { 9, 13, 32, 32 },
	[117] = { 65, 90 },
	[119] = { 48, 57, 65, 90, 97, 122 },
	[120] = { 48, 57, 65, 70, 97, 102 },
}

local function refClassRanges(classByte)
	local offset = classByte >= 97 and classByte <= 122 and 0 or 32
	local ranges = REF_CHARACTER_CLASSES[classByte + offset]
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

local function refRangesItem(ranges, negated)
	local item = { ranges[1], ranges[2], negated, #ranges / 2, 0, {} }
	if #ranges > 2 then
		for index = 3, #ranges do item[6][index - 2] = ranges[index] end
	end
	return item
end

local function refCompilePattern(patternBytes)
	local patternLength = #patternBytes
	local anchored = patternLength >= 1 and patternBytes[1] == 94
	local items = {}
	local position = anchored and 2 or 1
	local hasCaptures = false
	while position <= patternLength do
		local current = patternBytes[position]
		local item
		if current == 40 then
			item = { 5 }
			hasCaptures = true
			position = position + 1
		elseif current == 41 then
			item = { 6 }
			position = position + 1
		elseif current == 36 and position == patternLength then
			item = { 8 }
			position = position + 1
		elseif current == 37 then
			local classByte = patternBytes[position + 1]
			if classByte and classByte >= 49 and classByte <= 57 then
				item = { 7, classByte - 48 }
				hasCaptures = true
			else
				item = refRangesItem(refClassRanges(classByte), 0)
			end
			position = position + 2
		elseif current == 91 then
			local scan = position + 1
			local negated = 0
			if patternBytes[scan] == 94 then negated = 1 scan = scan + 1 end
			local ranges = {}
			if patternBytes[scan] == 93 then
				ranges[#ranges + 1] = 93
				ranges[#ranges + 1] = 93
				scan = scan + 1
			end
			while patternBytes[scan] ~= 93 do
				if patternBytes[scan] == nil then error("malformed pattern (missing ']')") end
				local first = patternBytes[scan]
				if first == 37 then
					local classBytes = refClassRanges(patternBytes[scan + 1])
					for index = 1, #classBytes, 2 do
						ranges[#ranges + 1] = classBytes[index]
						ranges[#ranges + 1] = classBytes[index + 1]
					end
					scan = scan + 2
				elseif patternBytes[scan + 1] == 45 and patternBytes[scan + 2] ~= 93 then
					ranges[#ranges + 1] = first
					ranges[#ranges + 1] = patternBytes[scan + 2]
					scan = scan + 3
				else
					ranges[#ranges + 1] = first
					ranges[#ranges + 1] = first
					scan = scan + 1
				end
			end
			item = refRangesItem(ranges, negated)
			position = scan + 1
		elseif current == 46 then
			item = { 0, 255, 0, 1, 0, {} }
			position = position + 1
		else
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

local function refCaptureSnapshot(captures)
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

local function refRestoreCaptures(captures, count, openCaptures)
	if #captures > count then
		for index = #captures, count + 1, -1 do captures[index] = nil end
	end
	if openCaptures then
		for index = 1, #openCaptures do captures[openCaptures[index]][2] = -1 end
	end
end

local function refFindCaptures(subjectBytes, subjectLength, items, anchored, init)
	local captures = {}
	local itemCount = #items
	local subjectPos = init
	while true do
		local itemPos = 1
		local retries = {}
		local attemptStart = subjectPos
		::attempt::
		while true do
			local item = items[itemPos]
			if not item then return attemptStart, subjectPos - 1, captures end
			local kind = item[1]
			if kind == 5 then
				retries[#retries + 1] = { 0, 0, 2, refCaptureSnapshot(captures) }
				captures[#captures + 1] = { subjectPos, -1 }
				itemPos = itemPos + 1
			elseif kind == 6 then
				local open = #captures
				while open >= 1 and captures[open][2] ~= -1 do open = open - 1 end
				if open < 1 then error("invalid pattern capture")
				else captures[open][2] = subjectPos - captures[open][1] end
				itemPos = itemPos + 1
			elseif kind == 7 then
				local capture = captures[item[2]]
				if not capture then error("invalid capture index") end
				local length = 0
				while length < capture[2] do
					if subjectBytes[capture[1] + length] ~= subjectBytes[subjectPos + length] then goto fail end
					length = length + 1
				end
				subjectPos = subjectPos + length
				itemPos = itemPos + 1
			elseif kind == 8 then
				if subjectPos > subjectLength then return attemptStart, subjectPos - 1, captures end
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
					local earliestRetry = quantifier == 3 and subjectPos or subjectPos - 1
					if itemPos < itemCount and subjectPos + runLength - 1 > earliestRetry then
						local captureCount, openCaptures = refCaptureSnapshot(captures)
						retries[#retries + 1] = { subjectPos + runLength - 1, itemPos + 1, 3, captureCount, openCaptures, earliestRetry }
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
							if itemPos < itemCount then retries[#retries + 1] = { subjectPos, itemPos + 1, 0, refCaptureSnapshot(captures) } end
							subjectPos = subjectPos + 1
						end
					else
						if matches then
							if itemPos < itemCount then retries[#retries + 1] = { subjectPos + 1, itemPos, 1, refCaptureSnapshot(captures) } end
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
			refRestoreCaptures(captures, retry[4], retry[5])
			retries[#retries] = nil
			if retry[3] == 2 then
				goto fail
			else
				subjectPos, itemPos = retry[1], retry[2]
				if retry[3] == 3 and subjectPos - 1 > retry[6] then
					retries[#retries + 1] = { subjectPos - 1, itemPos, 3, retry[4], retry[5], retry[6] }
				end
				goto attempt
			end
		end
	end
end

local function refFindPlain(subjectBytes, subjectLength, items, anchored, init)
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
			if kind == 8 then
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
					local earliestRetry = quantifier == 3 and subjectPos or subjectPos - 1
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
					else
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
				retries[#retries + 1] = { subjectPos - 1, itemPos, 3, retry[4] }
			end
			goto attempt
		end
	end
end

local function refCaptureValues(subject, captures, from, to)
	local values = { n = 0 }
	for index = 1, #captures do
		values[index] = refSub(subject, captures[index][1], captures[index][1] + captures[index][2] - 1)
		values.n = index
	end
	if values.n == 0 then
		values[1] = refSub(subject, from, to)
		values.n = 1
	end
	return values
end

local function refNormalizeInit(init, length)
	init = init or 1
	if init < 0 then init = length + init + 1 end
	if init < 1 then init = 1 end
	return init
end

local function refFind(subject, compiled, init)
	local subjectBytes, subjectLength = refStringBytes(subject)
	local items, anchored, hasCaptures = compiled.items, compiled.anchored, compiled.hasCaptures
	local start = refNormalizeInit(init, #subject)
	if hasCaptures then
		local from, to, captures = refFindCaptures(subjectBytes, subjectLength, items, anchored, start)
		if not from then return nil end
		if #captures == 0 then return from, to end
		local values = refCaptureValues(subject, captures, from, to)
		return from, to, unpack(values, 1, values.n)
	end
	local from, to = refFindPlain(subjectBytes, subjectLength, items, anchored, start)
	if not from then return nil end
	return from, to
end

local function refMatch(subject, compiled, init)
	local subjectBytes, subjectLength = refStringBytes(subject)
	local items, anchored, hasCaptures = compiled.items, compiled.anchored, compiled.hasCaptures
	local start = refNormalizeInit(init, #subject)
	if not hasCaptures then
		local from, to = refFindPlain(subjectBytes, subjectLength, items, anchored, start)
		if not from then return nil end
		return refSub(subject, from, to)
	end
	local from, to, captures = refFindCaptures(subjectBytes, subjectLength, items, anchored, start)
	if not from then return nil end
	local values = refCaptureValues(subject, captures, from, to)
	return unpack(values, 1, values.n)
end

local function refGsub(subject, compiled, replacement, limit)
	limit = limit or -1
	local subjectBytes, subjectLength = refStringBytes(subject)
	local items, anchored, hasCaptures = compiled.items, compiled.anchored, compiled.hasCaptures
	local parts, scanPos, count = {}, 1, 0
	while count ~= limit do
		local from, to, captures
		if hasCaptures then
			from, to, captures = refFindCaptures(subjectBytes, subjectLength, items, anchored, scanPos)
		else
			from, to = refFindPlain(subjectBytes, subjectLength, items, anchored, scanPos)
		end
		if not from then break end
		local values = hasCaptures and refCaptureValues(subject, captures, from, to) or nil
		local wholeMatch = refSub(subject, from, to)
		local piece
		if values then piece = replacement(unpack(values, 1, values.n)) else piece = replacement(wholeMatch) end
		parts[#parts + 1] = refSub(subject, scanPos, from - 1)
		if piece == nil or piece == false then piece = wholeMatch else piece = tostring(piece) end
		parts[#parts + 1] = piece
		count = count + 1
		if to < from then
			parts[#parts + 1] = refSub(subject, from, from)
			scanPos = from + 1
		else
			scanPos = to + 1
		end
		if scanPos > #subject + 1 then break end
	end
	parts[#parts + 1] = refSub(subject, scanPos)
	return table.concat(parts), count
end

local function refGmatchValues(subject, compiled, max)
	local subjectBytes, subjectLength = refStringBytes(subject)
	local items, anchored, hasCaptures = compiled.items, compiled.anchored, compiled.hasCaptures
	local out, count, scanPos = {}, 0, 1
	while count < max do
		-- The iterator gives up once the scan position passes the subject's
		-- end; the empty pattern otherwise reports a match at every offset.
		if scanPos > subjectLength + 1 then break end
		local from, to, captures
		if hasCaptures then
			from, to, captures = refFindCaptures(subjectBytes, subjectLength, items, anchored, scanPos)
		else
			from, to = refFindPlain(subjectBytes, subjectLength, items, anchored, scanPos)
		end
		if not from then break end
		local value
		if hasCaptures then
			local values = refCaptureValues(subject, captures, from, to)
			value = values[1]
		else
			value = refSub(subject, from, to)
		end
		count = count + 1
		out[count] = escape(value)
		scanPos = to < from and from + 1 or to + 1
	end
	return table.concat(out, "|")
end

-- ============================================================================
-- Result serialization and corpus
-- ============================================================================

function escape(value)
	if type(value) == "string" then
		return '"' .. value:gsub(".", function(current) return format("\\%03d", refByte(current)) end) .. '"'
	end
	return tostring(value)
end

local function packResult(ok, ...)
	local count = select("#", ...)
	local parts = { tostring(ok), tostring(count) }
	for index = 1, count do parts[#parts + 1] = escape(select(index, ...)) end
	return table.concat(parts, "|")
end

local function call(fn, ...)
	return packResult(pcall(fn, ...))
end

local function gmatchValues(subject, patternText, max)
	local out, count = {}, 0
	for value in string.gmatch(subject, patternText) do
		count = count + 1
		out[count] = escape(value)
		if count >= max then break end
	end
	return table.concat(out, "|")
end

local function replacement(...)
	local parts = {}
	for index = 1, select("#", ...) do parts[#parts + 1] = escape(select(index, ...)) end
	return "[" .. table.concat(parts, ",") .. "]"
end

local subjects = {
	"", "a", "ab", "abc", "aaa", "abcabc", "a\0b\0c", "\0", "\0\0",
	"a1b22c333", "  spaced  ", "\255x\255", "xxabcxx", "key=value k2=v2",
	"a.b*c", "banana",
}
local patterns = {
	"", "a", "abc", "a\0", "\0", "\255", "a*", "a+", "a-", "a?", "a*b", ".*", ".-",
	"%a+", "%d*", "%s", "%x+", "[a-c]+", "[^,]+", "[^a]*", "[%a%d]+", ".",
	"(%a+)", "(%a+)=(%w+)", "()a", "(a*)", "((a)b)", "(a+)%1", "(%d*)%1", "(()())", "(a-)b",
	"^a", "a$", "^", "$", "^(a*)", "a*$",
}
local inits = { false, -20, -3, -1, 0, 1, 2, 3, 6, 100, 2.5 }

-- A fixed pseudo-random tail keeps the corpus from being only hand-picked.
local seed = 123456789
local function nextRandom()
	seed = (seed * 1103515245 + 12345) % 2147483648
	return seed
end
local alphabet = { 97, 98, 99, 49, 50, 32, 0, 255, 46, 44 }
for subjectIndex = 1, 16 do
	local length = nextRandom() % 7
	local bytes = {}
	for byteIndex = 1, length do
		bytes[byteIndex] = refChar(alphabet[nextRandom() % #alphabet + 1])
	end
	subjects[#subjects + 1] = table.concat(bytes)
end

local compiled = {}
for patternIndex = 1, #patterns do
	local items, anchored, hasCaptures = refCompilePattern(refStringBytes(patterns[patternIndex]))
	compiled[patternIndex] = { items = items, anchored = anchored, hasCaptures = hasCaptures }
end

local mismatches, checks = 0, 0
local function compare(label, actual, expected)
	checks = checks + 1
	if actual ~= expected then
		mismatches = mismatches + 1
		if mismatches <= 10 then print("MISMATCH " .. label .. "\n  actual: " .. actual .. "\n  expect: " .. expected) end
	end
end

for subjectIndex = 1, #subjects do
	local subject = subjects[subjectIndex]
	for patternIndex = 1, #patterns do
		local patternText = patterns[patternIndex]
		local pattern = compiled[patternIndex]
		for initIndex = 1, #inits do
			local init = inits[initIndex] or nil
			local label = subjectIndex .. "/" .. patternIndex .. "/" .. initIndex
			compare("find " .. label, call(string.find, subject, patternText, init), call(refFind, subject, pattern, init))
			compare("match " .. label, call(string.match, subject, patternText, init), call(refMatch, subject, pattern, init))
		end
		-- The empty subject is skipped for gsub: its zero-capacity output buffer
		-- hangs in both engines, a pre-existing bug unrelated to the matcher.
		if #subject > 0 then
			compare("gsub " .. subjectIndex .. "/" .. patternIndex,
				call(string.gsub, subject, patternText, replacement, 3),
				call(refGsub, subject, pattern, replacement, 3))
		end
		compare("gmatch " .. subjectIndex .. "/" .. patternIndex,
			call(gmatchValues, subject, patternText, 12),
			call(refGmatchValues, subject, pattern, 12))
	end
end

print(mismatches, checks)
]==]

test.it("pointer matcher matches the byte-table reference", function()
	local result = out(program)
	local mismatches, checks = result:match("^(%d+)\t(%d+)$")
	if not mismatches then error("differential run failed:\n" .. result) end
	test.equal(mismatches, "0")
	test.equal(tonumber(checks) > 25000, true)
end)

-- ============================================================================
-- Pointers keep the non-string and empty-subject behavior of the byte table
-- ============================================================================

test.it("non-string subjects keep their old behavior", function()
	test.equal(out("print(pcall(string.find, 123, '2'))"),
		"false\tattempt to get length of a non-string/table value")
	test.equal(out("print(pcall(string.match, 123, '2'))"),
		"false\tattempt to get length of a non-string/table value")
	test.equal(out("print(pcall(string.find, {}, 'a'))"), "true\tnil")
	test.equal(out("print(pcall(string.match, {}, 'a'))"), "true\tnil")
	test.equal(out("print(pcall(string.find, setmetatable({1, 2}, {__len = function() return 2 end}), 'a'))"),
		"false\tstring.byte expects a string")
	test.equal(out("print(pcall(string.match, 'abc', 2))"),
		"false\tattempt to get length of a non-string/table value")
end)

test.it("the empty pattern still matches at every init", function()
	test.equal(out("print(string.find('abc', ''))"), "1\t0")
	test.equal(out("print(string.find('abc', '', 100))"), "100\t99")
	test.equal(out("print(string.find('abc', '', 2.5))"), "2.5\t1.5")
	test.equal(out("print(string.match('abc', '', 100))"), "")
end)
