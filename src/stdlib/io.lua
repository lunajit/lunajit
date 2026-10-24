local libc = ...
local char, substring = string.char, string.sub

local IO_UNBUFFERED = 2   -- _IONBF on every supported libc

-- One shared growable read buffer, handed back to libc when it is collected.
local bufferSize = 4096
local readBuffer = ffi.gc(libc.malloc(bufferSize), libc.free)

--- Grows the shared read buffer to at least `size` bytes.
local function ensureBuffer(size)
	if size > bufferSize then
		ffi.gc(readBuffer, nil)
		readBuffer = ffi.gc(libc.realloc(readBuffer, size), libc.free)
		bufferSize = size
	end
end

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

--- Reads the whole stream, in bufferSize-sized chunks.
local function readAll(stream)
	local parts = {}
	while true do
		local read = libc.fread(readBuffer, 1, bufferSize, stream)
		if read == 0 then break end
		parts[#parts + 1] = ffi.string(readBuffer, read)
		if read < bufferSize then break end
	end
	return table.concat(parts)
end

--- Reads one line, keeping the newline when `keep` is set.
local function readLine(stream, keep)
	local chars = {}
	local readAny = false
	while true do
		local current = libc.fgetc(stream)
		if current == -1 then break end
		readAny = true
		if current == 10 then
			if keep then chars[#chars + 1] = "\n" end
			break
		end
		chars[#chars + 1] = char(current)
	end
	if not readAny and #chars == 0 then return nil end
	return table.concat(chars)
end

--- Reads one format: "a", "l", "L", "n" (each also accepted as "*a" and so on)
--- or a byte count.
local function readOne(stream, format)
	if type(format) == "number" then
		if format <= 0 then return "" end
		ensureBuffer(format)
		local read = libc.fread(readBuffer, 1, format, stream)
		return read > 0 and ffi.string(readBuffer, read) or nil
	end

	local spec = substring(format, 1, 1) == "*" ? substring(format, 2, 2) : substring(format, 1, 1)
	if spec == "a" then return readAll(stream) end
	if spec == "l" then return readLine(stream, false) end
	if spec == "L" then return readLine(stream, true) end
	if spec == "n" then
		-- A numeral is consumed one byte at a time, then the byte that ended it
		-- is put back.
		local text = ""
		while true do
			local current = libc.fgetc(stream)
			if current == -1 then break end
			local character = char(current)
			if string.match(character, "%s") and text == "" then continue end
			if string.match(character, "[%d%.%+%-eExXaAbBcCdDfF]") then
				text ..= character
			else
				libc.fseek(stream, -1, WHENCE.cur)
				break
			end
		end
		return tonumber(text)
	end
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
	return libc.ftell(stream)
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

io = { stdin = standardStream(0, "r"), stdout = standardStream(1, "w"), stderr = standardStream(2, "w") }

local defaultIn, defaultOut = io.stdin, io.stdout

function io.open(path, mode)
	local stream = libc.fopen(path, mode ?? "r")
	if not stream then return nil, "cannot open " .. path end
	return wrap(stream)
end

function io.type(value)
	if type(value) ~= "table" or getmetatable(value) ~= File then return nil end
	return value.stream and "file" or "closed file"
end

--- Switches a default stream, opening `file` when it names a path.
local function selectDefault(current, file, mode)
	if file == nil then return current end
	if type(file) == "string" then return assert(io.open(file, mode)) end
	return file
end

function io.input(file)
	defaultIn = selectDefault(defaultIn, file, "r")
	return defaultIn
end

function io.output(file)
	defaultOut = selectDefault(defaultOut, file, "w")
	return defaultOut
end

function io.read(...) return defaultIn:read(...) end
function io.write(...) return defaultOut:write(...) end
function io.close(file) return (file ?? defaultOut):close() end
function io.flush() return defaultOut:flush() end

function io.lines(path, ...values)
	if path == nil then return defaultIn:lines() end
	local file = assert(io.open(path, "r"))
	local format = values.n > 0 ? values[1] : "l"
	return function()
		local value = readOne(checkOpen(file), format)
		if value == nil then file:close() end
		return value
	end
end

--- Not part of Lua's io, but used by require().
function io.readfile(path)
	local file = io.open(path, "rb")
	if not file then return nil end
	local body = file:read("a")
	file:close()
	return body
end

function io.writefile(path, body)
	local file = io.open(path, "wb")
	if not file then return false end
	file:write(body)
	file:close()
	return true
end
