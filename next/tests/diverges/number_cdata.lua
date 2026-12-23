-- Scalar number cdata is accepted wherever a number is expected.
local ffi = require("ffi")
package.cpath = os.getenv("DIVERGES_MODDIR") .. "/?.so"
local capi = require("capi")

local failed = false
local function str(...)
  local t = {}
  for i = 1, select("#", ...) do
    local v = select(i, ...)
    t[i] = type(v) == "string" and v or type(v) .. ":" .. tostring(v)
  end
  return table.concat(t, " ")
end
local function check(name, got, want)
  if got ~= want then
    failed = true
    print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want))
  else
    print("ok " .. name)
  end
end
local loss = "64 bit integer cannot be converted to a number without loss"
local big, ubig = 9007199254740993LL, 0xffffffffffffffffULL
local new = ffi.new
ffi.cdef"typedef enum { NC_ONE = 1, NC_TWO } nc_enum; typedef struct { int x; } nc_struct;"

-- Every number argument: the results must be the same as for a plain number.
-- N() marks the arguments to convert. Tables from C() are copied for each call.
local T = { 10, 20, 30, 40, 50 }
local buffer = require("string.buffer")
local function call(f, args, conv, at)
  local a = {}
  for i = 1, args.n do
    local v = args[i]
    if type(v) == "table" and v.num then v = (at == nil or at == i) and conv(v.num) or v.num end
    if type(v) == "table" and v.copy then v = { unpack(v.copy) } end
    a[i] = v
  end
  return str(pcall(f, unpack(a, 1, args.n)))
end
local function N(n) return { num = n } end
local function C(t) return { copy = t } end
local function A(...) return { n = select("#", ...), ... } end
local function level(n) error("x", n) end
local funcs = {
  { "select", select, A(N(2), "a", "b", "c") },
  { "unpack", unpack, A(C(T), N(2), N(4)) },
  { "tonumber base", tonumber, A("ff", N(16)) },
  { "error level", level, A(N(1)) },
  { "getfenv", function(n) return getfenv(n) == _G end, A(N(1)) },
  { "setfenv", function(n) return setfenv(n, _G) ~= nil end, A(N(1)) },
  { "collectgarbage", function(n) return type(collectgarbage("step", n)) end, A(N(0)) },
  { "string.byte", string.byte, A("abcdef", N(2), N(3)) },
  { "string.byte 1", string.byte, A("abcdef", N(2)) },
  { "string.char", string.char, A(N(65), N(66)) },
  { "string.sub", string.sub, A("abcdef", N(2), N(-2)) },
  { "string.rep", string.rep, A("ab", N(3)) },
  { "string.rep sep", string.rep, A("ab", N(3), ",") },
  { "string.find", string.find, A("abcabc", "b", N(3)) },
  { "string.match", string.match, A("abcabc", "b.", N(3)) },
  { "string.gsub", string.gsub, A("aaaa", "a", "b", N(2)) },
  { "format d", string.format, A("%d %5d %i", N(3), N(-4), N(5)) },
  { "format u", string.format, A("%u %x %X %o", N(3), N(255), N(254), N(8)) },
  { "format g", string.format, A("%g %.3f %e %a", N(3), N(0.5), N(1e10), N(2)) },
  { "format c", string.format, A("%c", N(65)) },
  { "math.floor", math.floor, A(N(3)) }, { "math.ceil", math.ceil, A(N(-3)) },
  { "math.abs", math.abs, A(N(-3)) }, { "math.sqrt", math.sqrt, A(N(16)) },
  { "math.sin", math.sin, A(N(1)) }, { "math.cos", math.cos, A(N(1)) }, { "math.tan", math.tan, A(N(1)) },
  { "math.asin", math.asin, A(N(1)) }, { "math.acos", math.acos, A(N(1)) }, { "math.atan", math.atan, A(N(1)) },
  { "math.sinh", math.sinh, A(N(1)) }, { "math.cosh", math.cosh, A(N(1)) }, { "math.tanh", math.tanh, A(N(1)) },
  { "math.exp", math.exp, A(N(1)) }, { "math.log", math.log, A(N(8)) }, { "math.log 2", math.log, A(N(8), N(2)) },
  { "math.log10", math.log10, A(N(100)) },
  { "math.pow", math.pow, A(N(2), N(10)) }, { "math.fmod", math.fmod, A(N(7), N(4)) },
  { "math.atan2", math.atan2, A(N(1), N(2)) }, { "math.ldexp", math.ldexp, A(N(3), N(4)) },
  { "math.frexp", math.frexp, A(N(8)) }, { "math.modf", math.modf, A(N(3)) },
  { "math.min", math.min, A(N(3), N(2), N(5)) }, { "math.max", math.max, A(N(3), N(9), N(5)) },
  { "math.random", function(a, b) math.randomseed(1) return math.random(a), math.random(a, b) end, A(N(10), N(20)) },
  { "math.randomseed", function(n) math.randomseed(n) return math.random() end, A(N(7)) },
  { "table.concat", table.concat, A(C(T), ",", N(2), N(4)) },
  { "table.insert", function(t, i) table.insert(t, i, "x") return table.concat(t, ",") end, A(C(T), N(2)) },
  { "table.remove", function(t, i) return table.remove(t, i), #t end, A(C(T), N(2)) },
  { "table.move", function(t, ...) return table.concat(table.move(t, ...), ",") end, A(C(T), N(1), N(3), N(2)) },
  { "table.new", function(...) return type(require("table.new")(...)) end, A(N(3), N(4)) },
  { "os.date", os.date, A("!%Y-%m-%d", N(86400)) },
  { "os.difftime", os.difftime, A(N(10), N(4)) },
  { "os.time", function(y, m, d) return os.time{ year = y, month = m, day = d } end, A(N(2020), N(2), N(3)) },
  { "debug.getinfo", function(n) return debug.getinfo(n, "S").what end, A(N(1)) },
  { "debug.getlocal", function(l, n) return (debug.getlocal(l, n)) end, A(N(1), N(1)) },
  { "debug.getupvalue", debug.getupvalue, A(level, N(1)) },
  { "debug.traceback", function(n) return (debug.traceback("x", n):gsub(":%d+:", ":")) end, A(N(1)) },
  { "file:seek", function(n) local f = io.tmpfile() f:write("abcdef") local p = f:seek("set", n) local r = f:read(n) f:close() return p, r end, A(N(2)) },
  { "file:setvbuf", function(n) local f = io.tmpfile() local r = f:setvbuf("full", n) f:close() return r end, A(N(1024)) },
  { "buffer", function(n, m) local b = buffer.new(n) b:put("abcdefgh") b:skip(m) return b:get(m), b:tostring() end, A(N(64), N(2)) },
  { "buffer:putf", function(...) return buffer.new():putf("%d %g", ...):get() end, A(N(64), N(2)) },
  { "for", function(a, b, c) local r = "" for i = a, b, c do r = r .. type(i) .. i end return r end, A(N(1), N(7), N(3)) },
  { "for down", function(a, b, c) local r = "" for i = a, b, c do r = r .. type(i) .. i end return r end, A(N(3), N(1), N(-1)) },
  { "luaL_checknumber", capi.checknumber, A(N(3)) }, { "luaL_optnumber", capi.optnumber, A(N(3)) },
  { "luaL_checkinteger", capi.checkinteger, A(N(3)) }, { "luaL_optinteger", capi.optinteger, A(N(3)) },
}
local function boxes(n)
  local t = { double = n }
  if n % 1 == 0 then
    t.int64_t = n
    if n >= 0 then t.uint64_t = n end
    if n > -2^31 and n < 2^31 then t.int32_t = n end
    if n > 0 and n < 3 then t.nc_enum = n end
  end
  return t
end
for _, f in ipairs(funcs) do
  local name, fn, args = f[1], f[2], f[3]
  local want = call(fn, args, function(n) return n end)
  local bad
  for _, ct in ipairs{ "double", "int64_t", "uint64_t", "int32_t", "nc_enum" } do
    local function conv(n) return boxes(n)[ct] and new(ct, n) or n end
    for at = 0, args.n do
      local got = call(fn, args, conv, at > 0 and at or nil)
      if got ~= want then bad = bad or ct .. "@" .. at .. ": " .. got end
    end
  end
  check(name, bad or want, want)
  -- Integers without an exact number are an error for all of them.
  for i = 1, args.n do
    if type(args[i]) == "table" and args[i].num and not name:find("^format [du]") and not (name == "buffer:putf" and i == 1) and name ~= "os.time" then
      for _, b in ipairs{ big, ubig } do
        local got = call(fn, args, function() return b end, i)
        if not (got:find("boolean:false", 1, true) and (got:find(loss, 1, true) or name == "debug.getinfo" or (name == "buffer" or name == "file:seek" and i > 1) and got:find("number out of range", 1, true))) then
          check(name .. " argument " .. i .. " with " .. tostring(b), got, loss)
        end
      end
    end
  end
end

-- Exact messages.
local function err(f, ...) return (select(2, pcall(f, ...)):gsub("^.-:%d+: ", "")) end
check("argument number", err(function() string.rep("x", big) end), "bad argument #2 to 'rep' (" .. loss .. ")")
check("for start", err(function() for i = big, 1 do end end), loss)
check("for limit", err(function() for i = 1, ubig do end end), loss)
check("for step", err(function() for i = 1, 2, -big do end end), loss)
check("struct as a bound", err(function() for i = new("nc_struct"), 1 do end end), "'for' initial value must be a number")
for name, v in pairs{ struct = new("nc_struct"), pointer = ffi.cast("int *", 1), bool = new("bool", true), complex = new("complex", 1), ctype = ffi.typeof("int"), array = new("int[1]") } do
  check("no number: " .. name, err(function() math.floor(v) end), "bad argument #1 to 'floor' (number expected, got cdata)")
  check("no number in C: " .. name, err(capi.checknumber, v), "bad argument #1 to '?' (number expected, got cdata)")
  check("no number for lua_isnumber: " .. name, (capi.tonumbers(v)), false)
end

-- Unchanged.
check("type", type(5LL), "cdata")
check("tostring", tostring(5LL), "5LL")
check("tonumber", tonumber(5LL), 5)
check("tonumber may round", tonumber(big), 9007199254740992)
check("math.deg multiplies", type(math.deg(5LL)), "cdata")
check("format s", ("%s"):format(5LL), "5LL")
check("format d keeps all digits", ("%d"):format(big), "9007199254740993")
check("format x keeps all digits", ("%x"):format(ubig), "ffffffffffffffff")
check("bit functions keep 64 bits", tostring(bit.band(ubig, big)), "9007199254740993ULL")
check("arithmetic keeps 64 bits", tostring(big + 1), "9007199254740994LL")
check("no string", err(function() string.rep(5LL, 2) end), "bad argument #1 to 'rep' (string expected, got cdata)")
check("no concat", pcall(function() return 5LL .. "" end), false)
check("no reference to the variable", (function() local x = 3LL math.floor(x) return type(x) end)(), "cdata")
local seven = new("int64_t[1]", 7)
check("reference", math.floor(ffi.cast("int64_t &", seven)), 7)
check("loop variable", (function() for i = 1LL, 1 do return type(i) end end)(), "number")

-- Lua/C API.
check("API int64", str(capi.tonumbers(7LL)), "boolean:true number:7 number:7 number:1 number:7 number:7 number:1 cdata")
check("API double", str(capi.tonumbers(new("double", 7.5))), "boolean:true number:7.5 number:7.5 number:1 number:7 number:7 number:1 cdata")
check("API loss", str(capi.tonumbers(big)), "boolean:false number:0 number:0 number:0 number:0 number:0 number:0 cdata")
check("API string", str(capi.tonumbers("0x10")), "boolean:true number:16 number:16 number:1 number:16 number:16 number:1 string")
check("API nil", capi.optnumber(nil), 99)

if failed then os.exit(1) end
