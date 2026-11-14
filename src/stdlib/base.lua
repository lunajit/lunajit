local rawtostring, raw = ...
local pcall, error, unpack = pcall, error, unpack

-- The C primitive dispatches __tostring itself, through call()'s depth guard
-- (P0-9).  Keeping the wrapper here would run the metamethod directly from Lua
-- and miss the guard.
tostring = rawtostring

-- io.stdout exists only once the io module has loaded; print looks it up at
-- call time.
function print(...values)
	for i = 1, values.n do
		if i > 1 then io.stdout:write("\t") end
		io.stdout:write(tostring(values[i]))
	end
	io.stdout:write("\n")
end

function assert(value, ...)
	if not value then
		local message = ...
		if message == nil then error("assertion failed!") end
		error(message)
	end
	return value, ...
end

-- select moved to C (vm/lib.c): the Lua version packed a table per call.
-- The shared, upvalue-free ipairs iterator.  ITERI recognizes it by identity,
-- so it must be this one function for every ipairs loop and must not capture
-- anything.  `raw.setIntrinsic` hands it to the VM.
local function ipairsAux(list, index)
	index = index + 1
	local value = list[index]
	if value ~= nil then return index, value end
end
raw.setIntrinsic("ipairsAux", ipairsAux)

function ipairs(list)
	return ipairsAux, list, 0
end

function pairs(object)
	local mt = getmetatable(object)
	if mt then
		local metamethod = mt.__pairs
		if metamethod then return metamethod(object) end
	end
	return next, object, nil
end

-- Packing a protected call's whole result list needs its count even when the
-- values contain nils; a named vararg is exactly that table plus `.n`.
local function pack(...values) return values end

function xpcall(fn, handler, ...)
	local results = pack(pcall(fn, ...))
	if results[1] then
		-- All of the function's results, plus the status.
		return true, unpack(results, 2, results.n)
	end
	-- Exactly one value from the handler.
	local handled = handler(results[2])
	return false, handled
end

-- The version marker's name is deliberately lj's own.
_VERSION = "lj"
lj = { version = "0.1.0" }
