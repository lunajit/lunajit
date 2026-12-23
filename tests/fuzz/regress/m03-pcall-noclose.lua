B, N, G = 1000, nil, {}pcall(function( p3)
G[1] = function() return p3 end error()
end)
print(pcall(G[1]))
