-- Deterministic pairs() for lua-cjson's diagnostic output.
--
-- LuaJIT randomizes the string hash seed per process, so the test suite's
-- unordered table dumps ([Input]/[Received]) differ between runs. The tests
-- compare values themselves with pairs(); iteration order is irrelevant there.
-- Sorting keys here makes only the printed table dumps deterministic.
local rawpairs = pairs
local typeorder = {
  number = 1, string = 2, boolean = 3, table = 4,
  ["function"] = 5, thread = 6, userdata = 7, cdata = 8,
}

local function keycmp(a, b)
  local ta, tb = type(a), type(b)
  if ta ~= tb then
    return (typeorder[ta] or 99) < (typeorder[tb] or 99)
  end
  if ta == "number" or ta == "string" then
    return a < b
  end
  if ta == "boolean" then
    return (not a) and b
  end
  return tostring(a) < tostring(b)
end

function pairs(t)
  local keys = {}
  for k in rawpairs(t) do
    keys[#keys + 1] = k
  end
  table.sort(keys, keycmp)
  local i = 0
  return function()
    i = i + 1
    local k = keys[i]
    if k ~= nil then
      return k, t[k]
    end
  end, t, nil
end

dofile("test.lua")
