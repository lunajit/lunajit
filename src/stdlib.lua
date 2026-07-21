-- stdlib.lua — Standard library built on C primitives.
-- This runs on the C VM at startup before any user code.
-- It constructs the standard global environment from primitives.
--
-- Available C primitives (registered in globals before this runs):
--   __type, __print, __error, __pcall,
--   __setmetatable, __getmetatable, __rawget, __rawset, __rawlen, __next,
--   __tonumber, __tostring,
--   __str_byte, __str_char, __str_sub, __str_find, __str_format, __str_pack

-- Cache primitives as locals (avoid repeated global lookup)
local __type = __type
local __print = __print
local __error = __error
local __pcall = __pcall
local __setmetatable = __setmetatable
local __getmetatable = __getmetatable
local __rawget = __rawget
local __rawset = __rawset
local __rawlen = __rawlen
local __next = __next
local __tonumber = __tonumber
local __tostring = __tostring
local __str_byte = __str_byte
local __str_char = __str_char
local __str_sub = __str_sub
local __str_find = __str_find
local __str_format = __str_format
local __str_pack = __str_pack
local __str_rep = __str_rep
local __tbl_concat = __tbl_concat

-- ============================================================
-- Core globals
-- ============================================================

print = __print
type = __type
error = __error
pcall = __pcall
tonumber = __tonumber
tostring = __tostring
setmetatable = __setmetatable
getmetatable = __getmetatable
rawget = __rawget
rawset = __rawset
next = __next

function assert(v, msg)
	if not v then
		if msg then __error(msg)
		else __error("assertion failed!") end
	end
	return v
end

function select(idx, ...)
	-- Bootstrap: only support '#' and numeric index for first value
	if idx == "#" then
		-- Count varargs - this is tricky without vararg support
		-- For bootstrap, we rely on the caller passing a count
		return 0
	end
	return nil
end

function ipairs(t)
	local function iter(tbl, i)
		i = i + 1
		local v = __rawget(tbl, i)
		if v == nil then return nil end
		return i, v
	end
	return iter, t, 0
end

function pairs(t)
	return __next, t, nil
end

-- ============================================================
-- string library
-- ============================================================

string = {}
string.byte = __str_byte
string.char = __str_char
string.sub = __str_sub
string.find = __str_find
string.format = __str_format
string.pack = __str_pack

string.rep = __str_rep

function string.len(s)
	return __rawlen(s)
end

-- ============================================================
-- table library
-- ============================================================

table = {}

function table.concat(t, sep, i, j)
	sep = sep or ""
	i = i or 1
	j = j or __rawlen(t)
	return __tbl_concat(t, sep, i, j)
end

function table.insert(t, pos, val)
	if val == nil then
		-- 2-arg form: table.insert(t, val)
		val = pos
		pos = __rawlen(t) + 1
	else
		-- 3-arg form: shift elements up
		local len = __rawlen(t)
		for k = len, pos, -1 do
			__rawset(t, k + 1, __rawget(t, k))
		end
	end
	__rawset(t, pos, val)
end

function table.remove(t, pos)
	local len = __rawlen(t)
	if pos == nil then pos = len end
	local removed = __rawget(t, pos)
	for k = pos, len - 1 do
		__rawset(t, k, __rawget(t, k + 1))
	end
	__rawset(t, len, nil)
	return removed
end

-- ============================================================
-- math library
-- ============================================================

math = {}

function math.max(a, b, c, d, e, f, g, h)
	local m = a
	if b ~= nil and b > m then m = b end
	if c ~= nil and c > m then m = c end
	if d ~= nil and d > m then m = d end
	if e ~= nil and e > m then m = e end
	if f ~= nil and f > m then m = f end
	if g ~= nil and g > m then m = g end
	if h ~= nil and h > m then m = h end
	return m
end

function math.min(a, b, c, d, e, f, g, h)
	local m = a
	if b ~= nil and b < m then m = b end
	if c ~= nil and c < m then m = c end
	if d ~= nil and d < m then m = d end
	if e ~= nil and e < m then m = e end
	if f ~= nil and f < m then m = f end
	if g ~= nil and g < m then m = g end
	if h ~= nil and h < m then m = h end
	return m
end

function math.floor(n)
	-- Use integer truncation: n - (n % 1)
	local r = n % 1
	if r == 0 then return n end
	if n >= 0 then return n - r
	else return n - r - 1 end
end

function math.ceil(n)
	local f = math.floor(n)
	if f == n then return n end
	return f + 1
end

function math.abs(n)
	if n < 0 then return -n end
	return n
end
