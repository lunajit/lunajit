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

local function unpack_pack(p)
  return unpack(p, 1, p.n)
end

local function drive(tag, co)
  local step = 0
  while true do
    step = step + 1
    show(tag .. "_resume_" .. step, pack(coroutine.resume(co)))
    local st = coroutine.status(co)
    if st == "dead" then
      print(tag .. "_status", st)
      return
    end
    if step >= 50 then
      print(tag .. "_limit", st)
      return
    end
  end
end

-- yield across pcall and xpcall
drive("yield_pcall", coroutine.create(function()
  local ok, v = pcall(function()
    coroutine.yield("pcall-y")
    return "pcall-done"
  end)
  return ok, v
end))
drive("yield_xpcall", coroutine.create(function()
  local ok, v = xpcall(function()
    coroutine.yield("xpcall-y")
    return "xpcall-done"
  end, function(e) return "xh:" .. clean(e) end)
  return ok, v
end))

-- yield across every metamethod
drive("meta_index", coroutine.create(function()
  local t = setmetatable({}, {
    __index = function(tab, k)
      coroutine.yield("meta-index-y")
      return "indexed:" .. tostring(k)
    end
  })
  return t.foo
end))
drive("meta_newindex", coroutine.create(function()
  local t = setmetatable({}, {
    __newindex = function(tab, k, v)
      coroutine.yield("meta-newindex-y")
      rawset(tab, k, v)
    end
  })
  t.foo = 123
  return rawget(t, "foo")
end))
drive("meta_call", coroutine.create(function()
  local t = setmetatable({}, {
    __call = function(self, a, b)
      coroutine.yield("meta-call-y")
      return a * 10 + b
    end
  })
  return t(4, 2)
end))
drive("meta_len", coroutine.create(function()
  local p = newproxy(true)
  debug.getmetatable(p).__len = function()
    coroutine.yield("meta-len-y")
    return 17
  end
  return #p
end))
drive("meta_unm", coroutine.create(function()
  local mt = {
    __unm = function()
      coroutine.yield("meta-unm-y")
      return 55
    end
  }
  return -(setmetatable({}, mt))
end))

local function bin_meta(tag, mm, op, ret)
  local co = coroutine.create(function()
    local mt = {}
    mt[mm] = function(a, b)
      coroutine.yield("meta-" .. tag .. "-y")
      return ret
    end
    local a = setmetatable({}, mt)
    local b = setmetatable({}, mt)
    return op(a, b)
  end)
  drive("meta_" .. tag, co)
end

bin_meta("concat", "__concat", function(a, b) return a .. b end, "concat-result")
bin_meta("eq", "__eq", function(a, b) return a == b end, true)
bin_meta("lt", "__lt", function(a, b) return a < b end, true)
bin_meta("le", "__le", function(a, b) return a <= b end, false)
bin_meta("add", "__add", function(a, b) return a + b end, 101)
bin_meta("sub", "__sub", function(a, b) return a - b end, 102)
bin_meta("mul", "__mul", function(a, b) return a * b end, 103)
bin_meta("div", "__div", function(a, b) return a / b end, 104)
bin_meta("mod", "__mod", function(a, b) return a % b end, 105)
bin_meta("pow", "__pow", function(a, b) return a ^ b end, 106)

-- yield across iterators
drive("meta_iterator", coroutine.create(function()
  local function iter(state, last)
    if last == nil then coroutine.yield("iter-y-1"); return 1 end
    if last == 1 then coroutine.yield("iter-y-2"); return 2 end
    return nil
  end
  local out = {}
  for x in iter do out[#out + 1] = tostring(x) end
  return table.concat(out, ",")
end))

-- coroutine.wrap errors and values
local w1 = coroutine.wrap(function() error("wrap-error-message", 0) end)
show("wrap_error", pack(pcall(w1)))
local w2 = coroutine.wrap(function()
  local a = coroutine.yield("wrap-y1")
  return "wrap-done", a
end)
show("wrap_first", pack(pcall(w2)))
show("wrap_second", pack(pcall(w2, "wrap-arg")))
local w3 = coroutine.wrap(function() error({kind = "wrap-table"}, 0) end)
show("wrap_table_error", pack(pcall(w3)))

-- resume dead, running, and normal coroutines
local co_dead = coroutine.create(function() return "dead-return" end)
show("dead_first", pack(coroutine.resume(co_dead)))
show("dead_second", pack(coroutine.resume(co_dead)))
print("dead_status", coroutine.status(co_dead))

local co_self
co_self = coroutine.create(function()
  local cur = coroutine.running()
  print("self_running_eq", cur == co_self, "status", coroutine.status(cur), "yieldable", clean(coroutine.isyieldable()))
  show("resume_self", pack(coroutine.resume(cur)))
  return "self-return"
end)
drive("self_resume", co_self)

local co_normal
co_normal = coroutine.create(function()
  local cur = coroutine.running()
  print("normal_outer_running_eq", cur == co_normal, "status", coroutine.status(cur), "yieldable", clean(coroutine.isyieldable()))
  local nested = coroutine.create(function()
    print("normal_inner_status_outer", coroutine.status(co_normal))
    show("normal_inner_resume_outer", pack(coroutine.resume(co_normal)))
    show("normal_inner_resume_self", pack(coroutine.resume(coroutine.running())))
    return "inner-return"
  end)
  show("normal_outer_resume_inner", pack(coroutine.resume(nested)))
  return "outer-return"
end)
drive("normal_resume", co_normal)

-- coroutine.running, status, isyieldable
local main_running = coroutine.running()
print("main_running", clean(main_running), "main_isyieldable", clean(coroutine.isyieldable()))
local co_state
co_state = coroutine.create(function()
  local cur = coroutine.running()
  print("state_running_eq", cur == co_state, "status", coroutine.status(cur), "yieldable", clean(coroutine.isyieldable()))
  show("state_yield", pack(coroutine.yield("state-y")))
  print("state_after_yield_status", coroutine.status(cur), "yieldable", clean(coroutine.isyieldable()))
  return "state-done"
end)
print("state_before_status", coroutine.status(co_state), "yieldable_main", clean(coroutine.isyieldable()))
drive("state", co_state)
print("state_final_status", coroutine.status(co_state))

-- lua_yield from a C function
local co_cyield = coroutine.create(function(a, b)
  print("cyield_start", a, b)
  local x, y = cmod.yield(a + 1, b + 1)
  print("cyield_resumed", clean(x), clean(y))
  return "cyield-done", a + b
end)
show("cyield_first", pack(coroutine.resume(co_cyield, 10, 20)))
print("cyield_status1", coroutine.status(co_cyield))
show("cyield_second", pack(coroutine.resume(co_cyield, "r1", "r2")))
print("cyield_status2", coroutine.status(co_cyield))
show("cyield_third", pack(coroutine.resume(co_cyield)))

-- 0, 1, 10 and 200 values both ways
local function describe_values(p, from)
  local count = p.n - from + 1
  if count < 0 then count = 0 end
  local sum = 0
  local first, last
  for i = from, p.n do
    local v = p[i]
    if i == from then first = v end
    last = v
    if type(v) == "number" then sum = sum + v end
  end
  return tostring(count) .. "\t" .. clean(first) .. "\t" .. clean(last) .. "\t" .. tostring(sum)
end

local function roundtrip(n)
  local inargs, backargs = {}, {}
  for i = 1, n do
    inargs[i] = i
    backargs[i] = 1000 + i
  end
  local co = coroutine.create(function(...)
    local in_t = pack(...)
    print("roundtrip_in", n, describe_values(in_t, 1))
    local y_t = pack(coroutine.yield(unpack_pack(in_t)))
    print("roundtrip_yield_return", n, describe_values(y_t, 1))
    return unpack_pack(y_t)
  end)
  local r1 = pack(coroutine.resume(co, unpack(inargs, 1, n)))
  print("roundtrip_resume1", n, clean(r1[1]), describe_values(r1, 2), coroutine.status(co))
  local r2 = pack(coroutine.resume(co, unpack(backargs, 1, n)))
  print("roundtrip_resume2", n, clean(r2[1]), describe_values(r2, 2), coroutine.status(co))
end
roundtrip(0)
roundtrip(1)
roundtrip(10)
roundtrip(200)

-- stack growth during resume and yield
local co_grow = coroutine.create(function()
  local function rec(n)
    local pad = {n, n + 1, n + 2}
    if n > 0 and n % 25 == 0 then coroutine.yield(n) end
    if n == 0 then return 0 end
    return rec(n - 1) + 1
  end
  return rec(500)
end)
local resumes, outcome = 0, nil
while true do
  resumes = resumes + 1
  local r = pack(coroutine.resume(co_grow))
  if not r[1] then
    outcome = clean(r[2])
    break
  end
  if coroutine.status(co_grow) == "dead" then
    outcome = clean(r[2])
    break
  end
  if resumes > 100 then
    outcome = "too-many-resumes"
    break
  end
end
print("stack_growth", resumes, coroutine.status(co_grow), outcome)

-- debug.traceback of a dead coroutine
local co_trace = coroutine.create(function()
  local function inner()
    error("dead-traceback", 0)
  end
  inner()
end)
show("trace_dead_resume", pack(coroutine.resume(co_trace)))
print("trace_dead_status", coroutine.status(co_trace))
local tb = debug.traceback(co_trace, "dead-tb")
print("trace_dead_begin")
print(clean(tb))
print("trace_dead_end")

-- yield across a C boundary (error text)
local co_cboundary = coroutine.create(function()
  return cmod.call(function()
    return coroutine.yield("across-c-call")
  end)
end)
drive("yield_across_c_call", co_cboundary)
local co_cboundary_pcall = coroutine.create(function()
  local ok, err = pcall(function()
    return cmod.call(function()
      return coroutine.yield("across-c-call-pcall")
    end)
  end)
  return ok, err
end)
drive("yield_across_c_call_pcall", co_cboundary_pcall)
drive("yield_across_gsub_callback", coroutine.create(function()
  return string.gsub("a", "a", function()
    coroutine.yield("across-gsub")
    return "b"
  end)
end))
