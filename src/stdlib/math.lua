local libc = ...
math = {}
math.floor, math.ceil, math.sqrt = libc.floor, libc.ceil, libc.sqrt
math.sin, math.cos, math.tan = libc.sin, libc.cos, libc.tan
math.exp, math.log, math.atan = libc.exp, libc.log, libc.atan
local floor, ceil = math.floor, math.ceil
math.pi = 3.141592653589793
math.huge = 1 / 0
math.maxinteger = 9007199254740992
math.mininteger = -9007199254740992
local RAND_MAX = 2147483647   -- glibc and macOS agree
local SEED_MODULUS = 4294967296   -- srand takes an unsigned int
function math.abs(value) return value < 0 ? -value : value end
-- Truncated division, like C: the result keeps the dividend's sign and a zero divisor or an infinite dividend is NaN.
-- floor-based modulo is wrong here.
math.fmod = libc.fmod
function math.pow(base, exponent) return base ^ exponent end
function math.tointeger(value) return floor(value) == value ? floor(value) : nil end
function math.type(value) return type(value) ~= "number" ? nil : (floor(value) == value ? "integer" : "float") end
local function extremum(first, max, ...values)
	local result = first
	for i = 1, values.n do
		local value = values[i]
		if (max and value > result) or (not max and value < result) then result = value end
	end
	return result
end
function math.min(first, ...) return extremum(first, false, ...) end
function math.max(first, ...) return extremum(first, true, ...) end
function math.random(lower, upper)
	local unit = libc.rand() / (RAND_MAX + 1)
	if lower == nil then return unit end
	if upper == nil then return floor(unit * lower) + 1 end
	return floor(lower + unit * (upper - lower + 1))
end
function math.randomseed(...)
	local seed = ...
	if select('#', ...) == 0 then
		error("bad argument #1 to 'randomseed' (number expected, got no value)", 2)
	end
	-- luaL_checkint coerces a numeric string and rejects everything else.
	if type(seed) ~= "number" then
		local converted = tonumber(seed)
		if converted == nil then
			error("bad argument #1 to 'randomseed' (number expected, got " .. type(seed) .. ")", 2)
		end
		seed = converted
	end
	-- NaN is unordered, so it fails every comparison.  NaN and +/-inf are not representable as an unsigned int, so
	-- define their seed as 0.
	if not (seed < 0 or seed > 0 or seed == 0) then seed = 0 end
	if seed == math.huge or seed == -math.huge then seed = 0 end
	-- luaL_checkint casts toward zero and srand takes an unsigned int, so the seed is reduced modulo 2^32;
	-- srand(-1) is therefore srand(4294967295).
	local truncated = seed < 0 ? ceil(seed) : floor(seed)
	libc.srand(truncated % SEED_MODULUS)
end
