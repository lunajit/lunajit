-- Tight arithmetic loop: numeric for, math ops.
local sum = 0
for i = 1, 10000000 do
    sum = sum + (i * 3) % 7
end
print(sum)
