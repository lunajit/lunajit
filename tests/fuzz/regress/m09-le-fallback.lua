B, N, G, M = 1000, nil, nil, {}
M[1] = {}
M[1].__lt = function() end function f1() a3, a4, a5 = nil, nil,setmetatable({}, M[1]) <= setmetatable({}, M[1])
print( a5)
end co13 = coroutine.create(function() f1()
end)coroutine.resume(co13)
