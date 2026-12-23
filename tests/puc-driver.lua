-- Minimal prelude from lua5.1-tests/all.lua, run before each test file.
local target = arg[1]

math.randomseed(0)
collectgarbage("setstepmul", 180)
collectgarbage("setpause", 190)

function Message (m)
  print(m)
end

assert(os.setlocale("C"))

dofile = function (n)
  local f = assert(loadfile(n))
  local b = string.dump(f)
  f = assert(loadstring(b))
  return f()
end

if target == "big.lua" then
  local f = assert(loadfile(target))
  local co = coroutine.wrap(f)
  co()
  co()
elseif target == "gc.lua" then
  local f = assert(loadfile(target))
  f()
else
  dofile(target)
end
