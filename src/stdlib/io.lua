local libc, stream = ...
local File = stream.File
local wrap, checkOpen, readOne, standardStream =
	stream.wrap, stream.checkOpen, stream.readOne, stream.standardStream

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
