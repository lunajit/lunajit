-- bench — deterministic JSON encode plus a small decoder.
--
-- The encoder sorts object keys so a run written twice with the same data is
-- byte-identical.  Arrays are tables with keys 1..n only; empty tables encode
-- as [] (use json.null for an explicit null value).

local M = {}

M.null = setmetatable({}, { __jsontype = "null" })

function M.isnull(v)
	return type(v) == "table" and getmetatable(v) == getmetatable(M.null)
end

local function isArray(t)
	local n = 0
	for k in pairs(t) do
		if type(k) ~= "number" or k < 1 or k % 1 ~= 0 then return false end
		n = n + 1
	end
	for i = 1, n do
		if t[i] == nil then return false end
	end
	return true, n
end

local ESCAPES = {
	['"'] = '\\"',
	["\\"] = "\\\\",
	["\b"] = "\\b",
	["\f"] = "\\f",
	["\n"] = "\\n",
	["\r"] = "\\r",
	["\t"] = "\\t",
}

local function encodeString(s)
	return '"' .. s:gsub('[%z\1-\31\\"]', function(c)
		return ESCAPES[c] or string.format("\\u%04x", string.byte(c))
	end) .. '"'
end

local function encodeNumber(n)
	if n ~= n or n == math.huge or n == -math.huge then return "null" end
	if n % 1 == 0 and n >= -2 ^ 53 and n <= 2 ^ 53 then
		return string.format("%d", n)
	end
	local s = string.format("%.15g", n)
	-- %.15g may emit "1e+20"; both are valid JSON.
	return s
end

local function encodeValue(v, out, seen)
	local t = type(v)
	if v == nil or M.isnull(v) then
		out[#out + 1] = "null"
	elseif t == "boolean" then
		out[#out + 1] = v and "true" or "false"
	elseif t == "number" then
		out[#out + 1] = encodeNumber(v)
	elseif t == "string" then
		out[#out + 1] = encodeString(v)
	elseif t == "table" then
		if seen[v] then
			out[#out + 1] = "null"
			return
		end
		seen[v] = true
		local array, n = isArray(v)
		if array then
			out[#out + 1] = "["
			for i = 1, n do
				if i > 1 then out[#out + 1] = "," end
				encodeValue(v[i], out, seen)
			end
			out[#out + 1] = "]"
		else
			local keys = {}
			for k in pairs(v) do
				if type(k) == "string" then keys[#keys + 1] = k end
			end
			table.sort(keys)
			out[#out + 1] = "{"
			for i = 1, #keys do
				if i > 1 then out[#out + 1] = "," end
				out[#out + 1] = encodeString(keys[i])
				out[#out + 1] = ":"
				encodeValue(v[keys[i]], out, seen)
			end
			out[#out + 1] = "}"
		end
		seen[v] = nil
	else
		out[#out + 1] = "null"
	end
end

function M.encode(value)
	local out = {}
	encodeValue(value, out, {})
	return table.concat(out)
end

function M.writeFile(path, value)
	local f, err = io.open(path, "wb")
	if not f then return nil, err end
	local ok, werr = f:write(M.encode(value))
	f:close()
	if not ok then return nil, werr end
	return true
end

function M.readFile(path)
	local f = io.open(path, "rb")
	if not f then return nil end
	local s = f:read("*a")
	f:close()
	return s
end

-- ---------------------------------------------------------------- decoder

local function skip(s, i)
	while i <= #s do
		local c = s:sub(i, i)
		if c == " " or c == "\t" or c == "\n" or c == "\r" then
			i = i + 1
		else
			break
		end
	end
	return i
end

local decodeValue

local function decodeString(s, i)
	-- i points at the opening quote
	i = i + 1
	local buf = {}
	while i <= #s do
		local c = s:sub(i, i)
		if c == '"' then return table.concat(buf), i + 1 end
		if c == "\\" then
			local e = s:sub(i + 1, i + 1)
			local map = { b = "\b", f = "\f", n = "\n", r = "\r", t = "\t", ['"'] = '"', ["\\"] = "\\", ["/"] = "/" }
			if map[e] then
				buf[#buf + 1] = map[e]
				i = i + 2
			elseif e == "u" then
				local hex = s:sub(i + 2, i + 5)
				local code = tonumber(hex, 16) or 63
				if code < 128 then
					buf[#buf + 1] = string.char(code)
				elseif code < 2048 then
					buf[#buf + 1] = string.char(192 + math.floor(code / 64), 128 + code % 64)
				else
					buf[#buf + 1] = string.char(224 + math.floor(code / 4096),
						128 + math.floor(code / 64) % 64, 128 + code % 64)
				end
				i = i + 6
			else
				i = i + 2
			end
		else
			buf[#buf + 1] = c
			i = i + 1
		end
	end
	error("unterminated string")
end

local function decodeNumber(s, i)
	local j = i
	while j <= #s do
		local c = s:sub(j, j)
		if c:match("[%d%+%-%eE%.:]") then j = j + 1 else break end
	end
	local n = tonumber(s:sub(i, j - 1))
	if n == nil then error("bad number at " .. i) end
	return n, j
end

decodeValue = function(s, i)
	i = skip(s, i)
	local c = s:sub(i, i)
	if c == "" then error("unexpected end") end
	if c == "{" then
		local obj = {}
		i = skip(s, i + 1)
		if s:sub(i, i) == "}" then return obj, i + 1 end
		while true do
			local key
			i = skip(s, i)
			if s:sub(i, i) ~= '"' then error("expected key") end
			key, i = decodeString(s, i)
			i = skip(s, i)
			if s:sub(i, i) ~= ":" then error("expected colon") end
			local v
			v, i = decodeValue(s, i + 1)
			obj[key] = v
			i = skip(s, i)
			local d = s:sub(i, i)
			if d == "}" then return obj, i + 1 end
			if d ~= "," then error("expected , or }") end
			i = i + 1
		end
	elseif c == "[" then
		local arr = {}
		i = skip(s, i + 1)
		if s:sub(i, i) == "]" then return arr, i + 1 end
		while true do
			local v
			v, i = decodeValue(s, i)
			arr[#arr + 1] = v
			i = skip(s, i)
			local d = s:sub(i, i)
			if d == "]" then return arr, i + 1 end
			if d ~= "," then error("expected , or ]") end
			i = i + 1
		end
	elseif c == '"' then
		return decodeString(s, i)
	elseif s:sub(i, i + 3) == "true" then
		return true, i + 4
	elseif s:sub(i, i + 4) == "false" then
		return false, i + 5
	elseif s:sub(i, i + 3) == "null" then
		return M.null, i + 4
	else
		return decodeNumber(s, i)
	end
end

function M.decode(text)
	local v, i = decodeValue(text, 1)
	i = skip(text, i)
	if i <= #text then error("trailing data at " .. i) end
	return v
end

return M
