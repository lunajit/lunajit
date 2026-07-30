-- Closures and upvalues: allocation plus shared upvalue access.
local function counter()
    local n = 0
    return function()
        n = n + 1
        return n
    end
end
local sum = 0
for i = 1, 100000 do
    local c = counter()
    sum = sum + c() + c() + c()
end
print(sum)
