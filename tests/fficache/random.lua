-- Random structs: all fields are loaded and stored through references, pointers and
-- pointers to pointers. Usage: random.lua <seed> <count>
local ffi = require("ffi")
local seed, count = tonumber(arg[1]), tonumber(arg[2])
local function rnd(n) seed = (seed * 16807) % 2147483647; return seed % n + 1 end
local scalar = { "int8_t", "uint8_t", "int16_t", "uint16_t", "int32_t", "uint32_t", "int64_t", "uint64_t", "float", "double", "bool", "void *", "enum { A, B }", "const int", "char" }
local values = { 0, 1, -1, 2.5, -200, 300, 70000, -70000, 3e9, 1e12, "x", true, false, 5LL, 7ULL, ffi.new("int", 9), ffi.cast("void *", 64) }
local names = {}
for i = 1, 40 do names[i] = "f" .. i end
local function show(v)
  if type(v) ~= "cdata" then return tostring(v) end
  local t = tostring(ffi.typeof(v)):gsub("struct %d+", "struct N"):gsub("enum %d+", "enum N"):gsub("union %d+", "union N")
  if t:find("*", 1, true) or t:find("[", 1, true) or t:find("&", 1, true) then return t end
  return t .. tostring(tonumber(v))
end
local function struct(depth)
  local s, fields = { rnd(6) == 1 and "union {" or "struct {" }, {}
  for _ = 1, rnd(6) do
    local n = names[rnd(#names)]
    if not fields[n] then
      local k = rnd(20)
      if k <= 14 then s[#s + 1] = scalar[rnd(#scalar)] .. " " .. n .. ";"
      elseif k <= 16 then s[#s + 1] = scalar[rnd(10)] .. " " .. n .. "[" .. rnd(4) .. "];"
      elseif k == 17 then s[#s + 1] = "int " .. n .. " : " .. rnd(20) .. ";"
      elseif depth < 3 then s[#s + 1] = struct(depth + 1) .. " " .. n .. (rnd(2) == 1 and "[2];" or ";")
      else s[#s + 1] = "int " .. n .. ";" end
      fields[n] = true
    end
  end
  return table.concat(s, " ") .. " }"
end
local out = {}
local function visit(o, depth)
  for _ = 1, 8 do
    local k = rnd(4) == 1 and rnd(3) - 1 or names[rnd(#names)]
    local v = values[rnd(#values)]
    for _ = 1, 3 do
      local ok, x = pcall(function() return o[k] end)
      out[#out + 1] = ok and show(x) or "error"
      local ok2 = pcall(function() o[k] = v end)
      out[#out + 1] = ok2 and "s" or "e"
      if ok and type(x) == "cdata" and depth < 3 and type(k) == "string" and tostring(ffi.typeof(x)):find("&") then visit(x, depth + 1) end
    end
  end
end
for i = 1, count do
  local ok, t = pcall(ffi.typeof, struct(1))
  if ok then
    local o = ffi.new(ffi.typeof("$[4]", t))
    local pp = ffi.new(ffi.typeof("$ *[1]", t), ffi.cast(ffi.typeof("$ *", t), o))
    visit(o[1], 1); visit(pp[0], 1); visit(pp[0] + 1, 1); visit(o[1], 1)
    out[#out + 1] = ffi.string(o, 0) .. ffi.sizeof(o)
    for b = 0, ffi.sizeof(o) - 1 do out[#out + 1] = ffi.cast("uint8_t *", o)[b] end
    print(table.concat(out, " ")); out = {}
  else print("bad type") end
end
