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
  for i = 1, p.n do
    out[#out + 1] = clean(p[i])
  end
  print(table.concat(out, "\t"))
end

local function try(tag, f, ...)
  show(tag, pack(pcall(f, ...)))
end

-- error in pcall and non-string values
try("pcall_error_str", function() error("boom") end)
try("pcall_error_level0", function() error("raw", 0) end)
try("pcall_error_nil", function() error(nil) end)
try("pcall_error_num", function() error(42) end)
try("pcall_error_bool", function() error(true) end)
try("pcall_error_table", function() error({tag = "t"}) end)
try("pcall_success_values", function() return 1, "two", nil, false end)

-- xpcall with handler and errors in handlers
show("xpcall_ok", pack(xpcall(function() return "ok", 2 end, function(e) return "unused" end)))
show("xpcall_error", pack(xpcall(function() error("xp", 0) end,
  function(e) print("xhandler1", clean(e)); return "handled:" .. clean(e) end)))
show("xpcall_multi_handler", pack(xpcall(function() error("xp2", 0) end,
  function(e) print("xhandler2", clean(e)); return "h1", "h2" end)))
show("xpcall_message_handler_error", pack(xpcall(function() error("orig", 0) end,
  function(e) print("handler_before_error", clean(e)); error("handler_failed", 0) end)))

-- nested pcall 1 to 5 deep
local function nested_pcall(depth, fail)
  if depth == 0 then
    if fail then error("nested-bottom", 0) end
    return "bottom", 123
  end
  local r = pack(pcall(function() return nested_pcall(depth - 1, fail) end))
  return r.n, r[1], r[2], r[3]
end
for d = 1, 5 do
  show("nested_ok_" .. d, pack(nested_pcall(d, false)))
  show("nested_error_" .. d, pack(nested_pcall(d, true)))
end

-- errors in callbacks and through C frames
try("gsub_callback_error", function()
  return string.gsub("abc", "%a", function(c) error("gsub:" .. c, 0) end)
end)
try("gsub_callback_pcall_inside", function()
  return string.gsub("ab", "%a", function(c)
    local ok, err = pcall(function() error("inner:" .. c, 0) end)
    return (ok and "Y" or "N") .. ":" .. clean(err)
  end)
end)
try("sort_comparator_error", function()
  local t = {3, 2, 1}
  table.sort(t, function(a, b) error("sort:" .. tostring(a) .. tostring(b), 0) end)
  return "sorted"
end)
try("sort_comparator_pcall_inside", function()
  local t = {3, 1, 2}
  local results = {}
  table.sort(t, function(a, b)
    local ok, err = pcall(function() error("cmp:" .. tostring(a) .. tostring(b), 0) end)
    results[#results + 1] = (ok and "Y" or "N") .. ":" .. clean(err)
    return a < b
  end)
  return table.concat(t, ",") .. "|" .. #results .. "|" .. table.concat(results, ",")
end)
try("cmod_lua_call_error", function()
  return cmod.call(function() error("lua_call_error", 0) end)
end)
show("cmod_lua_call_values", pack(pcall(cmod.call,
  function(a, b) return a + b, "x", nil end, 2, 3)))
show("cmod_lua_pcall_ok", pack(cmod.pcall(function() return 7, "eight" end)))
show("cmod_lua_pcall_error", pack(cmod.pcall(function() error("c_lua_pcall_error", 0) end)))
show("cmod_pcall_handler_ok", pack(cmod.pcall_handler(
  function() return "ok", 9 end, function(e) return "h:" .. clean(e) end)))
show("cmod_pcall_handler_error", pack(cmod.pcall_handler(
  function() error("c_handler_error", 0) end,
  function(e) print("c_handler", clean(e)); return "handled:" .. clean(e), 99 end)))
show("cmod_pcall_handler_handler_error", pack(cmod.pcall_handler(
  function() error("c_handler_root", 0) end,
  function(e) print("c_handler2", clean(e)); error("c_handler_failed", 0) end)))
show("cmod_lua_cpcall_ok", pack(cmod.cpcall(function() return 11, 22 end)))
show("cmod_lua_cpcall_error", pack(cmod.cpcall(function() error("c_cpcall_error", 0) end)))

-- error in the handler's handler
local handler_calls = 0
show("xpcall_handler_handler", pack(xpcall(function() error("root", 0) end,
  function(e)
    handler_calls = handler_calls + 1
    print("outer_handler", handler_calls, clean(e))
    if handler_calls == 1 then
      local ok, err = xpcall(function() error("inner", 0) end,
        function(e2) print("inner_handler", clean(e2)); error("inner_handler_failed", 0) end)
      print("inner_result", clean(ok), clean(err))
      error("outer_handler_failed", 0)
    else
      return "outer_final:" .. clean(e)
    end
  end)))
print("handler_calls_final", handler_calls)

-- runtime errors with source positions and traceback
local function runtime_index()
  local t = nil
  return t.missing
end
local function runtime_arith()
  local x = "abc"
  return x + 1
end
local function runtime_call()
  local x = nil
  return x()
end
try("runtime_index_error", runtime_index)
try("runtime_arith_error", runtime_arith)
try("runtime_call_error", runtime_call)
show("runtime_traceback", pack(xpcall(runtime_index,
  function(e) return debug.traceback("tb:" .. clean(e), 2) end)))

-- stack overflow caught by pcall
local function recurse_forever(n)
  return recurse_forever(n + 1) + 1
end
show("stack_overflow", pack(pcall(recurse_forever, 1)))

-- upvalues closed by an error
local saved
local function outer_upvalue()
  local x = "upvalue-alive"
  local function inner() return x end
  saved = inner
  error("close-upvalue", 0)
end
show("upvalue_error", pack(pcall(outer_upvalue)))
show("upvalue_after_error", pack(saved()))
local saved_loop = {}
local function outer_loop_upvalue()
  for i = 1, 3 do
    local y = i * 10
    saved_loop[i] = function() return i, y end
  end
  error("close-loop-upvalue", 0)
end
show("upvalue_loop_error", pack(pcall(outer_loop_upvalue)))
for i = 1, 3 do
  show("upvalue_loop_" .. i, pack(saved_loop[i]()))
end
