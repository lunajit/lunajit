local rawtostring = ...

function tostring(value)
	local mt = getmetatable(value)
	if mt then
		local metamethod = mt.__tostring
		if metamethod then return metamethod(value) end
	end
	return rawtostring(value)
end

-- io.stdout exists only once the io module has loaded; print looks it up at
-- call time.
function print(...values)
	for i = 1, values.n do
		if i > 1 then io.stdout:write("\t") end
		io.stdout:write(tostring(values[i]))
	end
	io.stdout:write("\n")
end

function assert(value, message)
	if not value then error(message ?? "assertion failed!") end
	return value
end

function select(index, ...values)
	if index == "#" then return values.n end
	if index < 0 then index = values.n + index + 1 end
	return unpack(values, index, values.n)
end

function ipairs(list)
	return function(list, index)
		index = index + 1
		local value = list[index]
		if value ~= nil then return index, value end
	end, list, 0
end

function pairs(object)
	local mt = getmetatable(object)
	if mt then
		local metamethod = mt.__pairs
		if metamethod then return metamethod(object) end
	end
	return next, object, nil
end

function xpcall(fn, handler, ...)
	local ok, err = pcall(fn, ...)
	if ok then return true, err end
	return false, handler(err)
end

-- Both names are deliberately lj's own: the jit bundle tells lj from the host
-- toolchain by testing whether `jit.version` is set (see src/jit/init.lua).
_VERSION = "lj"
lj = { version = "0.1.0" }
