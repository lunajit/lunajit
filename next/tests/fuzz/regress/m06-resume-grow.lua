function A(n) t = {}
for i = 1, n do t[i] = x == nil end
return t
end(function() do co23 = coroutine.create(function()
return unpack(A(150))
end)
print(coroutine.resume(co23))
end
end)()
