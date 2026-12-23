-- Smoke test: fixed templates with random constants. See gen.lua for the real
-- program generator.
-- Usage: luajit templates.lua <seed>
-- Uses its own integer PRNG; never math.random.

local seed = tonumber(arg[1]) or 0
local state = (math.floor(seed) % 2147483646) + 1

local function rnd(n)
  if n == nil then n = 2147483647 end
  state = (state * 48271) % 2147483647
  return state % n
end

local function pick(t)
  return t[rnd(#t) + 1]
end

local function sub(tpl, vals)
  return (tpl:gsub("@([%w_]+)@", function(k)
    local v = vals[k]
    if v == nil then error("missing template key: " .. tostring(k)) end
    return tostring(v)
  end))
end

local EDGES = {
  "0", "-0.0", "(0/0)", "(1/0)", "(-1/0)",
  "2147483647", "-2147483648", "9007199254740992",
  "1e308", "5e-324", "3.5", "-2.25", "7", "-7", "1", "-1", "2", "10",
}
local NEGS = { "-1", "-2", "-3", "-7", "-2.5", "-2147483648" }
local POSS = { "1", "2", "3", "4", "5", "7", "1.5", "0x10" }
local SAFE_INTS = { "0", "1", "2", "3", "5", "7", "10", "-1", "-2", "-7", "2147483647", "-2147483648" }
local SMALL_VALS = { "0", "1", "2", "-1", "3.5", "-2.25", "7", "-7", "0x10", "1e2" }

local function q(s)
  return string.format("%q", s)
end

local PRELUDE = [==[
local ffi = require("ffi")
local bit = require("bit")

local function fmt(v)
  local t = type(v)
  if t == "number" then
    if v ~= v then return "nan" end
    if v == 0 and 1 / v < 0 then return "-0" end
    return string.format("%.17g", v)
  elseif t == "string" then
    return string.format("%q", v)
  elseif t == "boolean" or t == "nil" then
    return tostring(v)
  elseif t == "cdata" then
    local ok, s = pcall(tostring, v)
    if ok and type(s) == "string" then
      return (s:gsub("0x[%x]+", "ADDR"))
    end
    return "<cdata>"
  else
    return "<" .. t .. ">"
  end
end

local function pack(...)
  return {n = select("#", ...), ...}
end

local function run(tag, f)
  local r = pack(pcall(f))
  local parts = {tag, r[1] and "ok" or "err", tostring(r.n)}
  for i = 2, r.n do
    local v = r[i]
    if not r[1] and type(v) == "string" then
      v = v:gsub("0x[%x]+", "ADDR")
    end
    parts[#parts + 1] = fmt(v)
  end
  print(table.concat(parts, "\t"))
end

local function keyrepr(v)
  local t = type(v)
  if t == "number" then return "n:" .. fmt(v) end
  if t == "string" then return "s:" .. v end
  if t == "boolean" then return "b:" .. tostring(v) end
  if t == "nil" then return "nil" end
  return t .. ":" .. fmt(v)
end

local function sorted_pairs(t)
  local ks, out = {}, {}
  for k in pairs(t) do ks[#ks + 1] = k end
  table.sort(ks, function(a, b) return keyrepr(a) < keyrepr(b) end)
  for i = 1, #ks do
    local k = ks[i]
    out[#out + 1] = keyrepr(k) .. "=" .. fmt(t[k])
  end
  return table.concat(out, ",")
end

local function ipairs_dump(t)
  local out = {}
  for i, v in ipairs(t) do
    out[#out + 1] = tostring(i) .. "=" .. fmt(v)
  end
  return table.concat(out, ",")
end
]==]

local function tpl_logic_bits()
  local x = pick(SAFE_INTS)
  local y = pick(SAFE_INTS)
  local sh = pick({ "1", "4", "7", "31" })
  local a = pick(EDGES)
  local b = pick(EDGES)
  local c = pick(EDGES)
  return sub([[
local x = @X@
local y = @Y@
local sh = @SH@
local a = @A@
local b = @B@
local c = @C@
local n = not a
local t = a and b
local f = a or c
local u = b and a or c
local v = b or a and c
fuzz_probe_global = x
local g = fuzz_probe_global
local bw = ~x
local band = x & y
local bor = x | y
local bxor = x ~ y
local bshl = x << sh
local bshr = x >> sh
local bsar = x ~>> sh
return n, t, f, u, v, g, bw, band, bor, bxor, bshl, bshr, bsar,
  fuzz_probe_global, (a and b) or c, (a or b) and c,
  x == "str", x ~= "str", x == 10, x ~= 10
]], { X = x, Y = y, SH = sh, A = a, B = b, C = c })
end

local function tpl_arith()
  local a = pick(NEGS)
  local b = pick(POSS)
  local c = pick(EDGES)
  local k = pick({ "2", "3", "5", "7", "10" })
  return sub([[
local a = @A@
local b = @B@
local c = @C@
local d = a + c
local e = c + a
local f = c * a
local g = c - a
local h = c / a
return a + b, a - b, a * b, a / b, a % b, b % a, a ^ b, -a,
  d, e, f, g, h, a + @K@, @K@ + a, a - @K@, @K@ - a,
  a * @K@, @K@ * a, a / @K@, @K@ / a, @K@ % a, c + c, c == c, c < c
]], { A = a, B = b, C = c, K = k })
end

local function tpl_compare()
  return [[
local vals = {
  nil, false, true, 0, -0.0, (0/0), (1/0), (-1/0),
  2147483647, -2147483648, 9007199254740992, 1e308, 5e-324,
  "10", "2", "abc", {}, function() end,
  coroutine.create(function() end), newproxy(false), ffi.new("int64_t", 5), 123LL
}
local n = 22
local ops = {
  { name = "eq", f = function(a, b) return a == b end },
  { name = "ne", f = function(a, b) return a ~= b end },
  { name = "lt", f = function(a, b) return a < b end },
  { name = "le", f = function(a, b) return a <= b end },
  { name = "gt", f = function(a, b) return a > b end },
  { name = "ge", f = function(a, b) return a >= b end },
}
local summary = {}
for k = 1, #ops do
  local tc, fc, ec, th = 0, 0, 0, 0
  for i = 1, n do
    local a = vals[i]
    for j = 1, n do
      local b = vals[j]
      local ok, v = pcall(ops[k].f, a, b)
      if ok then
        if v then tc = tc + 1; th = (th + i * 31 + j * 17) % 1000003
        else fc = fc + 1 end
      else
        ec = ec + 1
      end
    end
  end
  summary[#summary + 1] = ops[k].name .. "=" .. tc .. "/" .. fc .. "/" .. ec .. "/" .. th
end
local nan = (0/0)
local nan_cmp = {
  nan < 0, 0 < nan, nan < nan, nan <= 0, 0 <= nan, nan <= nan,
  nan > 0, 0 > nan, nan > nan, nan >= 0, 0 >= nan, nan >= nan,
  "10" < "2", "abc" < "abd", 1 < 2, 2 < 1
}
return table.concat(summary, "|"),
  nan_cmp[1], nan_cmp[2], nan_cmp[3], nan_cmp[4],
  nan_cmp[5], nan_cmp[6], nan_cmp[7], nan_cmp[8],
  nan_cmp[9], nan_cmp[10], nan_cmp[11], nan_cmp[12],
  nan_cmp[13], nan_cmp[14], nan_cmp[15], nan_cmp[16]
]]
end

local function tpl_string_coerce()
  local s1 = pick({ '"10"', '" 10 "', '"3.5"', '"-7"', '"1e2"', '"0"', '"-0"' })
  local s2 = pick({ '"10"', '" 10 "', '"3.5"', '"-7"', '"1e2"', '"0"', '"-0"' })
  local n = pick({ "1", "2", "-3", "0.5" })
  local catvals = { "1", "2", "3", "4", "5", "\"a\"", "\"b\"", "\"-1\"", "1.5", "-2" }
  local ncat = 2 + rnd(7)  -- 2..8 values
  local catparts = {}
  for i = 1, ncat do catparts[i] = pick(catvals) end
  local cat = table.concat(catparts, " .. ")
  return sub([[
local s1 = @S1@
local s2 = @S2@
local cat = @CAT@
return s1 + 1, s1 * 2, s1 - @N@, s1 / 2, s2 + 1, s2 * 1,
  "10" + 1, "0x10" * 1, 1 .. 2, cat, #cat, s1 .. "-" .. s2,
  s1 == s2, #s1, #s2
]], { S1 = s1, S2 = s2, N = n, CAT = cat })
end

local function tpl_table_holes()
  local v1 = pick({ "1", "7", "3.5", '"v1"', "true", "false" })
  local v2 = pick({ "2", "9", "-4", '"v2"', "nil" })
  local v3 = pick({ "11", '"hash"', "5.5", "false" })
  local v4 = pick({ "0", '"hole"', "17" })
  return sub([[
local t = {
  [1] = @V1@, [3] = @V2@, [6] = @V3@, [9] = @V4@,
  [4] = nil, [7] = nil,
  x = @V1@, y = @V3@, ["key"] = "hash-value", z = nil
}
local seq = {1, 2, 3, 4, 5}
return sorted_pairs(t), #seq, ipairs_dump(seq),
  t[1], t[2], t[3], t.x, t.y, t.key, t[4], t[7]
]], { V1 = v1, V2 = v2, V3 = v3, V4 = v4 })
end

local function tpl_pairs_ipairs()
  local v1 = pick({ "1", "7", "3.5", '"v1"' })
  local v2 = pick({ "2", "9", '"v2"' })
  local v3 = pick({ "11", '"z3"', "false" })
  local s1 = pick({ "4", "8", "12" })
  local s2 = pick({ '"q"', "5", "false" })
  return sub([[
local t = {a = @V1@, b = @V2@, [1] = @S1@, [3] = @V3@, z = @S2@, [4] = nil}
local out = {}
for k, v in pairs(t) do out[#out + 1] = keyrepr(k) .. "=" .. fmt(v) end
table.sort(out)
local seq = {@S1@, @S2@, @V1@, @V2@}
local out2 = {}
for i, v in ipairs(seq) do out2[#out2 + 1] = tostring(i) .. "=" .. fmt(v) end
return table.concat(out, ","), table.concat(out2, ",")
]], { V1 = v1, V2 = v2, V3 = v3, S1 = s1, S2 = s2 })
end

local function tpl_for_loops()
  local st1 = 1 + rnd(5)
  local en1 = st1 + 1 + rnd(12)
  local step1 = 1 + rnd(3)
  local st2 = 6 + rnd(10)
  local en2 = 1 + rnd(st2 - 1)
  local step2 = -(1 + rnd(3))
  local en3 = 1 + rnd(5)
  local step3 = pick({ "0.5", "0.25" })
  local st4 = 1 + rnd(5)
  local en4 = st4 + rnd(8)
  return sub([[
local c1, s1 = 0, 0
for i = @ST1@, @EN1@, @STEP1@ do c1 = c1 + 1; s1 = s1 + i end
local c2, s2 = 0, 0
for i = @ST2@, @EN2@, @STEP2@ do c2 = c2 + 1; s2 = s2 + i end
local c3, s3 = 0, 0
for i = 1, 1 + @EN3@, @STEP3@ do c3 = c3 + 1; s3 = s3 + i end
local c4, s4 = 0, 0
for i = @ST4@, @EN4@, 1e9 do c4 = c4 + 1; s4 = s4 + i end
local c5, s5 = 0, 0
for i = 10, 1, -1e9 do c5 = c5 + 1; s5 = s5 + i end
return c1, s1, c2, s2, c3, s3, c4, s4, c5, s5
]], { ST1 = st1, EN1 = en1, STEP1 = step1, ST2 = st2, EN2 = en2, STEP2 = step2,
      EN3 = en3, STEP3 = step3, ST4 = st4, EN4 = en4 })
end

local function tpl_while_repeat()
  local lim1 = 3 + rnd(12)
  local lim2 = 3 + rnd(12)
  return sub([[
local i, s1 = 1, 0
while i <= @L1@ do s1 = s1 + i; i = i + 1 end
local j, s2 = 0, 0
repeat j = j + 1; s2 = s2 + j until j >= @L2@
local k, s3 = 0, 0
while true do k = k + 1; s3 = s3 + k; if k >= 5 then break end end
return i, s1, j, s2, k, s3
]], { L1 = lim1, L2 = lim2 })
end

local function tpl_closures()
  local n = 2 + rnd(6)
  return sub([[
local fns = {}
for i = 1, @N@ do
  local y = i * 10
  fns[i] = function(x) y = y + 1; return i, y, (x or 0) end
end
local out = {}
for i = 1, @N@ do
  local r = pack(fns[i](i))
  out[#out + 1] = fmt(r[1]) .. ":" .. fmt(r[2]) .. ":" .. fmt(r[3])
end
local uv_v, uv_s, uv_n, uv_p = 1, "a", 2.5, true
local function touch(x)
  uv_v = x
  uv_s = "uv-str"
  uv_n = 6.25
  uv_p = false
  return uv_v, uv_s, uv_n, uv_p
end
return fns[1](5), table.concat(out, ","), touch(4), touch(9)
]], { N = n })
end

local function tpl_varargs()
  local a = pick(SMALL_VALS)
  local b = pick({ '"v"', "2", "nil", "true" })
  local c = pick({ '"w"', "3", "false" })
  return sub([[
local function vf(a, ...)
  local n = select("#", ...)
  local x, y = select(1, ...)
  local last = nil
  if n > 0 then last = select(-1, ...) end
  return n, x, y, last, a, ...
end
local function call_vf(...)
  return vf(@A@, ...)
end
local function many() return 1, nil, "three", 4 end
local m1, m2, m3, m4 = many()
return vf(1), vf(1, "a", "b", nil), call_vf(@B@, @C@),
  select("#", 1, 2, 3), select(-2, 1, 2, 3), m1, m2, m3, m4
]], { A = a, B = b, C = c })
end

local function tpl_method_tail()
  local v = 3 + rnd(20)
  local x = 1 + rnd(9)
  local y = 1 + rnd(9)
  return sub([[
local obj = {v = @V@}
function obj:add(a, b) return self.v + a + b, self.v end
local function leaf(a, b) return a + b, a - b end
local function tail(a, b) return leaf(a, b) end
local function multi() return 1, nil, "three" end
local a, b, c = multi()
return obj:add(@X@, @Y@), obj.add(obj, @Y@, @X@), tail(@X@, @Y@),
  a, b, c, (function(...) return select("#", ...), ... end)(1, nil, 3)
]], { V = v, X = x, Y = y })
end

local function tpl_metamethods()
  return [[
local log = {}
local function note(x) log[#log + 1] = fmt(x); return x end
local mt = {}
mt.__index = function(t, k) note("index:" .. tostring(k)); return 42 end
mt.__newindex = function(t, k, v) note("newindex:" .. tostring(k) .. ":" .. fmt(v)); rawset(t, k, v) end
mt.__call = function(t, a, b) note("call"); return (a or 0) + (b or 0) end
mt.__add = function(a, b) note("add"); return 11 end
mt.__sub = function(a, b) note("sub"); return 12 end
mt.__mul = function(a, b) note("mul"); return 13 end
mt.__div = function(a, b) note("div"); return 14 end
mt.__mod = function(a, b) note("mod"); return 15 end
mt.__pow = function(a, b) note("pow"); return 16 end
mt.__unm = function(a) note("unm"); return 17 end
mt.__concat = function(a, b) note("concat"); return "cat" end
mt.__eq = function(a, b) note("eq"); return true end
mt.__lt = function(a, b) note("lt"); return true end
mt.__le = function(a, b) note("le"); return false end
mt.__tostring = function(t) note("tostring"); return "MT" end
mt.__metatable = "locked"
local obj = setmetatable({}, mt)
local obj2 = setmetatable({}, mt)
local out = {}
out[#out + 1] = fmt(obj.x)
obj.y = 5
out[#out + 1] = fmt(rawget(obj, "y"))
out[#out + 1] = fmt(obj(3, 4))
out[#out + 1] = fmt(obj + obj2)
out[#out + 1] = fmt(obj - obj2)
out[#out + 1] = fmt(obj * obj2)
out[#out + 1] = fmt(obj / obj2)
out[#out + 1] = fmt(obj % obj2)
out[#out + 1] = fmt(obj ^ obj2)
out[#out + 1] = fmt(-obj)
out[#out + 1] = fmt(obj .. obj2)
out[#out + 1] = fmt(obj == obj2)
out[#out + 1] = fmt(obj < obj2)
out[#out + 1] = fmt(obj <= obj2)
out[#out + 1] = fmt(tostring(obj))
out[#out + 1] = fmt(getmetatable(obj))
local p = newproxy(true)
local pmt = debug.getmetatable(p)
pmt.__len = function() note("len"); return 19 end
out[#out + 1] = fmt(#p)
return table.concat(log, "|"), table.concat(out, ",")
]]
end

local function tpl_meta_gc_mode()
  return [[
local count = 0
local p = newproxy(true)
local mt = debug.getmetatable(p)
mt.__gc = function() count = count + 1 end
p = nil
mt = nil
collectgarbage("collect")
local weak = setmetatable({}, {__mode = "v"})
local o = {}
weak[1] = o
local had = weak[1] ~= nil
o = nil
collectgarbage("collect")
collectgarbage("collect")
return count, had, weak[1] == nil
]]
end

local function tpl_pcall_types()
  return [[
local vals = {
  nil, false, true, 0, -0.0, 2.5, "str", {}, function() end,
  coroutine.create(function() end), newproxy(false), ffi.new("int64_t", -7),
  123LL, 456ULL
}
local out = {}
for i = 1, 14 do
  local v = vals[i]
  local r = pack(pcall(function() error(v) end))
  out[#out + 1] = fmt(r[1]) .. ":" .. fmt(r[2])
end
return table.concat(out, "|")
]]
end

local function tpl_coroutines()
  return [[
local co = coroutine.create(function(a, b)
  local c = coroutine.yield(a + b, a * b)
  return "done", c
end)
local r1 = pack(coroutine.resume(co, 3, 4))
local r2 = pack(coroutine.resume(co, "resume-val"))
local co2 = coroutine.create(function()
  local ok, e = pcall(function() coroutine.yield("pc-y") end)
  return ok, e
end)
local r3 = pack(coroutine.resume(co2))
local r4 = pack(coroutine.resume(co2))
local co3 = coroutine.create(function()
  local ok, e = pcall(function() error("co-err", 0) end)
  return ok, e
end)
local r5 = pack(coroutine.resume(co3))
local w = coroutine.wrap(function(x)
  local y = coroutine.yield(x + 1)
  return y * 2
end)
local w1 = w(5)
local w2 = w(6)
return r1.n, fmt(r1[1]), fmt(r1[2]), fmt(r1[3]),
  r2.n, fmt(r2[1]), fmt(r2[2]), fmt(r2[3]),
  r3.n, fmt(r3[1]), fmt(r3[2]),
  r4.n, fmt(r4[1]), fmt(r4[2]), fmt(r4[3]),
  r5.n, fmt(r5[1]), fmt(r5[2]), fmt(r5[3]),
  fmt(w1), fmt(w2), coroutine.status(co), coroutine.status(co3)
]]
end

local function tpl_string_funcs()
  local s = pick({ "AbCdEf0123", "luaJIT-Test_42", "hello world", "0123456789abc" })
  local pat = pick({ "%a+", "%d+", "[a-z]+", "l+", "%s" })
  local byte_end = 4
  local rep = 1 + rnd(4)
  local sub_a = 2
  local sub_b = 1 + rnd(5)
  return sub([[
local s = @S@
local b1, b2, b3 = string.byte(s, 1, @BE@)
local sub = string.sub(s, @SA@, -@SB@)
local ch = string.char(@C1@, @C2@, @C3@)
local rep = string.rep(sub, @REP@)
local fm = string.format("%d:%s:%.3f:%q", @NUM@, sub, @FVAL@, ch)
local f1, f2, f3 = string.find(s, @P1@)
local f4, f5 = string.find(s, @P2@, 2, true)
local g, gc = string.gsub(s, "([a-z])", function(x) return string.upper(x) end)
return b1, b2, b3, sub, ch, rep, fm, f1, f2, f3, f4, f5, g, gc,
  string.upper(s), string.lower(s)
]], {
    S = q(s), BE = byte_end, SA = sub_a, SB = sub_b,
    C1 = 65 + rnd(20), C2 = 70 + rnd(20), C3 = 75 + rnd(20),
    REP = rep, NUM = 10 + rnd(90), FVAL = (rnd(100) + 1) / 4,
    P1 = q(pat), P2 = q(pick({ "a", "b", "-", " ", "9" })),
  })
end

local function tpl_math_funcs()
  local x = pick(EDGES)
  local y = pick(EDGES)
  return sub([[
local x = @X@
local y = @Y@
local a, b = math.modf(x)
local m, e = math.frexp(x)
return math.abs(x), math.ceil(x), math.floor(x), math.sqrt(x),
  math.pow(x, 2), math.exp(x), math.log(x), math.log10(x),
  math.sin(x), math.cos(x), math.tan(x), math.asin(x),
  math.acos(x), math.atan(x), math.atan2(x, y), math.sinh(x),
  math.cosh(x), math.tanh(x), math.deg(x), math.rad(x),
  math.fmod(x, 3), a, b, m, e, math.ldexp(x, 2),
  math.max(x, y), math.min(x, y), math.huge, math.pi
]], { X = x, Y = y })
end

local function tpl_bit_funcs()
  local x = pick(SAFE_INTS)
  local y = pick(SAFE_INTS)
  local sh = pick({ "0", "1", "4", "7", "15", "31" })
  local digits = 1 + rnd(8)
  return sub([[
local x = @X@
local y = @Y@
return bit.tobit(x), bit.bnot(x), bit.band(x, y), bit.bor(x, y),
  bit.bxor(x, y), bit.lshift(x, @SH@), bit.rshift(x, @SH@),
  bit.arshift(x, @SH@), bit.rol(x, @SH@), bit.ror(x, @SH@),
  bit.bswap(x), bit.tohex(x, @D@), bit.tohex(y)
]], { X = x, Y = y, SH = sh, D = digits })
end

local function tpl_tostring_tonumber()
  return [[
local vals = {0, -0.0, 1, -1, 2147483647, -2147483648, 9007199254740992,
  0/0, 1/0, -1/0, 1e308, 5e-324}
local out = {}
for i = 1, 12 do
  out[#out + 1] = fmt(vals[i]) .. ":" .. string.gsub(tostring(vals[i]), "0x[%x]+", "ADDR")
end
local t = {}
local f = function() end
local th = coroutine.create(function() end)
local ts = string.gsub(tostring(t) .. "|" .. tostring(f) .. "|" .. tostring(th), "0x[%x]+", "ADDR")
return table.concat(out, "|"), ts,
  tonumber(" 10 "), tonumber(" 10 ", 10), tonumber(" 10", 10),
  tonumber("10", 2), tonumber("10", 8), tonumber("ff", 16),
  tonumber("z", 36), tonumber("0x10"), tonumber(" 0x10 "),
  tonumber("-7"), tonumber("+10"), tonumber(".5"), tonumber("1e3"),
  tonumber("bad"), tonumber(""), tonumber(nil), tonumber(true)
]]
end

local function tpl_table_funcs()
  local a = 1 + rnd(9)
  local b = 1 + rnd(9)
  local c = 1 + rnd(9)
  return sub([[
local t = {@A@, @B@, @C@, 4}
table.insert(t, 2, 9)
table.insert(t, 7)
local r1 = table.remove(t, 3)
local r2 = table.remove(t)
table.sort(t)
local asc = table.concat(t, ",")
table.sort(t, function(x, y) return x > y end)
local desc = table.concat(t, "|")
table.insert(t, 1, "front")
local r3 = table.remove(t, 1)
return #t, r1, r2, r3, asc, desc, table.concat(t, ",", 1, #t)
]], { A = a, B = b, C = c })
end

local function tpl_cdata()
  local il = pick({ "0LL", "1LL", "-1LL", "2147483647LL", "-2147483648LL",
                   "9223372036854775807LL", "0x7fffffffLL", "-7LL" })
  local il2 = pick({ "1LL", "2LL", "-3LL", "7LL", "11LL" })
  local ul = pick({ "0ULL", "1ULL", "123ULL", "9223372036854775808ULL",
                   "18446744073709551615ULL", "0xffffffffffffffffULL" })
  local ul2 = pick({ "1ULL", "3ULL", "7ULL", "10ULL" })
  return sub([[
local ai = @AI@
local bi = @BI@
local au = @AU@
local bu = @BU@
return ai + bi, ai - bi, ai * bi, ai / bi, ai % bi, -ai,
  ai < bi, ai <= bi, ai > bi, ai >= bi, ai == bi, ai ~= bi,
  au + bu, au - bu, au * bu, au / bu, au % bu,
  au < bu, au <= bu, au > bu, au >= bu, au == bu, au ~= bu,
  tostring(ai), tostring(au)
]], { AI = il, BI = il2, AU = ul, BU = ul2 })
end

local function tpl_recursion()
  local n1 = 1 + rnd(25)
  local n2 = 1 + rnd(12)
  local n3 = 1 + rnd(35)
  return sub([[
local function rec(n)
  if n <= 0 then return 0 end
  return 1 + rec(n - 1)
end
local function fib(n)
  if n < 2 then return n end
  return fib(n - 1) + fib(n - 2)
end
local function tail(n, acc)
  if n <= 0 then return acc end
  return tail(n - 1, acc + n)
end
return rec(@N1@), fib(@N2@), tail(@N3@, 0)
]], { N1 = n1, N2 = n2, N3 = n3 })
end

local function tpl_err_nil_index()
  local choice = rnd(3)
  if choice == 0 then return "local t = nil; return t.x\n" end
  if choice == 1 then return "local t = {}; return t.missing.x\n" end
  return "local t = nil; return t[1]\n"
end

local function tpl_err_error_value()
  local choices = {
    "nil", "true", "false", "42", "-3.5", '"err-string"',
    "{x = 1}", "function() end", "coroutine.create(function() end)",
    'newproxy(false)', 'ffi.new("int64_t", -7)', "123LL", "456ULL",
  }
  return "error(" .. pick(choices) .. ")\n"
end

local function tpl_err_bad_compare()
  local choices = {
    "return ({}) < 1\n",
    "return 1 < {}\n",
    'return "x" < 1\n',
    "return ({}).missing.x\n",
  }
  return pick(choices)
end

local function tpl_err_bad_arith()
  local choices = {
    "return nil + 1\n",
    'return "abc" + 1\n',
    "return #nil\n",
    "local x; return x()\n",
    "return (nil) .. 'x'\n",
  }
  return pick(choices)
end

local function tpl_for_negative_step()
  local start = 5 + rnd(15)
  local stop = 1 + rnd(start - 1)
  local step = -(1 + rnd(4))
  return sub([[
local count, sum = 0, 0
for i = @START@, @STOP@, @STEP@ do count = count + 1; sum = sum + i end
return count, sum
]], { START = start, STOP = stop, STEP = step })
end

local function tpl_nan_compare()
  return [[
local n = 0/0
return n < 0, 0 < n, n < n, n <= 0, 0 <= n, n <= n,
  n > 0, 0 > n, n > n, n >= 0, 0 >= n, n >= n,
  n == n, n ~= n, n == 0, n ~= 0
]]
end

local function tpl_negative_mod()
  local a = pick(NEGS)
  local b = pick(POSS)
  return sub([[
local a = @A@
local b = @B@
return a % b, b % a, (-7) % 3, 7 % (-3), (-7) % (-3), (-2.5) % 2
]], { A = a, B = b })
end

local function tpl_tonumber_space()
  return [[
return tonumber(" 10 "), tonumber(" 10 ", 10), tonumber(" 10", 10),
  tonumber("\t10\n"), tonumber("  -7  "), tonumber("  0x10  ")
]]
end

local templates = {
  { "arith", tpl_arith },
  { "logic_bits", tpl_logic_bits },
  { "compare", tpl_compare },
  { "string_coerce", tpl_string_coerce },
  { "table_holes", tpl_table_holes },
  { "pairs_ipairs", tpl_pairs_ipairs },
  { "for_loops", tpl_for_loops },
  { "while_repeat", tpl_while_repeat },
  { "closures", tpl_closures },
  { "varargs", tpl_varargs },
  { "method_tail", tpl_method_tail },
  { "metamethods", tpl_metamethods },
  { "meta_gc_mode", tpl_meta_gc_mode },
  { "pcall_types", tpl_pcall_types },
  { "coroutines", tpl_coroutines },
  { "string_funcs", tpl_string_funcs },
  { "math_funcs", tpl_math_funcs },
  { "bit_funcs", tpl_bit_funcs },
  { "tostring_tonumber", tpl_tostring_tonumber },
  { "table_funcs", tpl_table_funcs },
  { "cdata", tpl_cdata },
  { "recursion", tpl_recursion },
  { "for_negative_step", tpl_for_negative_step },
  { "nan_compare", tpl_nan_compare },
  { "negative_mod", tpl_negative_mod },
  { "tonumber_space", tpl_tonumber_space },
  { "err_nil_index", tpl_err_nil_index },
  { "err_error_value", tpl_err_error_value },
  { "err_bad_compare", tpl_err_bad_compare },
  { "err_bad_arith", tpl_err_bad_arith },
}

-- Shuffle group order deterministically.
for i = #templates, 2, -1 do
  local j = rnd(i) + 1
  templates[i], templates[j] = templates[j], templates[i]
end

local out = { PRELUDE }
for i, item in ipairs(templates) do
  local body = item[2]()
  out[#out + 1] = string.format('run("g%02d_%s", function()\n%s\nend)\n', i, item[1], body)
end
io.write(table.concat(out, "\n"), "\n")
