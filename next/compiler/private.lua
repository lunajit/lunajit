-- What a program can see of the compiler, for check.lua: check.lua <a> <b> private.lua
-- Nothing: hooks, readers, finalizers, event handlers and errors work as if load()
-- were a plain C function. With the argument "short", leave out what takes too long
-- with a full GC at every step.
local write, tostring, select, type = io.write, tostring, select, type
local format, gsub = string.format, string.gsub
local function show(name, ...)
  local s = ""
  for i = 1, select("#", ...) do s = s .. gsub(tostring((select(i, ...))), "0x%x+", "ADDR") .. "|" end
  write(name, "\t", #s, "\n", s, "\n")
end
local load, loadstring, pcall, error = load, loadstring, pcall, error
local function run(f, ...)
  if f then return pcall(f, ...) end
  return f, ...
end

-- Changed libraries, before the first use of the compiler.
local saved = {}
for _, lib in ipairs{ "string", "table", "bit", "math", "coroutine", "debug" } do
  for k, v in pairs(_G[lib]) do saved[#saved + 1] = { _G[lib], k, v } end
end
local bad = function() error("called") end
local debug_setmetatable, getmetatable = debug.setmetatable, getmetatable
local sethook, gethook, getinfo, traceback, getlocal = debug.sethook, debug.gethook, debug.getinfo, debug.traceback, debug.getlocal
local cocreate, coresume, coyield, corunning = coroutine.create, coroutine.resume, coroutine.yield, coroutine.running
local collectgarbage, newproxy, dump, attach = collectgarbage, newproxy, string.dump, jit.attach
for _, e in ipairs(saved) do e[1][e[2]] = bad end
local names = { "tonumber", "type", "pcall", "error", "setmetatable", "rawget" }
local globals = {}
for _, k in ipairs(names) do globals[k] = _G[k]; _G[k] = bad end
local smt = debug_setmetatable("", { __index = bad, __concat = bad, __len = bad, __eq = bad })
debug_setmetatable(nil, { __index = bad, __call = bad })
debug_setmetatable(0, { __index = bad, __add = bad })
debug_setmetatable(bad, { __index = bad, __call = bad })
local mt = { __index = bad, __newindex = bad, __gc = bad }
local r1, r2 = loadstring("local a, b = 1 return 'x' .. (a + 1) .. (0x10 + 2)", "=1"), nil
local e1, e2 = loadstring("x = = 1", "=2")
debug_setmetatable("", { __index = string })
debug_setmetatable(nil, nil) debug_setmetatable(0, nil) debug_setmetatable(bad, nil)
for _, e in ipairs(saved) do e[1][e[2]] = e[3] end
for _, k in ipairs(names) do _G[k] = globals[k] end
show("changed libraries", r1, r1(), e1, e2)

-- Environments.
show("getfenv", getfenv(load("return 1")) == _G)
do
  local env = { load = load, getfenv = getfenv }
  local co = cocreate(function() setfenv(0, env) return getfenv(load("x=1")) == env, getfenv(0) == env end)
  show("env of the thread", coresume(co))
  show("env argument", getfenv(load("return 1", "=x", "t", env)) == env)
end

-- Modes.
for _, m in ipairs{ "", "b", "t", "bt", "tb", "x", "tW", "W", "tX", "bX", "btX" } do
  show("mode text " .. m, load("return 1", "=x", m) ~= nil, select(2, load("return 1", "=x", m)))
  show("mode syntax error " .. m, load("return +", "=x", m))
  show("mode bytecode " .. m, load(dump(load("return 1")), "=x", m) ~= nil, select(2, load(dump(load("return 1")), "=x", m)))
end
for _, s in ipairs{ "local t = {} t:m(1, f(2)) for k in pairs(t) do local a = t.x(...) end return f(g(...))",
    "a.b:c{...} local function f(a, ...) return a:k(...) end", "for i, v in f, t do g(i) end return x:y'z'", "x = y?.z?.(1, 2):w() ?? f()" } do
  for _, m in ipairs{ "tW", "tX", "t" } do
    local pt, err = load(s, "=x", m)
    show("frames " .. m .. s, pt and dump(pt, "d"), err)
  end
end
for _, s in ipairs{ "\27LJ\1xxxxxxxxxxxx", "\27LJ\2\8\2=x", "\239\187\191\27LJ", "#!x\n\27LJ" } do show("bad bytecode", load(s, "=x")) end
show("chunkname", select(2, load("=", nil)), select(2, load("=")), select(2, load(function() end)), select(2, load("=", "a\0b")))

-- Results of the reader.
for i, v in ipairs{ 12, "", {}, false, print, 0 } do
  local n = 0
  show("reader returns " .. i, run(load(function() n = n + 1 if n == 1 then return "return 3" elseif n == 2 then return v end end)))
  local m = 0
  show("reader returns first " .. i, pcall(load, function() m = m + 1 if m < 4 then return v end end))
end
for i, v in ipairs{ "msg", {}, 5, false } do
  for n = 1, 3 do
    local c = 0
    show("reader error " .. i .. n, pcall(load, function() c = c + 1 if c == n then error(v) end return "x = 1 " end))
  end
  show("reader error nil", pcall(load, function() error() end))
  show("still works", load("return 1")(), load("return +"))
end
show("reader after syntax error", load((function() local n = 0 return function() n = n + 1 return n == 1 and "x = = " or error("read on") end end)()))
show("xpcall", xpcall(function() return load(function() error("e") end) end, function(m) return traceback(m) end))
show("yield in reader", coresume(cocreate(function() return load(function() coyield(1) end) end)))
show("yield in reader 2", coresume(cocreate(function() local n = 0 return load(function() n = n + 1 if n == 2 then coyield(1) end return "x=1 " end) end)))

-- The stack in a reader.
do
  local n = 0
  local function reader()
    n = n + 1
    if n > 3 then return nil end
    local t = {}
    for l = 0, 8 do
      local i = getinfo(l, "nSluf")
      if not i then break end
      t[#t + 1] = format("%s:%s:%s:%s:%s", tostring(i.name), i.namewhat, i.what, i.short_src, i.currentline)
      if l > 0 and i.what == "C" then
        for k = 1, 5 do  -- After these, LuaJIT shows two temporaries of its parser.
          local name, v = getlocal(l, k)
          if not name then break end
          t[#t + 1] = name .. type(v)
        end
      end
    end
    show("stack", table.concat(t, "\n"), traceback("tb"), corunning())
    return "f() "
  end
  show("result", load(reader, "=r"))
  n = 0
  show("in a coroutine", coresume(cocreate(function() return load(reader, "=r") end)))
end

-- Readers that load, nested.
local function nested(depth, src)
  local n = 0
  return function()
    n = n + 1
    if n > 3 then return nil end
    if depth > 0 then
      local f, err = load(nested(depth - 1, src), "=n" .. depth)
      if not f then show("nested error", depth, err) end
      if f then f() end
    end
    return n == 2 and src or " count = (count or 0) + 1 "
  end
end
count = nil
show("nested", run(load(nested(5, "local a = {1, 2, x = 3}")))) show("count", count)
show("nested bad", load(nested(3, "local = 1")))
if arg[1] ~= "short" then
  local function deep(n) return load(function() deep(n + 1) end) end
  local ok, err = pcall(deep, 1)
  show("endless", ok, (tostring(err):gsub("^.-: ", "")))
  show("after endless", load("return 7")())
end

-- Hooks.
for _, mask in ipairs{ "l", "c", "r", "crl", "" } do
  local log, busy = {}, false
  local src = ("local x = {a = 1, 'b'} f(x) "):rep(30)
  local n = 0
  local function f(event, line)
    if #log < 400 then
      local i = getinfo(2, "nSl")
      log[#log + 1] = event .. ":" .. tostring(line) .. ":" .. tostring(i and i.name) .. ":" .. tostring(i and i.what) .. ":" .. (i and i.short_src or "")
      local g = load("return 1, ...")
      log[#log + 1] = select("#", g(1, 2))
    end
  end
  sethook(f, mask, mask == "" and 3 or 0)
  local a = load(src)
  local b, c = load("return +")
  local d = load(function() n = n + 1 return n < 5 and src or nil end)
  local e = pcall(load, function() error("x") end)
  local h, m, k = gethook()
  sethook()
  show("hook " .. mask, table.concat(log, "\n"), h == f, m, k, a ~= nil, c, d ~= nil, e)
end
local ok, err = pcall(function()
  sethook(function() sethook() error("from a hook") end, "", 5)
  local a = load("x = 1") local b = a return load("y = 1")
end)
show("error in a hook", ok, err)

-- Finalizers. When they run is not specified, only what they see.
do
  local seen = {}
  local stop = false
  local function gc()
    if stop then return end
    seen.f = load("return 5")() == 5 and select(2, load("a b")) or "?"
    seen.co = tostring(corunning() ~= nil)
    seen.tb = traceback("t"):gsub("0x%x+", "ADDR")
    seen.hook = tostring(gethook())
    for l = 0, 5 do local i = getinfo(l, "Sl") if i then seen["l" .. l] = i.what .. i.currentline end end
    seen.n = nil
    local p = newproxy(true)
    getmetatable(p).__gc = gc
    p = nil
    local x = load("return {{}, {}, {a={}}}")()
  end
  gc()
  collectgarbage()
  local src = ("function f(a, b) local t = {a, b, x = 'y'} return function() return t[a] .. b end end\n"):rep(arg[1] == "short" and 5 or 200)
  local want = dump(load(src, "=s"), "d")
  local runs, good = 0, true
  collectgarbage("setpause", 1) collectgarbage("setstepmul", 1000)
  for i = 1, arg[1] == "short" and 2 or 60 do good = good and dump(load(src, "=s"), "d") == want end
  collectgarbage("setpause", 200) collectgarbage("setstepmul", 200)
  stop = true
  show("finalizers", good, seen.f, seen.co, seen.tb, seen.hook, seen.l1, seen.l2, seen.l3)
  local p = newproxy(true)
  getmetatable(p).__gc = function() error("in __gc") end
  p = nil
  collectgarbage()
  show("after finalizers", load(src, "=s") ~= nil)
end

-- VM events.
do
  local log = {}
  local function onbc(pt)
    local u = require("jit.util").funcinfo(pt)
    log[#log + 1] = tostring(u.linedefined) .. ":" .. tostring(u.lastlinedefined) .. ":" .. u.source .. ":" .. tostring(load("return 1") ~= nil)
    log[#log + 1] = traceback("ev"):gsub("0x%x+", "ADDR")
  end
  attach(onbc, "bc")
  load("function f()\n return function()\n end end\n local x = function() end", "=ev")
  load("function f() end x = = 1", "=ev")
  attach(onbc)
  show("bc event", table.concat(log, "\n"))
end

-- loadfile, dofile and require.
do
  local name = os.tmpname()
  local function file(s) local f = io.open(name, "wb") f:write(s) f:close() return name end
  local function clean(...) local t = { ... } for i = 1, #t do t[i] = tostring(t[i]):gsub(name:gsub("%p", "%%%0"), "NAME") end return unpack(t) end
  show("loadfile", loadfile(file("return ...", "="))(4))
  show("loadfile #!", loadfile(file("#!/x\nreturn ...\n"))(4))
  show("loadfile error", clean(loadfile(file("#!/x\n\nreturn +"))))
  show("loadfile empty", loadfile(file(""))())
  show("loadfile bytecode", loadfile(file(dump(load("return 9"))))())
  show("loadfile bytecode mode", clean(loadfile(file(dump(load("return 9"))), "t")))
  show("loadfile text mode", clean(loadfile(file("return 9"), "b")))
  show("loadfile big", #dump(loadfile(file(("x = 'abc' -- comment\n"):rep(arg[1] == "short" and 100 or 20000)))) > 1000)
  show("loadfile cut bytecode", clean(loadfile(file(dump(load("return 9")):sub(1, -5)))))
  show("loadfile missing", loadfile("/nonexistent/x"))
  show("loadfile directory", loadfile("/"))
  show("dofile error", clean(pcall(dofile, file("x = = 1"))))
  package.path = name
  file("local a = ")
  show("require error", clean(pcall(require, "modx")))
  file("return {1}")
  show("require", type(require("mody")))
  os.remove(name)
end

-- Counters, literals and tables do not depend on what was compiled before.
for i = 1, arg[1] == "short" and 50 or 200 do
  load(("local a = %d return a + 1LL .. {"):format(i))
  local f = load("local a, b = 1 return function() return a, b, {x = 1, nil, 3} end")
  if i % 50 == 0 then show("repeat", dump(f, "d")) end
end
show("ffi loaded", package.loaded.ffi ~= nil)
