local ffi = require("ffi")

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

local function alloc_case(tag, alloc)
  collectgarbage("stop")
  collectgarbage("collect")
  local p = newproxy(true)
  local mt = debug.getmetatable(p)
  mt.__gc = function()
    print("gc_marker:" .. tag)
    io.flush()
    error("gc_error:" .. tag, 0)
  end
  p = nil
  mt = nil
  print("alloc_start:" .. tag)
  io.flush()
  collectgarbage("restart")
  for i = 1, 30000 do
    alloc(i)
  end
  print("alloc_end:" .. tag)
  io.flush()
end

alloc_case("table", function(i)
  local t = {i, i + 1, i + 2}
  return t
end)

alloc_case("closure", function(i)
  local f = function() return i end
  return f
end)

alloc_case("concat", function(i)
  local s = "prefix" .. i .. "suffix"
  return s
end)

alloc_case("string", function(i)
  local s = tostring(i)
  return s
end)

local function varfn(...)
  return string.format("%d:%d", ...)
end
alloc_case("varargs", function(i)
  local s = varfn(i, i + 1)
  return s
end)

alloc_case("cdata", function(i)
  local c = ffi.new("int[2]", i, i + 1)
  return c
end)

-- error in an ffi.gc finalizer
do
  local x = ffi.gc(ffi.new("int[1]"), function()
    print("ffi_gc_marker")
    io.flush()
    error("ffi_gc_error", 0)
  end)
  x = nil
end
collectgarbage("collect")
print("ffi_gc_done")

-- collectgarbage called from inside __gc
do
  local p = newproxy(true)
  local mt = debug.getmetatable(p)
  mt.__gc = function()
    print("collect_in_gc_before")
    io.flush()
    collectgarbage("collect")
    collectgarbage("step", 1)
    print("collect_in_gc_after")
    io.flush()
  end
  p = nil
  mt = nil
end
collectgarbage("collect")
print("collect_in_gc_done")

-- resurrection from __gc
local saved = nil
local runs = 0
do
  local p = newproxy(true)
  local mt = debug.getmetatable(p)
  mt.__gc = function(o)
    runs = runs + 1
    saved = o
    print("resurrect_run", runs)
    io.flush()
  end
  p = nil
  mt = nil
end
collectgarbage("collect")
print("resurrect_after_first", runs, type(saved))
local first = saved
saved = nil
collectgarbage("collect")
print("resurrect_after_clear", runs, type(saved), type(first))
first = nil
collectgarbage("collect")
print("resurrect_final", runs, type(saved))
