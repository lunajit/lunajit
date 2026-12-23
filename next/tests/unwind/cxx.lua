local moddir = os.getenv("UNWIND_MODDIR") or "."
package.cpath = moddir .. "/?.so;" .. package.cpath
local cxxmod = require("cxxmod")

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

-- Lua error through a C++ frame whose destructor prints a line
show("cpp_dtor_lua_error", pack(pcall(cxxmod.error_through_dtor, function()
  error("cpp-dtor-lua-error", 0)
end)))
show("cpp_dtor_lua_success", pack(pcall(cxxmod.error_through_dtor, function()
  return "normal-return", 7
end)))

-- Destructor itself calls lua_pushstring/lua_pop and luaL_unref
for i = 1, 3 do
  show("cpp_dtor_api_" .. i, pack(pcall(cxxmod.error_dtor_api, function()
    error("cpp-dtor-api-" .. i, 0)
  end)))
end

-- C++ catch(...) that swallows a Lua error and returns normally
show("cpp_catch_swallow", pack(pcall(cxxmod.swallow_lua_error, function()
  error("cpp-swallow-source", 0)
end)))
show("after_catch_swallow_state", pack(pcall(function()
  local a, b = 2, 3
  return a + b, "usable"
end)))
show("cpp_catch_swallow_success", pack(pcall(cxxmod.swallow_lua_error, function()
  return "no-error"
end)))

-- C++ catch(...) that rethrows a Lua error
show("cpp_catch_rethrow", pack(pcall(cxxmod.rethrow_lua_error, function()
  error("cpp-rethrow-source", 0)
end)))

-- C++ exceptions thrown from a C function caught by pcall/xpcall/coroutine
show("pcall_throw_int", pack(pcall(cxxmod.throw_int)))
show("pcall_throw_runtime", pack(pcall(cxxmod.throw_runtime)))
show("pcall_throw_nested", pack(pcall(function()
  local function f() return cxxmod.throw_runtime() end
  return f()
end)))
show("xpcall_throw_int", pack(xpcall(function()
  return cxxmod.throw_int()
end, function(e) return "handler:" .. clean(e) end)))
show("xpcall_throw_runtime", pack(xpcall(function()
  local function f() return cxxmod.throw_runtime() end
  return f()
end, function(e) return "handler2:" .. clean(e) end)))
local co_int = coroutine.create(function()
  return cxxmod.throw_int()
end)
show("coroutine_throw_int_resume1", pack(coroutine.resume(co_int)))
print("coroutine_throw_int_status", coroutine.status(co_int))
show("coroutine_throw_int_resume2", pack(coroutine.resume(co_int)))
local co_runtime = coroutine.create(function()
  local function f() return cxxmod.throw_runtime() end
  return f()
end)
show("coroutine_throw_runtime_resume1", pack(coroutine.resume(co_runtime)))
print("coroutine_throw_runtime_status2", coroutine.status(co_runtime))
local w_runtime = coroutine.wrap(function()
  return cxxmod.throw_runtime()
end)
show("coroutine_wrap_throw_runtime", pack(pcall(w_runtime)))

-- C++ code called without a Lua frame or in unusual places
io.stdout:setvbuf("no")
for mode = 0, 2 do
  show("hook_error_" .. mode, pack(pcall(function()
    cxxmod.sethook(mode)
    local x = 0
    for i = 1, 100 do x = x + i end
    return x
  end)))
end
show("reader_error", pack(pcall(cxxmod.load)))
local mt = {}
for _, mm in ipairs{"__index", "__newindex", "__add", "__concat", "__lt",
		    "__le", "__call", "__tostring"} do
  mt[mm] = cxxmod.metamethod
end
local obj, obj2 = setmetatable({}, mt), setmetatable({}, mt)
show("mm_index", pack(pcall(function() return obj.x end)))
show("mm_newindex", pack(pcall(function() obj.x = 1 end)))
show("mm_add", pack(pcall(function() return obj + 1 end)))
show("mm_concat", pack(pcall(function() return "a" .. obj end)))
show("mm_lt", pack(pcall(function() return obj < obj2 end)))
show("mm_le", pack(pcall(function() return obj <= obj2 end)))
show("mm_call", pack(pcall(function() return obj(1) end)))
show("mm_tostring", pack(pcall(tostring, obj)))
show("mm_iterator", pack(pcall(function()
  for _ in cxxmod.metamethod do end
end)))
do
  local p = newproxy(true)
  getmetatable(p).__gc = cxxmod.metamethod
end
show("gc_error", pack(pcall(function() collectgarbage() return "ok" end)))
-- Mixed: a plain Lua error below a C++ frame which is not in between
show("inner_pcall", pack(pcall(cxxmod.error_through_dtor, function()
  return pcall(error, "inner-error", 0)
end)))
