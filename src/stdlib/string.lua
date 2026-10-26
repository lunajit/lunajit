local libc, bufferNew = ...
local byte, substring = string.byte, string.sub

-- One refined byte pointer for the byte-at-a-time rewrites below.
local BYTE_POINTER_TYPE = ffi.ptr(ffi.u8)

function string.len(text) return #text end

function string.rep(text, count, separator)
	count = math.floor(tonumber(count) or error("string.rep expects a number", 2))
	if count <= 0 then return "" end
	local separatorText = separator ~= nil and tostring(separator) or ""
	local textLength, separatorLength = #text, #separatorText
	local output = bufferNew(textLength * count + separatorLength * (count - 1))
	local address = output.address
	local textPointer = textLength > 0 and ffi.cast(BYTE_POINTER_TYPE, text) or nil
	local separatorPointer = separatorLength > 0 and ffi.cast(BYTE_POINTER_TYPE, separatorText) or nil
	for index = 1, count do
		if index > 1 and separatorPointer then
			libc.memcpy(address + output.length, separatorPointer, separatorLength)
			output.length += separatorLength
		end
		if textPointer then
			libc.memcpy(address + output.length, textPointer, textLength)
			output.length += textLength
		end
	end
	return output:tostring()
end

--- Writes the bytes of `text` through a pointer view of a buffer sized once,
--- so no per-byte string is allocated; the reverse walk reads backwards.
function string.reverse(text)
	local length = #text
	-- The per-byte version read through sub(), so a non-string with a length
	-- failed with its error; keep that text without gating string inputs.
	if length > 0 and type(text) ~= "string" then substring(text, 1, 1) end
	local output = bufferNew(length)
	if length > 0 then
		local source = ffi.cast(BYTE_POINTER_TYPE, text)
		local destination = ffi.cast(BYTE_POINTER_TYPE, output.pointer)
		for index = 0, length - 1 do
			destination[index] = source[length - 1 - index]
		end
		output.length = length
	end
	return output:tostring()
end

local function shiftCase(text, from, to, delta)
	local length = #text
	if length > 0 and type(text) ~= "string" then byte(text, 1, 1) end
	local output = bufferNew(length)
	if length > 0 then
		local source = ffi.cast(BYTE_POINTER_TYPE, text)
		local destination = ffi.cast(BYTE_POINTER_TYPE, output.pointer)
		for index = 0, length - 1 do
			local current = source[index]
			destination[index] = (current >= from and current <= to) ? current + delta : current
		end
		output.length = length
	end
	return output:tostring()
end

function string.upper(text) return shiftCase(text, 97, 122, -32) end
function string.lower(text) return shiftCase(text, 65, 90, 32) end
