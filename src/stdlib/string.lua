local libc, bufferNew = ...
local byte, substring = string.byte, string.sub

--- Upper bounds on what one string.rep may build.  The VM's string lengths are
--- 32-bit, but a multi-gigabyte allocation is a denial of service, and the
--- implementation copies once per repetition, so an unbounded count is a CPU
--- denial of service even when the text is one byte.  Reject before allocating
--- or looping.
local MAX_REP_COUNT = 0x1000000
local MAX_REP_BYTES = 0x7FFFFFFF

-- One refined byte pointer for the byte-at-a-time rewrites below.
local BYTE_POINTER_TYPE = ffi.ptr(ffi.u8)

function string.len(text) return #text end

function string.rep(text, count, separator)
	count = tonumber(count) or error("string.rep expects a number", 2)
	-- NaN and infinities have no integer repetition count; converting them
	-- with floor/to-int later would be undefined (or wrap to a huge count).
	if count ~= count or count == math.huge or count == -math.huge then
		error("string.rep: invalid count", 2)
	end
	count = math.floor(count)
	if count <= 0 then return "" end
	local separatorText = separator ~= nil and tostring(separator) or ""
	local textLength, separatorLength = #text, #separatorText
	-- rep("", n) is empty for every n, including counts too large to loop over;
	-- only a separator can contribute bytes.
	if textLength == 0 and separatorLength == 0 then return "" end
	if count > MAX_REP_COUNT then error("string.rep: too many repetitions", 2) end
	-- Computed in doubles: an oversized product can never wrap into a small
	-- allocation request.
	local total = textLength * count + separatorLength * (count - 1)
	if total > MAX_REP_BYTES then error("string.rep: result too large", 2) end
	local output = bufferNew(total)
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

-- The native string.sub casts its (double) indices to int; NaN, infinities
-- and magnitudes past INT32 make that conversion undefined (NaN start returned
-- "" on this VM).  LuaJIT and PUC disagree on the exact non-finite cases, so
-- lj pins the safe subset: a NaN start means the whole string (1), a start
-- past the end (infinite or overflowing) clamps past the end, a NaN end is the
-- empty result boundary, and an infinite or overflowing end clamps to the
-- string's length.  Finite indices that fit int32 take the native path
-- unchanged; the checks stay inline because the pattern matcher and the lexer
-- call string.sub per token.
local nativeSub = substring
local INT32_MAX = 2147483647
local INT32_MIN = -2147483648

function string.sub(text, first, last)
	if type(first) == "number" then
		if first ~= first then first = 1
		elseif first > INT32_MAX then first = #text + 1
		elseif first < INT32_MIN then first = 1 end
	end
	if type(last) == "number" then
		if last ~= last then last = 0
		elseif last > INT32_MAX then last = #text
		elseif last < INT32_MIN then last = 0 end
	end
	return nativeSub(text, first, last)
end
