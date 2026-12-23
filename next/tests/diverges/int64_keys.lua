local ffi = require("ffi")

local failed = false
local function check(name, fn)
  local ok, res, got, want = pcall(fn)
  if ok and res == true then
    print("ok " .. name)
  else
    failed = true
    if not ok then
      got, want = "error: " .. tostring(res), "no error"
    else
      got, want = tostring(got), tostring(want)
    end
    print("FAIL " .. name .. ": got " .. got .. ", want " .. want)
  end
end

local t5 = {}
local t6 = {}
local k6 = 9007199254740993LL

check("1 int64 key reads as number", function()
  t5[5LL] = 1
  local a, b, c = t5[5], t5[5LL], t5[5ULL]
  if a == 1 and b == 1 and c == 1 then return true end
  return false, "t[5]=" .. tostring(a) .. ", t[5LL]=" .. tostring(b) .. ", t[5ULL]=" .. tostring(c), "1, 1, 1"
end)

check("2 overwrite via number with int64 key", function()
  t5[5] = 2
  local v = t5[5LL]
  local count = 0
  for _ in pairs(t5) do count = count + 1 end
  if v == 2 and count == 1 then return true end
  return false, "t[5LL]=" .. tostring(v) .. ", pair count=" .. tostring(count), "2, 1"
end)

check("3 pairs key is number 5", function()
  local key
  for k in pairs(t5) do key = k end
  if type(key) == "number" and key == 5 then return true end
  return false, type(key) .. " " .. tostring(key), "number 5"
end)

check("4 zero int64 key", function()
  local t = {}
  t[0LL] = 1
  local v = t[0]
  if v == 1 then return true end
  return false, tostring(v), "1"
end)

check("5 negative and unsigned keys", function()
  local t = {}
  t[-1LL] = 1
  local a, b = t[-1], t[-1ULL]
  if a == 1 and b == nil then return true end
  return false, "t[-1]=" .. tostring(a) .. ", t[-1ULL]=" .. tostring(b), "1, nil"
end)

check("6 above 2^53 int64 key", function()
  t6[k6] = 1
  local k2 = 9007199254740992LL + 1LL
  local a, b = t6[k2], t6[9007199254740992]
  if a == 1 and b == nil then return true end
  return false, "t[k2]=" .. tostring(a) .. ", t[2^53]=" .. tostring(b), "1, nil"
end)

check("7 pairs returns cdata key equal to k", function()
  local found = false
  for key in pairs(t6) do
    if type(key) == "cdata" and key == k6 then found = true end
  end
  if found then return true end
  return false, "found=" .. tostring(found), "true"
end)

check("8 remove int64 key with nil", function()
  t6[k6] = nil
  local nx = next(t6)
  if nx == nil then return true end
  return false, "next(t)=" .. tostring(nx), "nil"
end)

check("9 2^53 int64 key", function()
  local t = {}
  t[9007199254740992LL] = 1
  local v = t[9007199254740992]
  if v == 1 then return true end
  return false, tostring(v), "1"
end)

check("10 array part with int64 keys", function()
  local t = {10, 20, 30}
  local v = t[2LL]
  t[4LL] = 40
  local len = #t
  if v == 20 and len == 4 then return true end
  return false, "t[2LL]=" .. tostring(v) .. ", #t=" .. tostring(len), "20, 4"
end)

check("11 rawget, rawset and rawequal", function()
  local t = {}
  rawset(t, 5LL, 7)
  local a, b, c = rawget(t, 5), rawget(t, 5LL), t[5]
  local d = rawequal(t[5LL], t[5])
  if a == 7 and b == 7 and c == 7 and d == true then return true end
  return false, "rawget(t,5)=" .. tostring(a) .. ", rawget(t,5LL)=" .. tostring(b) .. ", t[5]=" .. tostring(c) .. ", rawequal=" .. tostring(d), "7, 7, 7, true"
end)

check("12 metamethod keys are numbers", function()
  local seenNew, seenIdx
  local mt = {
    __newindex = function(t, k, v) seenNew = k end,
    __index = function(t, k) seenIdx = k; return k end,
  }
  local t = setmetatable({}, mt)
  t[5LL] = 1
  local v = t[5LL]
  if type(seenNew) == "number" and seenNew == 5
     and type(seenIdx) == "number" and seenIdx == 5
     and type(v) == "number" and v == 5 then
    return true
  end
  return false, "__newindex key " .. type(seenNew) .. " " .. tostring(seenNew) .. ", __index key " .. type(seenIdx) .. " " .. tostring(seenIdx) .. ", value " .. type(v) .. " " .. tostring(v), "number 5, number 5, number 5"
end)

check("13 1000 distinct int64 keys above 2^53", function()
  local t = {}
  local base = 9007199254740992LL
  for i = 1, 1000 do
    t[ffi.cast("int64_t", base + i)] = i
  end
  for i = 1, 1000 do
    local v = t[ffi.cast("int64_t", base + i)]
    if v ~= i then
      return false, "before gc i=" .. i .. " got " .. tostring(v), tostring(i)
    end
  end
  collectgarbage()
  for i = 1, 1000 do
    local v = t[ffi.cast("int64_t", base + i)]
    if v ~= i then
      return false, "after gc i=" .. i .. " got " .. tostring(v), tostring(i)
    end
  end
  return true
end)

check("14 mixed keys inserted during rehash", function()
  local t = {}
  for i = 1, 1000 do
    if i % 2 == 0 then
      t[i] = i
    else
      t[ffi.cast("int64_t", i)] = i
    end
  end
  local len = #t
  if len ~= 1000 then
    return false, "#t=" .. tostring(len), "1000"
  end
  for i = 1, 1000 do
    local v = t[i]
    if v ~= i then
      return false, "t[" .. i .. "]=" .. tostring(v), tostring(i)
    end
  end
  local count, badtype = 0, nil
  for k in pairs(t) do
    count = count + 1
    if type(k) ~= "number" then badtype = type(k) .. " " .. tostring(k) end
  end
  if count ~= 1000 then
    return false, "pairs count=" .. tostring(count), "1000"
  end
  if badtype ~= nil then
    return false, "pairs key " .. badtype, "number key"
  end
  return true
end)

check("15 int64 constant in table constructor", function()
  local v = ({[5LL] = 1})[5]
  if v == 1 then return true end
  return false, tostring(v), "1"
end)

local two53 = 9007199254740992
local function count(t)
  local n = 0
  for _ in pairs(t) do n = n + 1 end
  return n
end

check("16 signed and unsigned keys with the same value", function()
  local t = {}
  t[9007199254740993LL] = 1
  t[9007199254740993ULL] = 2
  if t[9007199254740993LL] == 2 and count(t) == 1 then return true end
  return false, count(t), 1
end)

check("17 same bits, different value", function()
  local t = {}
  local a = -9007199254740993LL
  local b = ffi.cast("uint64_t", a)
  t[a], t[b] = 1, 2
  t[-1LL], t[0xffffffffffffffffULL] = 3, 4
  if t[a] == 1 and t[b] == 2 and t[-1] == 3 and t[-1LL] == 3 and t[-1ULL] == 4 and count(t) == 4 then return true end
  return false, count(t), 4
end)

check("18 which integers become numbers", function()
  local exact = { 0LL, 0ULL, -0LL, 1ULL, 0x7fffffffLL, 0x80000000LL, -0x80000000LL, two53 + 0LL, -two53 + 0LL,
    9007199254740994LL, 0x4000000000000000LL, 0x7ffffffffffffc00LL, 0x8000000000000000ULL,
    ffi.cast("int64_t", 0x8000000000000000ULL), 0xfffffffffffff800ULL, 0x1fffffffffffffULL * 1024 }
  local other = { 9007199254740993LL, -9007199254740993LL, 0x7fffffffffffffffLL, 0x7ffffffffffffe00LL + 1,
    0xffffffffffffffffULL, 0xfffffffffffffc00ULL, 0x8000000000000001ULL, 0x20000000000001ULL * 2 + 1 }
  for i, k in ipairs(exact) do
    local n = next({ [k] = true })
    if type(n) ~= "number" or n ~= tonumber(k) then return false, i .. ": " .. tostring(n), tostring(k) end
  end
  for i, k in ipairs(other) do
    local t = { [k] = true }
    local n = next(t)
    if type(n) ~= "cdata" or n ~= k or t[tonumber(k)] ~= nil then return false, i .. ": " .. tostring(n), tostring(k) end
  end
  return true
end)

check("19 no negative zero", function()
  local k = next({ [-0LL] = 1 })
  return 1 / k == 1 / 0, 1 / k, 1 / 0
end)

check("20 other scalar numbers", function()
  local t = { 10, 20, 30, [1.5] = "x", [-2] = "y" }
  for _, ct in ipairs{ "int8_t", "uint8_t", "int16_t", "uint16_t", "int32_t", "uint32_t", "char", "float", "double" } do
    if t[ffi.new(ct, 2)] ~= 20 then return false, ct, 20 end
  end
  if t[ffi.new("double", 1.5)] ~= "x" or t[ffi.new("float", 1.5)] ~= "x" or t[ffi.new("int8_t", -2)] ~= "y" then return false, "?", "x x y" end
  ffi.cdef"typedef enum { DV_A = 1, DV_B = 3 } dv_enum;"
  if t[ffi.new("dv_enum", "DV_B")] ~= 30 then return false, "enum", 30 end
  local ok, err = pcall(function() t[ffi.new("double", 0/0)] = 1 end)
  if ok or not err:find("table index is NaN", 1, true) then return false, err, "table index is NaN" end
  return t[ffi.new("double", 0/0)] == nil, "NaN", nil
end)

check("21 next", function()
  local a, b = 9007199254740993LL, 9007199254740995LL
  local t = { "one", [a] = "a", [b] = "b" }
  local seen = {}
  local k, v = next(t)
  while k ~= nil do
    seen[#seen + 1] = v
    -- Continue with another object for the same key.
    k, v = next(t, type(k) == "number" and k + 0LL or k + 0ULL)
  end
  table.sort(seen)
  local ok, err = pcall(next, t, 9007199254740997LL)
  local ok2, err2 = pcall(next, t, 7LL)
  if table.concat(seen, " ") == "a b one" and not ok and not ok2 and err:find("invalid key to 'next'", 1, true) and err2 == err then return true end
  return false, table.concat(seen, " ") .. " " .. tostring(err), "a b one"
end)

check("22 clear while traversing", function()
  local t = {}
  for i = 1, 500 do t[two53 + 2LL * i - 1] = i end
  for k in pairs(t) do t[k] = nil end
  if next(t) ~= nil then return false, "pairs", "empty" end
  for i = 1, 500 do t[two53 + 2LL * i - 1] = i end
  local k = next(t)
  while k ~= nil do t[k] = nil k = next(t, k) end
  return next(t) == nil, "next", "empty"
end)

check("23 removed keys come back", function()
  local a, b = 9007199254740993LL, 9007199254740993LL
  local t = { [a] = 1 }
  t[a] = nil
  t[b] = 2
  if t[a] ~= 2 or t[b] ~= 2 or count(t) ~= 1 then return false, tostring(t[a]), 2 end
  t[b] = nil
  t[a] = 3
  if t[a] ~= 3 or t[b] ~= 3 or count(t) ~= 1 then return false, tostring(t[b]), 3 end
  return true
end)

check("24 freed keys", function()
  local t = {}
  for r = 1, 20 do
    for i = 1, 100 do t[two53 + 2LL * (i * r) + 1] = i end
    for i = 1, 100 do t[two53 + 2LL * (i * r) + 1] = nil end
    collectgarbage()
    for i = 1, 50 do t[two53 + 2LL * (i * r + r) + 1] = i end
    for i = 1, 50 do
      local v = t[two53 + 2LL * (i * r + r) + 1]
      if v ~= i then return false, tostring(v), i end
      t[two53 + 2LL * (i * r + r) + 1] = nil
    end
  end
  return next(t) == nil, "?", "empty"
end)

check("25 weak keys are not references", function()
  for _, mode in ipairs{ "k", "kv", "v" } do
    local t = setmetatable({}, { __mode = mode })
    for i = 1, 100 do t[two53 + 2LL * i + 1] = i end
    for _ = 1, 3 do collectgarbage() end
    for i = 1, 100 do
      if t[two53 + 2LL * i + 1] ~= i then return false, mode .. " " .. tostring(t[two53 + 2LL * i + 1]), i end
    end
  end
  local t = setmetatable({}, { __mode = "v" })
  t[9007199254740993LL] = {}
  t[9007199254740995LL] = "x"
  collectgarbage()
  return count(t) == 1 and t[9007199254740995LL] == "x", count(t), 1
end)

check("26 metamethods get the normalized key", function()
  local log = {}
  local function add(k) log[#log + 1] = type(k) .. tostring(k) end
  local t = setmetatable({}, { __index = function(_, k) add(k) end, __newindex = function(_, k) add(k) end })
  local big = 9007199254740993ULL
  local _ = t[7ULL], t[big], t[-1LL]
  t[7ULL], t[big] = 1, 1
  local u = newproxy(true)
  getmetatable(u).__index = function(_, k) add(k) end
  _ = u[7LL]
  -- Through a chain of tables.
  local c = setmetatable({}, { __index = setmetatable({ [5] = "five", [big] = "big" }, { __index = function(_, k) add(k) end }) })
  if c[5LL] ~= "five" or c[9007199254740993LL] ~= "big" then return false, tostring(c[5LL]), "five" end
  _ = c[6LL]
  local got = table.concat(log, " ")
  local want = "number7 cdata9007199254740993ULL number-1 cdata9007199254740993ULL number7 number7 number6"
  if #log ~= 7 then return false, got, want end
  table.sort(log)
  return table.concat(log, " ") == "cdata9007199254740993ULL cdata9007199254740993ULL number-1 number6 number7 number7 number7", got, want
end)

check("27 __index of a C type keeps the original key", function()
  local got
  local mt = ffi.metatype("struct { int x; }", { __index = function(_, k) got = k end })
  local _ = mt(1)[5LL]
  return type(got) == "cdata" and got == 5LL, type(got), "cdata"
end)

check("28 constructors", function()
  local big = 9007199254740993LL
  local t = { [1LL] = "a", [2ULL] = "b", "c", [big] = 1, [big + 0ULL] = 2 }
  local one, two = 1, 2
  local u = { [one] = "a", [two] = "b", "c" }  -- Whatever the order is, it's the same.
  if t[1] == u[1] and t[2] == "b" and #t == 2 and t[big] == 2 and count(t) == 3 then return true end
  return false, tostring(t[1]) .. tostring(t[2]) .. #t, u[1] .. "b2"
end)

check("29 table library", function()
  local new, clear = require("table.new"), require("table.clear")
  local big = 9007199254740993LL
  local t = new(4, 4)
  for i = 1, 4 do t[i + 0LL] = i end
  t[big] = "x"
  if #t ~= 4 or t[big] ~= "x" or table.maxn(t) ~= 4 or table.concat(t) ~= "1234" then return false, #t, 4 end
  clear(t)
  if next(t) ~= nil or t[big] ~= nil or t[1LL] ~= nil then return false, "cleared", "empty" end
  t[big] = 1
  return t[big] == 1 and count(t) == 1, count(t), 1
end)

check("30 string.buffer", function()
  local buffer = require("string.buffer")
  local a, b, c = 9007199254740993LL, 0xffffffffffffffffULL, -9007199254740993LL
  local t = buffer.decode(buffer.encode({ [a] = "a", [b] = "b", [c] = "c", [3LL] = "d" }))
  if t[a] == "a" and t[b] == "b" and t[c] == "c" and t[3] == "d" and count(t) == 4 then return true end
  return false, count(t), 4
end)

check("31 decoded keys are normalized", function()
  -- {[5LL] = 1} and {[5LL] = 1, [5] = 2} as LuaJIT 2.1 writes them.
  local buffer = require("string.buffer")
  local five = "\16\5\0\0\0\0\0\0\0"
  local num = function(n) return "\7" .. ffi.string(ffi.new("double[1]", n), 8) end
  local ok, t = pcall(buffer.decode, "\9\1" .. five .. num(1))
  if not ok or t[5] ~= 1 or type(next(t)) ~= "number" then return false, tostring(t), 1 end
  local ok2, err = pcall(buffer.decode, "\9\2" .. five .. num(1) .. num(5) .. num(2))
  return not ok2 and err:find("duplicate table key", 1, true) ~= nil, err, "duplicate table key"
end)

check("32 a reference is a key by its current value", function()
  local a = ffi.new("int64_t[1]", 9007199254740993LL)
  local r = ffi.cast("int64_t &", a)
  local t = { [r] = 1 }
  a[0] = 9007199254740995LL
  local before, now = t[9007199254740993LL], t[r]
  a[0] = 7
  t[r] = 2
  return before == 1 and now == nil and t[7] == 2 and count(t) == 2, tostring(before) .. " " .. tostring(now), "1 nil"
end)

check("33 against a model", function()
  local seed = 42
  local function R(n) seed = seed * 16807 % 2147483647 return seed % n end
  local function key()
    local k = R(3) == 0 and R(40) - 20 + 0LL or two53 + 0LL + R(60)
    if R(2) == 0 then k = -k end
    if R(3) == 0 then k = ffi.cast("uint64_t", k) end
    if R(8) == 0 then k = tonumber(k) end
    return k
  end
  local function name(k)  -- Sign and digits.
    if type(k) == "number" then return ("%.0f"):format(k == 0 and 0 or k) end
    return (tostring(k):gsub("U?LL$", ""))
  end
  local t, m = {}, {}
  for i = 1, 20000 do
    local k = key()
    local n = name(k)
    if t[k] ~= m[n] or rawget(t, k) ~= m[n] then return false, tostring(t[k]) .. " for " .. tostring(k), tostring(m[n]) end
    if R(3) == 0 then t[k] = nil m[n] = nil else
      if R(2) == 0 then t[k] = i else rawset(t, k, i) end
      m[n] = i
    end
    if i % 1000 == 0 then
      if i % 3000 == 0 then collectgarbage() end
      local c = 0
      for k2, v in pairs(t) do
        c = c + 1
        if m[name(k2)] ~= v then return false, tostring(k2), tostring(v) end
      end
      if c ~= count(m) then return false, c, count(m) end
    end
  end
  return true
end)

if failed then os.exit(1) end
