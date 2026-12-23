local moddir = os.getenv("UNWIND_MODDIR") or "."
package.cpath = moddir .. "/?.so;" .. package.cpath
local cmod = require("cmod")

local function clean(v)
  local t = type(v)
  if t == "string" then
    return (v:gsub("0x[%x]+", "ADDR"))
  elseif t == "number" or t == "boolean" or t == "nil" then
    return tostring(v)
  else
    return t .. ":" .. tostring(v):gsub("0x[%x]+", "ADDR")
  end
end

local function pack(...)
  return {n = select("#", ...), ...}
end

local function show(tag, p)
  local out = {tag, tostring(p.n)}
  for i = 1, p.n do out[#out + 1] = clean(p[i]) end
  print(table.concat(out, "\t"))
end

local function log_event(events, ev, line)
  events[#events + 1] = ev .. ":" .. tostring(line)
end

-- call and return hooks
local events = {}
local function hook_callee(x) return x + 1 end
debug.sethook(function(ev, line) log_event(events, ev, line) end, "cr")
local cr_result = hook_callee(1)
debug.sethook()
print("hook_call_return", cr_result, #events, table.concat(events, ","))

-- line hook
events = {}
local function line_target()
  local a = 1
  local b = 2
  return a + b
end
debug.sethook(function(ev, line) log_event(events, ev, line) end, "l")
local line_result = line_target()
debug.sethook()
print("hook_line", line_result, #events, table.concat(events, ","))

-- count hook
events = {}
local count_sum = 0
debug.sethook(function(ev, line) log_event(events, ev, line) end, "", 10)
for i = 1, 25 do count_sum = count_sum + i end
debug.sethook()
print("hook_count", count_sum, #events, table.concat(events, ","))

-- hooks with pcall and error
events = {}
local function hook_boom() error("hook-target-error", 0) end
debug.sethook(function(ev, line) log_event(events, ev, line) end, "cr")
local hok, herr = pcall(hook_boom)
debug.sethook()
print("hook_pcall_error", clean(hok), clean(herr), #events, table.concat(events, ","))

-- SIGALRM handler sets a hook, mirroring standalone SIGINT handling
local alarm_cases = {
  { "while", "while true do end" },
  { "repeat", "repeat until false" },
  { "for", "for i=1,1e18 do end" },
  { "goto", "::again:: goto again" },
}
for _, item in ipairs(alarm_cases) do
  local name, code = item[1], item[2]
  local fn, loaderr = loadstring(code)
  if not fn then
    print("alarm_loop_load_error", name, clean(loaderr))
  else
    cmod.alarm_start(50)
    local r = pack(cmod.pcall(fn))
    cmod.alarm_stop()
    print("alarm_loop", name, clean(r[1]), clean(r[2]))
  end
end

-- error from inside a hook, and hook state after error
events = {}
local raised_hook_error = false
local he_ok, he_err = pcall(function()
  debug.sethook(function(ev, line)
    log_event(events, ev, line)
    if not raised_hook_error then
      raised_hook_error = true
      error("hook-own-error", 0)
    end
  end, "l")
  local a = 1
  local b = 2
  return a + b
end)
local events_at_error = #events
print("hook_error_inside", clean(he_ok), clean(he_err), events_at_error, type(debug.gethook()))
local after_ok, after_err = pcall(function()
  local x = 0
  for i = 1, 5 do x = x + i end
  return x
end)
print("hook_after_error", clean(after_ok), clean(after_err), #events - events_at_error, type(debug.gethook()))
debug.sethook()
local fresh_events = 0
debug.sethook(function(ev, line)
  fresh_events = fresh_events + 1
end, "l")
local fresh_ok, fresh_err = pcall(function()
  local y = 1
  y = y + 1
  return y
end)
debug.sethook()
print("hook_fresh_after_error", clean(fresh_ok), clean(fresh_err), fresh_events)

-- tail calls
events = {}
local function hook_leaf(x) return x + 2 end
local function hook_tail(x) return hook_leaf(x) end
debug.sethook(function(ev, line) log_event(events, ev, line) end, "cr")
local tail_result = hook_tail(3)
debug.sethook()
print("hook_tail_call", tail_result, #events, table.concat(events, ","))

-- debug.sethook inside a hook
events = {}
local switched = false
local function hook_second(ev, line) log_event(events, "second-" .. ev, line) end
local function hook_first(ev, line)
  log_event(events, "first-" .. ev, line)
  if not switched then
    switched = true
    debug.sethook(hook_second, "l")
  end
end
debug.sethook(hook_first, "l")
local change_ok, change_err = pcall(function()
  local a = 1
  local b = 2
  return a + b
end)
print("hook_set_inside_hook", clean(change_ok), clean(change_err), #events, table.concat(events, ","))
print("hook_set_inside_gethook", type(debug.gethook()))
debug.sethook()

-- hooks and coroutines / yield
events = {}
local co_hook = coroutine.create(function()
  local x = 1
  coroutine.yield("co-yield")
  x = x + 1
  return x
end)
debug.sethook(function(ev, line) log_event(events, ev, line) end, "l")
local ch1 = pack(coroutine.resume(co_hook))
local ch2 = pack(coroutine.resume(co_hook))
debug.sethook()
show("hook_coroutine_first", ch1)
show("hook_coroutine_second", ch2)
print("hook_coroutine_events", #events, table.concat(events, ","))

events = {}
local co_hook2 = coroutine.create(function()
  debug.sethook(function(ev, line) log_event(events, "co2-" .. ev, line) end, "l")
  local a = 1
  coroutine.yield("co2-yield")
  a = a + 1
  debug.sethook()
  return a
end)
local co2_1 = pack(coroutine.resume(co_hook2))
local co2_2 = pack(coroutine.resume(co_hook2))
debug.sethook()
show("hook_inside_coroutine_first", co2_1)
show("hook_inside_coroutine_second", co2_2)
print("hook_inside_coroutine_events", #events, table.concat(events, ","))

-- yield from inside a hook
events = {}
local co_yield_hook = coroutine.create(function()
  local n = 0
  local function h(ev, line)
    n = n + 1
    events[#events + 1] = ev .. ":" .. tostring(line)
    if n == 1 then
      coroutine.yield("hook-yield")
    end
  end
  debug.sethook(h, "l")
  local a = 1
  debug.sethook()
  return a
end)
local yh1 = pack(coroutine.resume(co_yield_hook))
local yh2 = pack(coroutine.resume(co_yield_hook))
debug.sethook()
show("hook_yield_first", yh1)
show("hook_yield_second", yh2)
print("hook_yield_status", coroutine.status(co_yield_hook), #events, table.concat(events, ","))

