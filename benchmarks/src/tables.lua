-- Table allocation and insertion: GC pressure plus hash growth.
for round = 1, 20 do
    local t = {}
    for i = 1, 100000 do
        t[i] = i * 2
    end
    local sum = 0
    for i = 1, #t do
        sum = sum + t[i]
    end
    if round == 20 then print(sum) end
end
