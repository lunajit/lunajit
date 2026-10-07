-- type() call overhead: the JIT should compile it to a bit test that picks
-- one of seven interned string constants.
local vals = { 1, "s", nil, true, 2.5, {}, false }
local n = 0
for i = 1, 2000000 do
	local v = vals[i % 7 + 1]
	if type(v) == "number" then n = n + 1
	elseif type(v) == "string" then n = n + 2
	elseif type(v) == "table" then n = n + 3
	elseif type(v) == "boolean" then n = n + 4
	else n = n + 5 end
end
print(n)
