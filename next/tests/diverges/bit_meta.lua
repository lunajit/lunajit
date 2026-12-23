-- Metamethods of the bit operators: __band, __bor, __bxor, __shl, __shr, __sar, __bnot.
local ffi = require("ffi")

local failed = false
local function check(name, got, want)
  if got ~= want then
    failed = true
    print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want))
  else
    print("ok " .. name)
  end
end
local function err(f, ...) return (select(2, pcall(f, ...)):gsub("^.-:%d+: ", "")) end
local function show(x) return type(x) == "table" and "obj" or tostring(x) end

local mt = {}
for op, name in pairs{ ["&"] = "band", ["|"] = "bor", ["~"] = "bxor", ["<<"] = "shl", [">>"] = "shr", ["~>>"] = "sar" } do
  mt["__" .. name] = function(...) return name .. "(" .. show((...)) .. "," .. show((select(2, ...))) .. ")" .. select("#", ...) end
end
local obj = setmetatable({}, mt)
for op, name in pairs{ ["&"] = "band", ["|"] = "bor", ["~"] = "bxor", ["<<"] = "shl", [">>"] = "shr", ["~>>"] = "sar" } do
  local function run(s) return assert(loadstring("local a, b = ... return " .. s:gsub("OP", op)))(obj, 7) end
  check("a " .. op .. " b", run"a OP b", name .. "(obj,7)2")
  check("a " .. op .. " 7", run"a OP 7", name .. "(obj,7)2")
  check("7 " .. op .. " a", run"7 OP a", name .. "(7,obj)2")
end

do
  mt.__bnot = function(x) return "bnot(" .. show(x) .. ")" end
  check("~a", ~obj, "bnot(obj)")
  check("right operand", 1 & obj, "band(1,obj)2")
  check("string operand", "x" | obj, "bor(x,obj)2")
  check("nil operand", obj << nil, "shl(obj,nil)2")
  check("64 bit operand", 1LL & obj, "band(1LL,obj)2")
  mt.__band = function() local i = debug.getinfo(1, "n") return i.namewhat .. " " .. i.name end
  check("name", obj & 1, "metamethod __band")
  mt.__band = function(_, x) return coroutine.yield(x) end
  local co = coroutine.wrap(function() return obj & 5, "end" end)
  check("yield", co(), 5)
  check("resume", select("#", co(1)), 2)
  check("no metamethod", err(function() local t = {} return t & 1 end), "attempt to perform arithmetic on local 't' (a table value)")
  check("no coercion of strings", err(function() return "1" & 1 end), "attempt to perform arithmetic on a string value")
  check("bit library", err(function() bit.band(obj, 1) end), "bad argument #1 to 'band' (number expected, got table)")
  local u = newproxy(true)
  getmetatable(u).__bxor = function() return "userdata" end
  check("userdata", u ~ 1, "userdata")
  check("numbers", (0xff & 0x0f) + (1 << 4) + (~0), 30)
  check("integers", (0xffffffffffLL & 0xf0f0f0f0f0LL) >> 4, 0xf0f0f0f0fLL)
  local T = ffi.metatype("struct { int om_x; }", { __band = function(x, y, z) return "ct" .. tostring(z) end, __bnot = function() return "ctnot" end })
  local s = T(1)
  check("ctype &", s & 1, "ctnil")
  check("ctype & right", 1LL & s, "ctnil")
  check("ctype ~", ~s, "ctnot")
  check("ctype pointer", ffi.new("struct { int om_x; } *") == nil and err(function() return ffi.new("int *") & 1 end), "cannot convert 'int *' to 'int64_t'")
  check("enum, bool and double", tostring(ffi.new("double", 6) & 3) .. tostring(ffi.new("int8_t", -1) & 3LL), "2LL3LL")
end

if failed then os.exit(1) end
