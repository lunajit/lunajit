local floor = math.floor
local byte, char, substring = string.byte, string.char, string.sub

local function pad(text, width, leftAligned, zeroPadded)
	while #text < width do
		text = leftAligned ? text .. " " : (zeroPadded ? "0" .. text : " " .. text)
	end
	return text
end

local function toHex(value, upper)
	if value == 0 then return "0" end
	local digits = upper ? "0123456789ABCDEF" : "0123456789abcdef"
	local out = ""
	value = floor(value)
	while value > 0 do
		local digit = value % 16
		out = substring(digits, digit + 1, digit + 1) .. out
		value = floor(value / 16)
	end
	return out
end

function string.format(format, ...values)
	local out, index, argIndex = "", 1, 1
	while index <= #format do
		local current = byte(format, index)
		if current ~= 37 then
			out ..= substring(format, index, index)
			index += 1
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
