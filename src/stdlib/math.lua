local libc = ...

math = {}

math.floor, math.ceil, math.sqrt = libc.floor, libc.ceil, libc.sqrt
math.sin, math.cos, math.tan = libc.sin, libc.cos, libc.tan
math.exp, math.log, math.atan = libc.exp, libc.log, libc.atan

local floor = math.floor

math.pi = 3.141592653589793
math.huge = 1 / 0
math.maxinteger = 9007199254740992
math.mininteger = -9007199254740992

local RAND_MAX = 2147483647   -- glibc and macOS agree

function math.abs(value) return value < 0 ? -value : value end
function math.fmod(dividend, divisor) return dividend - floor(dividend / divisor) * divisor end
function math.pow(base, exponent) return base ^ exponent end
function math.tointeger(value) return floor(value) == value ? floor(value) : nil end
function math.type(value) return type(value) ~= "number" ? nil : (floor(value) == value ? "integer" : "float") end

function math.min(...values)
	local minimum = values[1]
	for i = 2, values.n do if values[i] < minimum then minimum = values[i] end end
	return minimum
end

function math.max(...values)
	local maximum = values[1]
	for i = 2, values.n do if values[i] > maximum then maximum = values[i] end end
	return maximum
end

function math.random(lower, upper)
	local unit = libc.rand() / (RAND_MAX + 1)
	if lower == nil then return unit end
	if upper == nil then return floor(unit * lower) + 1 end
	return floor(lower + unit * (upper - lower + 1))
end

function math.randomseed() end
