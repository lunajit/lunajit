-- Floor division: a // b, a //= b and __idiv.
local ffi = require("ffi")

local failed, n = false, 0
local function check(name, got, want)
  if got ~= want then
    failed = true
    print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want))
  else
    print("ok " .. name)
  end
end
local function str(x)
  if x ~= x then return "nan" end
  return x == 0 and 1 / x < 0 and "-0" or ("%.17g"):format(x)
end
local function err(f, ...) return (select(2, pcall(f, ...)):gsub("^.-:%d+: ", "")) end
local function eval(s, ...) return assert(loadstring("local a, b, c = ... return " .. s))(...) end

check("documented", 7 // 2, 3)
check("documented, negative", -7 // 2, -4)

-- Same as math.floor(a / b), with every kind of operand and folded or not.
do
  local v = { 0, -0.0, 1, -1, 2, -2, 3, 7, -7, 0.1, -0.1, 0.5, 2.5, -2.5, 255, 256, 1e-20, -1e-20, 1e-310, -1e-310, 1e15 + 0.5,
    2^52 + 1, 2^53, -2^53, 1e300, -1e300, 1/0, -1/0, 0/0 }
  local bad, count = nil, 0
  for i, a in ipairs(v) do
    for j, b in ipairs(v) do
      local want = str(math.floor(a / b))
      local ka, kb = ("(%.17g)"):format(a), ("(%.17g)"):format(b)
      if a ~= a or a == 1/0 or a == -1/0 then ka = nil end
      if b ~= b or b == 1/0 or b == -1/0 then kb = nil end
      local got = { a // b, eval("a // b", a, b), kb and eval("a // " .. kb, a) or a // b, ka and eval(ka .. " // a", b) or a // b,
	ka and kb and eval(ka .. " // " .. kb) or a // b }
      local x = a
      x //= b
      got[#got + 1] = x
      for k = 1, #got do
	count = count + 1
	if str(got[k]) ~= want then bad = bad or ka .. " // " .. kb .. " variant " .. k .. ": " .. str(got[k]) .. ", want " .. want end
      end
    end
  end
  check(count .. " numbers", bad, nil)
end

-- Syntax.
local a, b, c, d = 100, 7, 3, 2
check("left associative", a // b // c, (a // b) // c)
check("with * and /", a // b * c / d % 5, (((a // b) * c) / d) % 5)
check("weaker than ^", a // c ^ d, a // (c ^ d))
check("weaker than unary", -a // b, (-a) // b)
check("stronger than +", a + b // c - d, a + (b // c) - d)
check("stronger than ..", a // b .. "x", "14x")
check("strings", "100" // "7", 14)
check("in a condition", (function() if a // b == 14 and a // b > 13 then return "yes" end end)(), "yes")
check("and, or, not", (a // b and not (a // b) or a // b), 14)
check("ternary", (a // b ? a // c : a // d), 33)
check("arguments", table.concat({ a // b, a // c, (function(...) return ... end)(a // d) }, " "), "14 33 50")
check("no comment", eval("8 // 2 // 2"), 2)
check("constant key", ({ [7 // 2] = "x" })[3], "x")
check("floats in for", (function() local r = 0 for i = 9 // 2, 13 // 2 do r += i end return r end)(), 15)
check("error for ///", select(2, loadstring("x = 1 /// 2", "=x")), "x:1: unexpected symbol near '/'")
check("error for / /", select(2, loadstring("x = 1 / / 2", "=x")), "x:1: unexpected symbol near '/'")
check("error for // =", select(2, loadstring("x // = 2", "=x")), "x:1: '=' expected near '//'")
check("error for a list", select(2, loadstring("x, y //= 2", "=x")), "x:1: '=' expected near '//'")

-- Assignment.
do
  local x, t = 17, { 17, f = 17, g = { h = 17 } }
  local calls = 0
  local function get() calls += 1 return t end
  x //= 3
  t[1] //= 3
  t.f //= 3
  get().g.h //= 3
  floordiv_global = 17
  floordiv_global //= 3
  local up = 17
  ;(function() up //= 3 end)()
  check("//= stores", table.concat({ x, t[1], t.f, t.g.h, floordiv_global, up }, " "), "5 5 5 5 5 5")
  check("//= evaluates once", calls, 1)
  local null
  null?.x //= calls()
  t?.f //= 2
  check("//= with ?.", t.f, 2)
  local y, z = 9, 2
  y, z = y // z, z // y
  check("parallel", y .. " " .. z, "4 0")
  y = y // z
  check("reuses the variable", y, 1/0)
end

-- 64 bit integers.
do
  local function i64(x, y) return tostring(x // y) end
  local min = ffi.cast("int64_t", 0x8000000000000000ULL)
  check("-7LL // 2LL", i64(-7LL, 2LL), "-4LL")
  check("7LL // -2LL", i64(7LL, -2LL), "-4LL")
  check("-7LL // -2LL", i64(-7LL, -2LL), "3LL")
  check("7LL // 2", i64(7LL, 2), "3LL")
  check("-8 // 4LL", i64(-8, 4LL), "-2LL")
  check("x // 0LL", i64(7LL, 0LL), tostring(min))
  check("0LL // 0LL", i64(0LL, 0LL), tostring(min))
  check("min // -1LL", i64(min, -1LL), tostring(min))
  check("min // 1", i64(min, 1), tostring(min))
  check("x // 0ULL", i64(7ULL, 0ULL), "9223372036854775808ULL")
  check("unsigned", i64(0xffffffffffffffffULL, 2), "9223372036854775807ULL")
  check("mixed", i64(-1LL, 2ULL), "9223372036854775807ULL")
  local bad
  for x = -20, 20 do
    for y = -5, 5 do
      if y ~= 0 and tonumber((x + 0LL) // y) ~= math.floor(x / y) then bad = x .. " // " .. y end
    end
  end
  check("against numbers", bad, nil)
  local x = -7LL
  x //= 2
  check("//=", x, -4LL)
  check("pointer", err(function() return ffi.new("int[1]") // 2 end), "attempt to perform arithmetic on 'int [1]' and 'number'")
end

-- Metamethods.
do
  local function show(x) return type(x) == "table" and "obj" or tostring(x) end
  local mt = {}
  mt.__idiv = function(...) return select("#", ...) .. show((...)) .. show((select(2, ...))) end
  local o, p = setmetatable({}, mt), setmetatable({}, mt)
  check("__idiv left", o // 2, "2obj2")
  check("__idiv right", 2 // o, "22obj")
  check("__idiv both", o // p, "2objobj")
  check("__idiv constant", eval("a // 1000.5", o), "2obj1000.5")
  check("__idiv nil", o // nil, "2objnil")
  mt.__idiv = function() return 2.5 end
  check("result isn't rounded", o // 1, 2.5)
  mt.__idiv = function() return "s", "t" end
  check("one result", select("#", o // 1), 1)
  mt.__idiv = function() end
  check("no result", o // 1, nil)
  mt.__idiv = nil
  mt.__div = function() return "div" end
  check("no __div", err(function() return o // 2 end), "attempt to perform arithmetic on upvalue 'o' (a table value)")
  check("__div", o / 2, "div")
  mt.__idiv = function(_, x) return coroutine.yield(x) end
  local co = coroutine.wrap(function() local r = o // 5 return r, "end" end)
  check("yield", co(), 5)
  check("resume", select("#", co(7.5)), 2)
  mt.__idiv = function() local i = debug.getinfo(1, "n") return i.namewhat .. " " .. i.name end
  check("name", o // 1, "metamethod __idiv")
  mt.__idiv = function() error("in idiv") end
  check("error", (select(2, pcall(function() return o // 1 end)):gsub("^.*:%d+: ", "")), "in idiv")
  local s = debug.getmetatable("")
  s.__idiv = function(x, y) return x .. "//" .. y end
  check("string metatable", "a" // "b", "a//b")
  check("numeric strings are numbers", "9" // "2", 4)
  s.__idiv = nil
  local T = ffi.metatype("struct { int x; }", { __idiv = function(x, y) return "ct" .. (type(x) == "number" and x or x.x) .. (type(y) == "number" and y or y.x) end })
  check("ctype left", T(5) // 6, "ct56")
  check("ctype right", 5 // T(6), "ct56")
end
check("error for nil", err(function() local q return q // 2 end), "attempt to perform arithmetic on local 'q' (a nil value)")
check("error for a field", err(function() local q = {} return 1 // q.x end), "attempt to perform arithmetic on field 'x' (a nil value)")
check("error for a string", err(function() return "x" // 2 end), "attempt to perform arithmetic on a string value")
check("line of an error", select(2, pcall(loadstring("local x\n\nreturn x //\n1", "=x"))), "x:4: attempt to perform arithmetic on local 'x' (a nil value)")

-- Hooks between the two instructions.
do
  local x, count = 0, 0
  debug.sethook(function() count = count + 1 collectgarbage("step") end, "", 1)
  for i = 1, 50 do x += (i * 7) // 3 end
  debug.sethook()
  local y = 0
  for i = 1, 50 do y = y + math.floor((i * 7) / 3) end
  check("count hook", x, y)
  check("hook ran", count > 100, true)
end

-- Bytecode.
do
  local f = loadstring("local a, b = ... a //= b return function() return a // 2 end, a // 3")
  for _, mode in ipairs{ "", "s", "d", "sd" } do
    local s = string.dump(f, mode)
    check("version with mode '" .. mode .. "'", s:byte(4), 0x82)
    local g, r = loadstring(s)(100, 3)
    check("loaded with mode '" .. mode .. "'", g() .. " " .. r, "16 11")
  end
  check("version of nested function", string.dump(loadstring("return function() return function(a) return a // 1 end end")):byte(4), 0x82)
  check("version without it", string.dump(loadstring("local a = ... return a / 1, 7 // 2")):byte(4), 2)
end

-- Tokens cut by a reader.
do
  local src = "local a = 77 a //= 5 return a // 2, 9 / 3"
  local bad
  for size = 1, #src do
    local p = 1 - size
    local x, y = assert(load(function() p += size return p <= #src and src:sub(p, p + size - 1) or nil end))()
    if x ~= 7 or y ~= 3 then bad = size end
  end
  check("source in pieces", bad, nil)
end

if failed then os.exit(1) end
