-- Callbacks from the event loop while a C function is suspended.
local ffi = require("ffi")
ffi.cdef[[
int t_sleep(int ms);
int t_sleepcall(int ms, int (*cb)(int));
int t_call(int (*cb)(int), int n);
void t_later(void (*cb)(int), int n, int ms);
]]
local C = ffi.C
local kind = ...
local running = coroutine.running

-- Number of nested C calls until the limit is reached.
local function depth()
  local n = 0
  local function f() n = n + 1; table.sort({2, 1}, f) end
  pcall(f)
  return n
end

local co, n, inner

local function gc() for i = 1, 3 do collectgarbage() end end

local cb = ffi.cast("void (*)(int)", function(k)
  local a, b, c = 10, 20, 30  -- Must not overwrite the suspended stack.
  assert(running() and running() ~= co)
  gc()
  n = n + k
  assert(C.t_call(function(x) return x * 2 end, 21) == 43)
  local ok, err = pcall(C.t_call, function() error("caught", 0) end, 1)
  assert(not ok and err == "caught")
  ok, err = pcall(coroutine.yield)
  assert(not ok and err:find("C-call boundary"))
  assert(coroutine.resume(co) == false)  -- Still running.
  assert(coroutine.wrap(function(x) return coroutine.yield(x) end)(7) == 7)
  if inner then inner() end
  gc()
  assert(a + b + c == 60)
end)

-- Suspend in a coroutine, below a pcall and a few C frames.
local function start(f)
  co = coroutine.create(function(...)
    local a, b, c = 1, 2, 3
    local r = {pcall(f, ...)}
    assert(running() == co and a + b + c == 6)
    return unpack(r)
  end)
  local r = {coroutine.resume(co, "arg")}
  assert(running() == nil)
  print(unpack(r))
end

print("--- " .. kind)
if kind == "callback" then
  local d = depth()
  for i = 1, 20 do
    n = 0
    start(function(arg)
      local d1 = depth()
      C.t_later(cb, 1, 0) C.t_later(cb, 2, 0)
      assert(C.t_sleep(5) == 5 and n == 3)
      assert(depth() == d1)
      -- The C function calls back on the thread which called it.
      C.t_later(cb, 4, 0)
      assert(C.t_sleepcall(5, function(ms)
	assert(running() == co and n == 7)
	return ms
      end) == 6)
      C.t_later(cb, 8, 0)
      C.t_sleepcall(5, function() error("error " .. n, 0) end)
    end)
    assert(depth() == d)
  end
  -- Below a callback which was called by the suspended function.
  n = 0
  start(function()
    return C.t_call(function(ms) C.t_later(cb, 5, 0) return C.t_sleep(ms) end, 5), n
  end)
elseif kind == "nested" then
  n = 0
  inner = function()
    if n == 1 then
      local t = running()
      C.t_later(cb, 10, 0)
      assert(C.t_sleep(5) == 5)
      assert(running() == t and n == 11)
    end
  end
  start(function(arg)
    C.t_later(cb, 1, 0)
    assert(C.t_sleep(50) == 50)
    return arg, n
  end)
else
  n = 0
  local function level2() error("not caught") end
  inner = function() level2() return 1 end
  start(function()
    C.t_later(cb, 1, 0)
    C.t_sleep(20)
    print("FAILED: continued")
  end)
end
