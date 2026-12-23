B, N, G, M = 200, nil, nil, {}
M[1] = {__mul = function()
end}
print(pcall(function(p26)
return p26 *38
end, setmetatable({}, M[1])))
