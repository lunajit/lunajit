-- Speed: luajit -joff bench.lua for calls with types as strings, or with a list of
-- C files for declarations. Compare the output of two LuaJITs.
local ffi = require("ffi")
local cdef, typeof, new, cast, sizeof = ffi.cdef, ffi.typeof, ffi.new, ffi.cast, ffi.sizeof
local clock = os.clock

local function best(f, limit)  -- Best of 7 runs of at least 50 ms, or of limit calls.
  local n, t = 1, 0
  local function run()
    collectgarbage()
    local t0 = clock()
    f(n)
    return clock() - t0
  end
  while true do
    t = run()
    if t > 0.05 or limit and n * 2 > limit then break end
    n = n * 2
  end
  for _ = 1, 6 do t = math.min(t, run()) end
  return t / n
end

if #arg > 0 then
  for _, name in ipairs(arg) do
    local f = assert(io.open(name, "rb"))
    local s = f:read("*a") .. "\n@"  -- The error drops the new types again.
    f:close()
    local t = best(function(n) for _ = 1, n do pcall(cdef, s) end end)
    print(("%-40s %9d bytes %9.2f MB/s"):format(name:match("[^/]*$"), #s, #s / t / 1e6))
  end
  return
end

cdef("struct x { int a; };")
local p, ct = new("struct x"), typeof("struct x")
local list = {
  { 'typeof("int")', function(n) for _ = 1, n do typeof("int") end end },
  { 'typeof("struct x *")', function(n) for _ = 1, n do typeof("struct x *") end end },
  { 'new("int")', function(n) for _ = 1, n do new("int") end end },
  { 'new("struct x")', function(n) for _ = 1, n do new("struct x") end end },
  { 'new("char[?]", 16)', function(n) for _ = 1, n do new("char[?]", 16) end end },
  { 'cast("struct x *", p)', function(n) for _ = 1, n do cast("struct x *", p) end end },
  { 'sizeof("struct x")', function(n) for _ = 1, n do sizeof("struct x") end end },
  { 'offsetof("struct x", "a")', function(n) for _ = 1, n do ffi.offsetof("struct x", "a") end end },
  { 'istype("struct x", p)', function(n) for _ = 1, n do ffi.istype("struct x", p) end end },
  -- These are not cached.
  { 'typeof("$ *", ct)', function(n) for _ = 1, n do typeof("$ *", ct) end end },
  { 'pcall(typeof, "int @")', function(n) for _ = 1, n do pcall(typeof, "int @") end end },
  { 'cdef("struct x;")', function(n) for _ = 1, n do cdef("struct x;") end end },
  { 'cast("int(*)(int)", p)', function(n) for _ = 1, n do cast("int(*)(int)", p) end end, 1024 },  -- New types.
}
for _, e in ipairs(list) do print(("%-28s %8.0f ns"):format(e[1], best(e[2], e[3]) * 1e9)) end
