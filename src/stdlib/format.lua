local floor = math.floor
local byte, char, substring = string.byte, string.char, string.sub
local rep = string.rep

-- Single-character digit renderings, so building a hex number does not allocate
-- a one-character substring per digit.
local hexLowerCase = { "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "a", "b", "c", "d", "e", "f" }
local hexUpperCase = { "0", "1", "2", "3", "4", "5", "6", "7", "8", "9", "A", "B", "C", "D", "E", "F" }

-- Padding runs are short in practice; one shared run per fill character keeps
-- the common case a single substring instead of a string.rep call.
local PAD_CACHE = 256
local spaceRun = rep(" ", PAD_CACHE)
local zeroRun = rep("0", PAD_CACHE)

local function pad(text, width, leftAligned, zeroPadded)
	local fillCount = width - #text
	if fillCount <= 0 then return text end
	local run, single
	if leftAligned or not zeroPadded then
		run, single = spaceRun, " "
	else
		run, single = zeroRun, "0"
	end
	local fill
	if fillCount <= PAD_CACHE then
		fill = substring(run, 1, fillCount)
	else
		fill = rep(single, fillCount)
	end
	if leftAligned then return text .. fill end
	return fill .. text
end

local function toHex(value, upper)
	if value == 0 then return "0" end
	local digits = upper and hexUpperCase or hexLowerCase
	value = floor(value)
	-- Fill a small buffer least-significant digit first, then emit it backwards.
	-- That avoids prepending onto a growing string for every digit.
	local chars, count = {}, 0
	while value > 0 do
		local digit = value % 16
		count += 1
		chars[count] = digits[digit + 1]
		value = floor(value / 16)
	end
	local out = ""
	for index = count, 1, -1 do out ..= chars[index] end
	return out
end

function string.format(format, ...values)
	local out, index, argIndex = "", 1, 1
	while index <= #format do
		if byte(format, index) ~= 37 then
			-- Copy the whole literal run up to the next '%' in one piece.
			local start = index
			index += 1
			while index <= #format and byte(format, index) ~= 37 do index += 1 end
			out ..= substring(format, start, index - 1)
			continue
		end

		index += 1
		if byte(format, index) == 37 then
			out ..= "%"
			index += 1
			continue
		end

		local leftAligned, zeroPadded = false, false
		while byte(format, index) == 45 or byte(format, index) == 48 do
			if byte(format, index) == 45 then leftAligned = true else zeroPadded = true end
			index += 1
		end
		local width = 0
		while byte(format, index) and byte(format, index) >= 48 and byte(format, index) <= 57 do
			width = width * 10 + (byte(format, index) - 48)
			index += 1
		end
		local precision = -1
		if byte(format, index) == 46 then
			index += 1
			precision = 0
			while byte(format, index) and byte(format, index) >= 48 and byte(format, index) <= 57 do
				precision = precision * 10 + (byte(format, index) - 48)
				index += 1
			end
		end

		local spec = substring(format, index, index)
		index += 1
		local value = values[argIndex]
		argIndex += 1

		local text
		if spec == "s" then
			text = tostring(value)
			if precision >= 0 then text = substring(text, 1, precision) end
		elseif spec == "d" or spec == "i" then
			text = tostring(floor(value))
		elseif spec == "c" then
			text = char(value)
		elseif spec == "x" or spec == "X" then
			text = toHex(value, spec == "X")
		elseif spec == "q" then
			text = '"' .. string.gsub(string.gsub(tostring(value), '\\', '\\\\'), '"', '\\"') .. '"'
		elseif spec == "f" or spec == "g" or spec == "e" then
			text = tostring(value)
			if precision >= 0 and spec == "f" then
				local scale = 10 ^ precision
				local rounded = floor(value * scale + 0.5) / scale
				text = tostring(rounded)
				local dot = string.find(text, ".", 1, true)
				if precision > 0 then
					if not dot then text ..= "." dot = #text end
					while #text - dot < precision do text ..= "0" end
				end
			end
		else
			error("invalid format option '" .. spec .. "'")
		end
		out ..= pad(text, width, leftAligned, zeroPadded)
	end
	return out
end
