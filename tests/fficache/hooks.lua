-- A count hook runs at the same instructions, whatever the cached accesses do.
local ffi = require("ffi")
ffi.cdef[[ typedef struct { int x; double a[4]; } fficache_hook; int abs(int); ]]
local r, C, seen = ffi.new("fficache_hook"), ffi.C, {}
local function work(n)
	local s = 0
	for i = 1, n do
		r.x = i
		r.a[i % 4] = r.x * 2
		s = s + r.a[i % 4] + C.abs(-i)
	end
	return s
end
work(10)
for _, count in ipairs({ 1, 2, 3, 7, 100, 1000 }) do
	for _, mask in ipairs({ "", "l", "c", "r", "crl" }) do
		local n, sum = 0, 0
		debug.sethook(function(event, line)
			n = n + 1
			sum = (sum * 31 + #event + (line or debug.getinfo(2, "l").currentline)) % 1000003
		end, mask, count)
		local s = work(300)
		debug.sethook()
		print(count, mask, n, sum, s)
	end
end
