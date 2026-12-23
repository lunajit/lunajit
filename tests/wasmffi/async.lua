-- Callbacks from the event loop run after main() has returned.
-- The argument selects the thread which did the last C call.
local ffi = require("ffi")
ffi.cdef[[
void t_later(void (*cb)(void *), void *ud);
int t_call(int (*cb)(int), int n);
]]
local C = ffi.C
local kind = ...
local cb, co, step = nil, nil, 0

local function level2() error("not caught") end
local function level1() level2() return 1 end

local function check(...)
  local a, b, c = 10, 20, 30  -- Must not overwrite the stack of another thread.
  assert(C.t_call(function(n) return n * 2 end, 21) == 43)
  print(step, pcall(C.t_call, function() error("caught", 0) end, 1))
  print(step, pcall(coroutine.yield))
  assert(getfenv(0) == _G and a + b + c == 60)
end

cb = ffi.cast("void (*)(void *)", function()
  step = step + 1
  collectgarbage() collectgarbage()
  print(step, coroutine.running() and "other thread" or "main thread")
  check()
  if step == 1 then
    if kind == "yielded" then
      print(step, coroutine.status(co))
      print(step, coroutine.resume(co, "resumed"))
    end
    C.t_later(cb, nil)
  elseif step == 2 then  -- This is the thread for callbacks itself.
    coroutine.wrap(function() C.t_later(cb, nil) end)()
  else
    C.t_call(level1, 0)
  end
end)

print("--- " .. kind)
if kind == "main" then
  C.t_later(cb, nil)
elseif kind == "yielded" then
  co = coroutine.create(function(...)
    local a, b = 1, 2
    C.t_later(cb, nil)
    local c = coroutine.yield()
    return a, b, c, ...
  end)
  assert(coroutine.resume(co, "arg"))
elseif kind == "dead" then
  co = coroutine.create(function() C.t_later(cb, nil) end)
  assert(coroutine.resume(co))
elseif kind == "error" then
  co = coroutine.create(function() C.t_later(cb, nil) error("dead", 0) end)
  print(coroutine.resume(co))
elseif kind == "freed" then
  coroutine.wrap(function() C.t_later(cb, nil) end)()
  collectgarbage() collectgarbage()
end
