-- store to a key that exists with a nil value, metatable without __newindex, cache cold
local out = {}
for seed = 1, 400 do
  local t = setmetatable({}, {})
  for i = 1, 7 do t["k"..(seed*13+i*7)] = i end
  local keys = {}
  for i = 1, 7 do keys[i] = "k"..(seed*13+i*7) end
  for round = 1, 40 do
    local k = keys[(round*5+seed)%7+1]
    t[k] = nil
    setmetatable(t, {x=1, y=2})
    t[k] = round
  end
  t["extra"..seed] = 1         -- may trigger a rehash that LuaJIT would not do
  local o = {}
  for k, v in pairs(t) do o[#o+1] = k.."="..v end
  out[#out+1] = table.concat(o, ",")
end
print(#out, (table.concat(out, "\n"):gsub("\n", "\n")))
