local libc = ...
local byte, substring = string.byte, string.sub

local IO_UNBUFFERED = 2   -- _IONBF on every supported libc

--- Largest byte count one read(n) accepts.  The count becomes a size_t and
--- sizes the shared buffer before fread; NaN/negative/infinite values do not
--- survive that conversion, and a multi-gigabyte request from untrusted input
--- is a denial of service.  64 MiB covers whole-file reads of ordinary inputs
--- while keeping the allocation bounded.
local MAX_READ_BYTES = 0x4000000

-- One shared growable read buffer, handed back to libc when it is collected.
local bufferSize = 4096
local readBuffer = ffi.gc(libc.malloc(bufferSize), libc.free)

--- Grows the shared read buffer to at least `size` bytes.
local function ensureBuffer(size)
	if size > bufferSize then
		-- Disarm first: realloc may free the old block, and the old gc handler
		-- must not free it again.  On failure the old block is still live, so
		-- rearm it before raising and leave the shared state usable.
		ffi.gc(readBuffer, nil)
		local grown = libc.realloc(readBuffer, size)
		if grown == nil then
			ffi.gc(readBuffer, libc.free)
			error("io.read: out of memory", 3)
		end
		readBuffer = ffi.gc(grown, libc.free)
		bufferSize = size
	end
end

-- getline(3) allocates a line buffer and writes its address and capacity
-- through these two slots.  The buffer is freed once the line is copied out,
-- and the slots are reset so the next call starts from NULL.
local lineSlot = ffi.gc(libc.malloc(16), libc.free)
ffi.fill(lineSlot, 16, 0)
local lineBuffer = ffi.cast(ffi.ptr(ffi.ptr), lineSlot)
local lineCapacity = ffi.cast(ffi.ptr(ffi.u64), lineSlot + 8)

local WHENCE = { set = 0, cur = 1, ['end'] = 2 }

local File = {}
File.__index = File
File.__name = "FILE*"

function File.__tostring(file)
	return file.stream and ("file (" .. tostring(file.stream) .. ")") or "file (closed)"
end

local function wrap(stream)
	return setmetatable({ stream = stream }, File)
end

local function checkOpen(file)
	if not file.stream then error("attempt to use a closed file") end
	return file.stream
end

--- Reads the whole stream into one growable buffer, so the result is copied
--- once at the end instead of once per chunk plus table.concat's second pass.
local function readAll(stream)
	local capacity = bufferSize
	local out = libc.malloc(capacity)
	if out == nil then error("io.read: out of memory", 3) end
	local length = 0
	while true do
		if length + bufferSize > capacity then
			capacity = capacity * 2
			local grown = libc.realloc(out, capacity)
			if grown == nil then
				libc.free(out)
				error("io.read: out of memory", 3)
			end
			out = grown
		end
		local read = tonumber(libc.fread(out + length, 1, bufferSize, stream))
		length = length + read
		if read < bufferSize then break end
	end
	local result = ffi.string(out, length)
	libc.free(out)
	return result
end

--- Reads one line through getline(3), which returns as soon as it sees the
--- newline.  A chunked fread here would instead block until the buffer is full
--- or the stream ends, so an interactive line would not arrive until EOF.
--- `keep` decides whether the newline is part of the result.
local function readLine(stream, keep)
	local length = tonumber(libc.getline(lineBuffer, lineCapacity, stream))
	local text = length >= 0 and ffi.string(lineBuffer[0], length) or nil
	-- getline may have allocated a buffer even when it hit EOF; free it either
	-- way and let the next call start from NULL.
	libc.free(lineBuffer[0])
	lineBuffer[0] = nil
	lineCapacity[0] = 0
	if not text then return nil end
	if keep or byte(text, length) ~= 10 then return text end
	return substring(text, 1, length - 1)
end

--- The byte classes read("n") accepts.  These are the same classes the old
--- string.match("%s") / string.match("[%d%.%+%-eExXaAbBcCdDfF]") tests named,
--- without running the pattern engine once per byte.
local function isSpaceByte(value)
	return value == 32 or (value >= 9 and value <= 13)
end

local function isNumberByte(value)
	return (value >= 48 and value <= 57) or value == 43 or value == 45 or value == 46
		or (value >= 65 and value <= 70) or (value >= 97 and value <= 102)
		or value == 88 or value == 120
end

--- Reads one numeral, collecting its bytes in the shared buffer and converting
--- them once.  The byte that ended the numeral is pushed back with ungetc, so
--- it stays available to the next read; ungetc also works on pipes, where the
--- old fseek(-1) failed.
local function readNumber(stream)
	local count = 0
	local pointer = ffi.cast(ffi.ptr(ffi.u8), readBuffer)
	while true do
		local current = libc.fgetc(stream)
		if current == -1 then break end
		if count == 0 and isSpaceByte(current) then continue end
		if not isNumberByte(current) then
			libc.ungetc(current, stream)
			break
		end
		if count == bufferSize then
			ensureBuffer(bufferSize * 2)
			pointer = ffi.cast(ffi.ptr(ffi.u8), readBuffer)
		end
		pointer[count] = current
		count = count + 1
	end
	if count == 0 then return nil end
	return tonumber(ffi.string(readBuffer, count))
end

--- Reads one format: "a", "l", "L", "n" (each also accepted as "*a" and so on)
--- or a byte count.
local function readOne(stream, format)
	if type(format) == "number" then
		-- The C path takes the count as a size_t.  NaN, infinities and
		-- negative values do not survive that conversion, and an unbounded
		-- count would size the shared buffer (and the fread) from user input.
		-- Normalise finite integers and reject the rest before allocating.
		if format ~= format or format == math.huge or format == -math.huge then
			error("invalid read count", 2)
		end
		local count = math.floor(format)
		if count < 0 then error("invalid read count", 2) end
		if count > MAX_READ_BYTES then error("read count too large", 2) end
		if count == 0 then return "" end
		ensureBuffer(count)
		local read = tonumber(libc.fread(readBuffer, 1, count, stream))
		return read > 0 and ffi.string(readBuffer, read) or nil
	end

	local spec = substring(format, 1, 1) == "*" ? substring(format, 2, 2) : substring(format, 1, 1)
	if spec == "a" then return readAll(stream) end
	if spec == "l" then return readLine(stream, false) end
	if spec == "L" then return readLine(stream, true) end
	if spec == "n" then return readNumber(stream) end
	error("invalid format '" .. tostring(format) .. "'")
end

--- An iterator over `stream` that reads `format` per call.
local function readIterator(stream, format)
	return function() return readOne(stream, format) end
end

function File:read(...values)
	local stream = checkOpen(self)
	if values.n == 0 then return readLine(stream, false) end
	local results = {}
	for i = 1, values.n do results[i] = readOne(stream, values[i]) end
	return unpack(results, 1, values.n)
end

function File:write(...values)
	local stream = checkOpen(self)
	for i = 1, values.n do
		local value = values[i]
		if type(value) ~= "string" and type(value) ~= "number" then
			error("bad argument to 'write' (string expected)")
		end
		local text = tostring(value)
		libc.fwrite(text, 1, #text, stream)
	end
	return self
end

function File:lines(...values)
	local stream = checkOpen(self)
	return readIterator(stream, values.n > 0 ? values[1] : "l")
end

function File:seek(whence, offset)
	local stream = checkOpen(self)
	local origin = WHENCE[whence ?? "cur"]
	if not origin then return nil, "invalid whence" end
	if libc.fseek(stream, offset ?? 0, origin) ~= 0 then return nil, "seek failed" end
	return tonumber(libc.ftell(stream))
end

function File:flush()
	libc.fflush(checkOpen(self))
	return self
end

function File:close()
	if self.stream then
		libc.fclose(self.stream)
		self.stream = nil
	end
	return true
end

function File:setvbuf() return true end

local function standardStream(descriptor, mode)
	local stream = libc.fdopen(descriptor, mode)
	libc.setvbuf(stream, nil, IO_UNBUFFERED, 0)
	return wrap(stream)
end

return {
	File = File,
	wrap = wrap,
	checkOpen = checkOpen,
	readOne = readOne,
	standardStream = standardStream,
}
