io.stdout:setvbuf("no")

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

local function run_fixed(label, fn, depths)
  for _, depth in ipairs(depths) do
    local ok, res = pcall(fn, depth)
    print(label .. "_depth", depth, clean(ok), clean(res))
  end
end

local function run_until_error(label, fn)
  local d = 1000
  for _ = 1, 20 do
    d = d * 2
    local ok, res = pcall(fn, d)
    if not ok then
      print(label .. "_until_error", clean(res))
      return
    end
  end
  print(label .. "_until_error", "NO_ERROR_LIMIT")
end

-- resume inside resume
local function resume_depth(n)
  if n <= 0 then return "bottom" end
  local co = coroutine.create(function()
    return resume_depth(n - 1)
  end)
  local ok, res = coroutine.resume(co)
  if not ok then error(res, 0) end
  return res
end
-- No increasing-depth search here: oracle segfaults at large depth instead
-- of raising a Lua error; see oracle_crashes.txt.
run_fixed("resume", resume_depth, {10, 100, 1000})

-- pcall inside pcall
local function pcall_depth(n)
  if n <= 0 then return "bottom" end
  local ok, res = pcall(pcall_depth, n - 1)
  if not ok then error(res, 0) end
  return res
end
run_fixed("pcall", pcall_depth, {10, 100, 1000})
run_until_error("pcall", pcall_depth)

-- gsub callback inside gsub callback
local function gsub_depth(n)
  if n <= 0 then return "Z" end
  local result = string.gsub("a", "a", function()
    return gsub_depth(n - 1)
  end)
  return result
end
-- Depth 1000 and deeper segfault in the oracle; see oracle_crashes.txt.
run_fixed("gsub", gsub_depth, {10, 100})

-- sort comparator recursion (non-tail recursive comparator)
local function sort_cmp_depth(n, a, b)
  if n <= 0 then return a < b end
  local r = sort_cmp_depth(n - 1, a, b)
  return r
end
local function sort_depth(n)
  local t = {2, 1}
  table.sort(t, function(a, b)
    return sort_cmp_depth(n, a, b)
  end)
  return tostring(t[1]) .. "," .. tostring(t[2])
end
run_fixed("sort", sort_depth, {10, 100, 1000})
run_until_error("sort", sort_depth)

-- tostring through __tostring recursion (non-tail call to tostring)
local function tostring_depth(n)
  local function make(k)
    local obj = {}
    setmetatable(obj, {
      __tostring = function()
        if k <= 0 then return "leaf" end
        local s = tostring(make(k - 1))
        return s
      end
    })
    return obj
  end
  return tostring(make(n))
end
run_fixed("tostring", tostring_depth, {10, 100, 1000})
run_until_error("tostring", tostring_depth)
