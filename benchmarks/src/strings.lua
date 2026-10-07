-- String building: interning, concat, and table.concat.
-- Kept small: lj's string allocation is not optimized yet.
local parts = {}
for i = 1, 5000 do
    parts[i] = "item" .. i
end
local s = table.concat(parts, ",")
local n = 0
for w in string.gmatch(s, "[^,]+") do
    n = n + #w
end
print(n)
