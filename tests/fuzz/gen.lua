-- Random program generator for differential tests of the VM.
--   luajit gen.lua <seed>                 print one program
--   luajit gen.lua <first> <count> <dir>  write <dir>/<seed>.lua for each seed
--   luajit gen.lua -stats <first> <count> print the mix of statement kinds
--
-- Programs are built by random composition: every statement and expression can
-- nest in every other one. Each program first draws its own weights, so some
-- have mostly calls, some hundreds of locals, some only coroutines, and so on.
-- Variables carry an expected type. Most operands fit the operation, so programs
-- get somewhere; a per-program share of them does not, to reach the slow paths.
--
-- Rules that keep programs comparable between two binaries:
--  - every loop and most functions count down a budget (T), so programs end;
--  - tables and functions are printed by content or name, addresses are masked;
--  - only arrays are traversed with pairs(), other traversals only count;
--  - no "#" on tables that may mix string keys with holes: LuaJIT's result
--    depends on string ids, which are random.

-- Prelude ---------------------------------------------------------------------
-- Each helper is short and separate, so that the reducer can remove it.

local PRELUDE = [==[
local B, N, G, M = @BUDGET@, {}, {}, {}
local function T() B = B - 1 if B < 0 then error("budget", 0) end end
local function Q(v, d)
  local t = type(v)
  if t == "number" then return v ~= v and "nan" or v == 0 and 1 / v < 0 and "-0" or ("%.14g"):format(v) end
  if t == "string" then
    v = v:gsub("0x%x+", "ADDR")
    return #v > 300 and ("%q"):format(v:sub(1, 300)) .. #v or ("%q"):format(v)
  end
  if t == "cdata" then return (tostring(v):gsub("0x%x+", "ADDR")) end
  if t ~= "table" then return t == "function" and N[v] or t == "thread" and "thread:" .. coroutine.status(v) or t == "userdata" and t or tostring(v):gsub(":.*", "") end
  if N[v] then return N[v] end
  if d and d > 1 then return "{..}" end
  local o = {}
  for k, x in next, v do o[#o + 1] = Q(k, 2) .. "=" .. Q(x, (d or 0) + 1) end
  table.sort(o)
  return (debug.getmetatable(v) and "obj{" or "{") .. table.concat(o, ",", 1, math.min(#o, 40)) .. "}"
end
-- Without hooks: the order of string keys is random, and so is what happens here.
local function F(v)
  local h, m, c = debug.gethook()
  debug.sethook()
  v = Q(v)
  if h then debug.sethook(h, m, c) end
  return v
end
local function P(...)
  local o = {...}
  for i = 1, select("#", ...) do o[i] = F(o[i]) end
  io.write(table.concat(o, " "), "\n")
end
local function A(n, x)
  local t = {}
  for i = 1, n do t[i] = x == nil and i or i % 3 == 0 and x or i * 1.5 end
  return t
end
local function S(v) return type(v) == "number" and v or type(v) == "string" and #v < 200 and v or type(v) end
local function I(v) v = type(v) == "number" and v % 7 or 3 return v >= 0 and v < 7 and math.floor(v) or 3 end
local function D(l)
  local i = debug.getinfo(l + 1, "nSluf")
  if not i then return P("no frame", l) end
  P("frame", i.name, i.namewhat, i.what, i.currentline, i.linedefined, i.lastlinedefined, i.nups, i.nparams, i.isvararg)
  local o = {}
  for k = 1, 250 do
    local n, v = debug.getlocal(l + 1, k)
    if not n then break end
    if n:sub(1, 1) ~= "(" then o[#o + 1] = n .. "=" .. F(v) else o[#o + 1] = n == "(*temporary)" and "" or n end
  end
  for k = -1, -9, -1 do
    local n, v = debug.getlocal(l + 1, k)
    if not n then break end
    o[#o + 1] = "..." .. "=" .. F(v)
  end
  for k = 1, i.nups do
    local n, v = debug.getupvalue(i.func, k)
    if #n > 1 then o[#o + 1] = "^" .. n .. "=" .. F(v) end
  end
  P(table.concat(o, " "):gsub("  +", " "))
end
local E = {}
local function H(e, l)
  if #E >= 400 then return end
  local i = debug.getinfo(2, "S")
  if e == "count" then l = debug.getinfo(2, "l").currentline end
  -- Skip events in the helpers.
  local c = i.what == "C" and debug.getinfo(3, "S") or i
  if c.linedefined == 0 or c.linedefined > @PLINES@ then E[#E + 1] = e:sub(1, 1) .. (l or i.linedefined) end
end
]==]

-- Random numbers --------------------------------------------------------------

local state = 1

local function rnd(n)  -- 1..n
  state = (state * 48271) % 2147483647
  return state % n + 1
end

local function chance(percent) return rnd(1000) <= percent * 10 end
local function pick(t) return t[rnd(#t)] end

local function weighted(names, weights, total)
  local r = rnd(1000000) / 1000000 * total
  for i = 1, #names do
    r = r - weights[i]
    if r <= 0 then return names[i] end
  end
  return names[#names]
end

-- Generator state -------------------------------------------------------------

local out, indent           -- lines and nesting depth
local vars, nvars           -- visible variables: name, type, function
local fn                    -- current function
local fuel                  -- statements left
local uid                   -- for unique names
local cfg                   -- this program's settings
local stats

local function emit(s)
  out[#out + 1] = (" "):rep(indent) .. s
end

-- Now and then break a line inside an expression, for line numbers.
local function nl()
  return cfg.breaks and chance(cfg.breaks) and "\n" or " "
end

local function newname(prefix)
  uid = uid + 1
  return prefix .. uid
end

local function declare(name, ty, sig)
  nvars = nvars + 1
  vars[nvars] = { name = name, ty = ty, fn = fn, sig = sig }
  fn.locals = fn.locals + 1
  if fn.locals > stats.maxlocals then stats.maxlocals = fn.locals end
  return name
end

local function room(n) return fn.locals + n < fn.maxlocals end

-- Leave a scope: forget the variables after position n.
local function leave(n)
  for i = nvars, n + 1, -1 do
    if vars[i].fn == fn then fn.locals = fn.locals - 1 end
    vars[i] = nil
  end
  nvars = n
end

-- Reading a variable of an outer function takes an upvalue in all functions in
-- between. There is a limit of 60; the helpers of the prelude need some.
local function reachable(v)
  local f = fn
  while f ~= v.fn do
    if not f.up[v] then
      if f.nup >= 40 then return false end
    end
    f = f.parent
  end
  f = fn
  while f ~= v.fn do
    if not f.up[v] then f.up[v] = true; f.nup = f.nup + 1 end
    f = f.parent
  end
  return true
end

local FITS = {  -- a variable of the second type can stand for the first
  num = { num = true, int = true },
  int = { int = true },
  mix = { num = true, int = true, nstr = true, obj = true, cd = true, mix = true },
  str = { str = true, nstr = true },
  tab = { tab = true, nt = true, obj = true },
}

local function getvar(ty)
  if nvars == 0 then return nil end
  local fits = FITS[ty]
  for _ = 1, 12 do
    local i = chance(60) and nvars - rnd(math.min(nvars, 12)) + 1 or rnd(nvars)
    local v = vars[i]
    if v.ty ~= "none" and (ty == "any" or v.ty == ty or fits and fits[v.ty]) and reachable(v) then return v end
  end
end

-- Expressions -----------------------------------------------------------------

local expr, call, args, func, block, statement, lasterror

local EDGE = { "-0.0", "(0/0)", "(1/0)", "(-1/0)", "2147483647", "-2147483648", "2147483648", "4294967296",
  "9007199254740992", "1e308", "5e-324", "1e15", "32767", "32768", "-32769", "65536" }
local TYPES = { "num", "num", "int", "nstr", "str", "bool", "nil", "tab", "nt", "obj", "fun", "cd", "mix" }

local function number()
  local r = rnd(10)
  if r <= 5 then return tostring(rnd(12) - 2) end
  if r <= 7 then return tostring((rnd(41) - 21) / 4) end
  if r == 8 then return tostring(rnd(600) - 300) end
  if r == 9 then return pick(EDGE) end
  return pick{ "0x10", "1e2", "0.1", "-7", "255", "256" }
end

local function literal(ty)
  if ty == "num" then return number()
  elseif ty == "int" then return tostring(chance(25) and -rnd(6) or rnd(9) - 1)
  elseif ty == "nstr" then return pick{ '"10"', '"0x10"', '" 5 "', '"-3"', '"1e2"', '"0"', '"2.5"' }
  elseif ty == "str" then return pick{ '"a"', '"abc"', '""', '"x y"', '"10"', '"\\0b"', '"zz%d"', "[[long\nstring]]", '"n"' }
  elseif ty == "bool" then return pick{ "true", "false" }
  elseif ty == "cd" then return pick{ "5LL", "-3LL", "0LL", "7ULL", "1LL", "-9223372036854775807LL", "18446744073709551615ULL" }
  elseif ty == "nil" then return "nil"
  end
  return "nil"
end

local ARITH = { "+", "-", "*", "/", "%", "^", "+", "-", "*" }
local BITOP = { "&", "|", "~", "<<", ">>", "~>>" }
local COMPARE = { "<", "<=", ">", ">=" }
local MATH = { "abs", "floor", "ceil", "sqrt", "sin", "exp", "deg", "log" }

local function anytype() return pick(TYPES) end

local function list(n, ty, d)
  local t = {}
  for i = 1, n do t[i] = expr(ty or anytype(), d) end
  return t
end

-- Something that produces several values in the last position of a list.
local function multi(d)
  local r = rnd(12)
  if fn.vararg and r <= 4 then return "..." end
  if r <= 6 then return "unpack(" .. expr("nt", d) .. (chance(30) and ", " .. (rnd(3) - 1) .. ", " .. rnd(9) or "") .. ")" end
  if r == 7 then return "select(" .. (rnd(5) - (chance(20) and 3 or 0)) .. ", " .. args(4, d) .. ")" end
  if r == 8 and fn.inco then return "coroutine.yield(" .. args(3, d) .. ")" end
  if r == 9 then return "unpack(A(" .. pick{ 0, 1, 2, 5, 20, 60, 150, 220, cfg.big } .. "))" end
  return call(d)
end

-- An argument list with up to n values, often with an open end.
function args(n, d)
  local t = list(rnd(n + 1) - 1, nil, d)
  if chance(cfg.multi) then t[#t + 1] = multi(d - 1) end
  return table.concat(t, "," .. nl())
end

-- Arguments for parameters of known types, sometimes too few or too many.
local function fitting(types, d)
  local t = {}
  for i = 1, #types do t[i] = expr(types[i], d) end
  if chance(cfg.wrong / 2) then
    if chance(50) then t[#t] = nil else t[#t + 1] = expr(anytype(), 0) end
  end
  if chance(cfg.multi / 2) then t[#t + 1] = multi(d - 1) end
  return table.concat(t, "," .. nl())
end

local function constructor(ty, d)
  local t = {}
  local n = pick{ 0, 1, 2, 3, 3, 4, 6, chance(5) and 60 or 2 }
  if ty == "nt" then
    for i = 1, n do t[i] = expr("num", d - 1) end
    if n > 0 and chance(cfg.multi) then t[#t + 1] = "unpack(A(" .. rnd(8) .. "))" end
  else
    for i = 1, n do
      local r = rnd(6)
      if r <= 2 then t[i] = pick{ "x", "y", "z", "n", "v" } .. " = " .. expr(anytype(), d - 1)
      elseif r == 3 then t[i] = "[" .. expr(pick{ "int", "str", "num" }, 0) .. " or 1] = " .. expr(anytype(), d - 1)
      else t[i] = expr(anytype(), d - 1) end
    end
    if chance(cfg.multi) then t[#t + 1] = multi(d - 1) end
  end
  return "{" .. table.concat(t, "," .. nl()) .. "}"
end

-- A call to a library function. "wrong" decides per argument.
local LIB = {
  { "math.floor", "num" }, { "math.ceil", "num" }, { "math.abs", "num" }, { "math.sqrt", "num" },
  { "math.fmod", "num num" }, { "math.pow", "num num" }, { "math.atan2", "num num" }, { "math.log", "num" },
  { "math.max", "num num num" }, { "math.min", "num num" }, { "math.modf", "num" }, { "math.frexp", "num" },
  { "math.ldexp", "num int" }, { "math.tan", "num" }, { "math.log10", "num" },
  { "string.byte", "str int int" }, { "string.byte", "str" }, { "string.sub", "str int int" }, { "string.sub", "str int" },
  { "string.len", "str" }, { "string.upper", "str" }, { "string.lower", "str" }, { "string.reverse", "str" },
  { "string.rep", "str small str" }, { "string.char", "int int int" }, { "string.char", "int" },
  { "string.find", "str str int" }, { "string.match", "str pat" }, { "string.gsub", "str pat str" },
  { "string.format", "fmt scalar scalar" },
  { "bit.band", "num num num" }, { "bit.bor", "num num" }, { "bit.bxor", "num num" }, { "bit.bnot", "num" },
  { "bit.tobit", "num" }, { "bit.lshift", "num int" }, { "bit.rshift", "num int" }, { "bit.arshift", "num int" },
  { "bit.rol", "num int" }, { "bit.ror", "num int" }, { "bit.bswap", "num" }, { "bit.tohex", "num int" },
  { "type", "any" }, { "tostring", "scalar" }, { "tonumber", "nstr" }, { "tonumber", "nstr int" }, { "tonumber", "any" },
  { "rawget", "tab str" }, { "rawset", "tab str any" }, { "rawequal", "any any" }, { "select", "int any any" },
  { "getmetatable", "any" }, { "assert", "bool str any" }, { "assert", "any" }, { "error", "any int" },
  { "ipairs", "nt" }, { "next", "array int" }, { "next", "array" }, { "unpack", "nt int int" }, { "table.concat", "nt str int" },
  { "table.insert", "nt num" }, { "table.insert", "nt small num" }, { "table.remove", "nt" }, { "table.remove", "nt small" },
  { "table.sort", "nt" }, { "table.maxn", "nt" }, { "coroutine.running", "" }, { "coroutine.status", "co" },
  { "coroutine.isyieldable", "" }, { "coroutine.resume", "co any any" }, { "coroutine.yield", "any any" },
  { "setmetatable", "newtab meta" }, { "debug.getmetatable", "any" }, { "collectgarbage", "gcopt small" },
  { "pcall", "fun any any" }, { "xpcall", "fun fun any" }, { "pcall", "any" }, { "xpcall", "any fun" },
}

local function libarg(ty, d)
  if ty == "small" then return "I(" .. expr("num", d) .. ")"
  elseif ty == "scalar" then return "S(" .. expr(anytype(), d) .. ")"
  elseif ty == "pat" then return pick{ '"%a"', '"."', '"(.)(.?)"', '"%d+"', '"^x"', '"()"', '"[ab]*"', '"%"', '"(%a"' }
  elseif ty == "fmt" then return pick{ '"%d %s"', '"%5.2f|%s"', '"%x"', '"%q %s"', '"%s"', '"%c%c"', '"%i %g"', '"%"', '"no"', '"%-5d|%05d"' }
  elseif ty == "array" then return "A(" .. rnd(5) - 1 .. ")"
  elseif ty == "co" then return chance(50) and "coroutine.create(" .. expr("fun", d) .. ")" or "coroutine.running()"
  elseif ty == "newtab" then return "{" .. expr("num", 0) .. "}"
  elseif ty == "meta" then return pick{ "nil", "M[1]", "M[2]", "{}", "{__metatable = 1}" }
  elseif ty == "gcopt" then return pick{ '"step"', '"step"', '"collect"', '"isrunning"', '"setpause"', '"bad"' }
  elseif ty == "any" then return expr(anytype(), d) end
  return expr(ty, d)
end

local function libcall(d)
  local f = pick(LIB)
  local name, sig = f[1], f[2]
  local t = {}
  for ty in sig:gmatch("%a+") do t[#t + 1] = libarg(ty, d - 1) end
  if name == "tostring" or name == "string.format" or name == "string.rep" or name == "collectgarbage"
     or name == "table.insert" or name == "table.remove" or name == "next" then
    -- Wrong arguments could print an address, show the order of string keys,
    -- take all memory or loop for long.
    if chance(cfg.wrong) then t[#t] = nil end
    if #t > 0 then t[#t] = "(" .. t[#t] .. ")" end
  elseif chance(cfg.wrong) then
    local r = rnd(4)
    if r == 1 then t[#t] = nil
    elseif r == 2 then t[#t + 1] = expr(anytype(), 0)
    elseif r == 3 and #t > 0 then t[rnd(#t)] = expr(anytype(), 0)
    else t[#t + 1] = multi(d - 1) end
  end
  if name == "collectgarbage" then return 'type(collectgarbage(' .. table.concat(t, ", ") .. "))" end
  if name == "getmetatable" or name == "debug.getmetatable" then return name .. "(" .. table.concat(t, ", ") .. ") ~= nil" end
  return name .. "(" .. table.concat(t, "," .. nl()) .. ")"
end

-- Any call. It may return any number of values.
function call(d)
  if d <= 0 then return "select(" .. rnd(3) .. ", " .. literal("num") .. ", " .. literal("str") .. ")" end
  local r = rnd(20)
  if r <= 7 then
    local v = getvar("fun")
    if v and v.sig then return v.name .. "(" .. fitting(v.sig, d - 1) .. ")" end
    return expr("fun", d - 1) .. "(" .. args(4, d - 1) .. ")"
  elseif r == 8 then return "pcall(" .. expr("fun", d - 1) .. (chance(70) and ", " .. args(3, d - 1) or "") .. ")"
  elseif r == 9 then
    local h = rnd(5)
    h = h == 1 and "debug.traceback" or h == 2 and "error" or h == 3 and "type" or expr("fun", d - 1)
    return "xpcall(" .. expr("fun", d - 1) .. ", " .. h .. (chance(60) and ", " .. args(3, d - 1) or "") .. ")"
  elseif r == 10 then return expr("obj", d - 1) .. "(" .. args(3, d - 1) .. ")"
  elseif r == 11 then return expr("obj", d - 1) .. ":m(" .. args(3, d - 1) .. ")"
  elseif r == 12 then return "coroutine.wrap(" .. expr("fun", d - 1) .. ")(" .. args(3, d - 1) .. ")"
  elseif r == 13 and fn.inco then return "coroutine.yield(" .. args(4, d - 1) .. ")"
  elseif r == 14 then
    local f, types = func({ typed = true }, d - 1)
    return "(" .. f .. ")(" .. fitting(types, d - 1) .. ")"
  elseif r == 15 then return pick{ '("abc")', '("x1y2")', expr("str", 0):gsub("^[^%a(].*", "(%0)") } .. pick{ ":len()", ":sub(2)", ":byte(1, -1)", ":rep(2)", ":upper()" }
  elseif r == 16 and #fn.escaped > 0 or r == 17 then return "(G[" .. rnd(6) .. "] or type)(" .. args(3, d - 1):gsub("^$", "1") .. ")"
  end
  return libcall(d)
end

-- An operand: like expr(), but often a constant, which selects other opcodes.
local function operand(ty, d)
  if chance(35) then return (literal(ty == "mix" and pick{ "num", "num", "nstr", "cd" } or ty)) end
  return expr(ty, d)
end

local function binary(a, op, b)
  return "(" .. a .. " " .. op .. nl() .. b .. ")"
end

function expr(ty, d)
  if chance(cfg.wrongtype) then ty = anytype() end
  if d <= 0 or chance(30) then
    if chance(cfg.usevar) then
      local v = getvar(ty)
      if v then return v.name end
    end
    if ty == "mix" then ty = pick{ "num", "num", "nstr", "obj", "cd" } end
    if ty == "tab" then return chance(50) and "{}" or "{x = " .. number() .. "}" end
    if ty == "nt" then return chance(50) and "{" .. number() .. ", " .. number() .. "}" or "A(" .. rnd(9) .. ")" end
    if ty == "obj" then return "setmetatable({v = " .. number() .. "}, M[" .. rnd(cfg.metas) .. "])" end
    if ty == "fun" then return pick{ "type", "select", "math.floor", "F", "tostring", "pcall", "rawequal", "unpack", "error" }:gsub("^tostring$", "S") .. "" end
    return literal(ty)
  end
  d = d - 1
  local r = rnd(16)
  if ty == "num" or ty == "int" and r <= 3 then
    if r <= 6 then
      local a = chance(cfg.mix) and "mix" or "num"
      return binary(operand(a, d), pick(ARITH), operand(chance(cfg.mix) and "mix" or "num", d))
    elseif r == 7 then return "-" .. expr("num", d):gsub("^%-", "0 -")
    elseif r == 8 then return "#" .. expr(pick{ "str", "nt" }, d)
    elseif r == 9 then return "(" .. operand("num", d) .. " " .. pick(BITOP) .. " " .. operand("num", d) .. ")"
    elseif r == 10 then return "math." .. pick(MATH) .. "(" .. expr("num", d) .. ")"
    elseif r == 11 then return "select('#', " .. args(3, d):gsub("^$", "nil") .. ")"
    elseif r == 12 then return "(" .. expr("bool", d) .. " and " .. expr("num", d) .. " or " .. expr("num", d) .. ")"
    elseif r == 13 then return "(" .. expr("bool", d) .. " ? " .. expr("num", d) .. " : " .. expr("num", d) .. ")"
    elseif r == 14 then return "(" .. expr("nt", d) .. ")[" .. operand("int", d) .. "]"
    elseif r == 15 then return "(tonumber(" .. expr(pick{ "nstr", "any" }, d) .. ") or " .. number() .. ")"
    else return "~" .. expr("num", d) end
  elseif ty == "int" then return pick{ "I(" .. expr("num", d) .. ")", "#" .. expr("nt", d), tostring(rnd(300)) }
  elseif ty == "mix" then
    return expr(pick{ "num", "num", "nstr", "obj", "cd" }, d)
  elseif ty == "str" then
    if r <= 6 then
      local t = {}
      for i = 1, pick{ 2, 2, 3, 4, 7 } do t[i] = expr(pick{ "str", "str", "int", "nstr" }, d) end
      return "(" .. table.concat(t, " .." .. nl()) .. ")"
    elseif r == 7 then return "type(" .. expr(anytype(), d) .. ")"
    elseif r == 8 then return "F(" .. expr(anytype(), d) .. ")"
    elseif r == 9 then return "(" .. expr("str", d) .. "):sub(" .. operand("int", d) .. ", " .. operand("int", d) .. ")"
    elseif r == 10 then return "(" .. expr("bool", d) .. " and " .. expr("str", d) .. " or " .. expr("str", d) .. ")"
    end
    return literal("str")
  elseif ty == "bool" then
    if r <= 5 then
      local t = pick{ "num", "num", "num", "str", "obj", "mix" }
      return binary(operand(t, d), pick(COMPARE), operand(t, d))
    elseif r <= 9 then
      local t, u = anytype(), anytype()
      if chance(60) then u = t end
      return binary(operand(t, d), pick{ "==", "~=" }, operand(u, d))
    elseif r == 10 then return "not " .. expr("any", d)
    elseif r <= 12 then return "(" .. expr("bool", d) .. pick{ " and ", " or " } .. expr("bool", d) .. ")"
    elseif r == 13 then return "(" .. expr("any", d) .. pick{ " == nil", " ~= nil", " == false", " == true", " ~= true" } .. ")"
    end
    return expr(chance(50) and "any" or "bool", 0)
  elseif ty == "tab" then
    if r <= 3 then return expr("obj", d) end
    return constructor("tab", d)
  elseif ty == "nt" then
    return constructor("nt", d)
  elseif ty == "obj" then
    return "setmetatable({v = " .. expr("num", d) .. "}, M[" .. rnd(cfg.metas) .. "])"
  elseif ty == "fun" then
    if fuel > 0 and r <= 8 then return "(" .. func(nil, d) .. ")" end
    return expr("fun", 0)
  elseif ty == "cd" then
    if r <= 6 then return binary(operand("cd", d), pick{ "+", "-", "*" }, operand(pick{ "cd", "int" }, d)) end
    return literal("cd")
  elseif ty == "any" then
    if r <= 5 then return call(d)
    elseif r <= 8 then return "(" .. expr("tab", d) .. ")" .. pick{ ".x", ".y", ".v", "[1]", "[2]", "[" .. expr("any", d) .. "]" }
    elseif r <= 10 then return "(" .. expr("any", d) .. " ?? " .. expr("any", d) .. ")"
    elseif r == 11 then return "(" .. expr("any", d) .. pick{ " and ", " or " } .. expr("any", d) .. ")" end
    return expr(anytype(), d)
  end
  return literal(ty)
end

-- Functions -------------------------------------------------------------------

-- A function: "function(params) body end". opts: inco (runs in a coroutine),
-- params (list of types), ret (type of the first result), head (nothing before
-- the parameters).
function func(opts, d)
  opts = opts or {}
  local outer, saveout, saveindent = fn, out, indent
  local first = nvars
  fn = { parent = outer, up = {}, nup = 0, locals = 0, vararg = chance(40), escaped = {},
    inco = opts.inco or outer.inco and chance(70), depth = outer.depth + 1, loop = 0,
    maxlocals = pick{ 20, 40, 100, 180 } }
  out, indent = {}, saveindent + 2
  local names = {}
  local types = opts.params
  if not types then
    types = {}
    for i = 1, pick{ 0, 1, 1, 2, 2, 3, 5 } do types[i] = opts.typed and anytype() or pick{ "any", "any", "any", "num" } end
  end
  for i = 1, #types do names[i] = declare(newname("p"), types[i]) end
  if fn.vararg then names[#names + 1] = "..." end
  if d <= 0 or fn.depth > 5 or fuel <= 0 then
    if chance(50) then emit("T()") end
    if fn.inco and chance(30) then emit("coroutine.yield(" .. args(2, 0) .. ")") end
  else
    if chance(cfg.pressure) then
      local n = pick{ 5, 10, 30, 60, 100, 170 }
      if room(n) then
        local t = {}
        for i = 1, n do t[i] = declare(newname("r"), "num") end
        emit("local " .. table.concat(t, ", ") .. " = " .. (chance(50) and "unpack(A(" .. n .. "))" or literal("num") .. ", " .. literal("num")))
      end
    end
    emit("T()")
    block(rnd(5), d)
  end
  if chance(85) then
    local r = rnd(10)
    if opts.ret then
      emit("return " .. expr(opts.ret, d) .. (chance(20) and ", " .. args(2, 0):gsub("^$", "1") or ""))
    elseif r <= 3 then emit("return " .. call(d))
    elseif r == 4 then emit("return")
    elseif r == 5 and fn.vararg then emit("return " .. pick{ "...", expr("num", 0) .. ", ...", "select(2, ...)" })
    else emit("return " .. args(4, d)) end
  end
  local body = table.concat(out, "\n")
  -- Without calls it cannot recurse, and needs no T().
  if not body:find("T()", 1, true) and body:find("(", 1, true) then body = (" "):rep(indent) .. "T()\n" .. body end
  leave(first)
  fn, out, indent = outer, saveout, saveindent
  return "function(" .. table.concat(names, ", ") .. ")\n" .. body .. "\n" .. (" "):rep(indent) .. "end", types
end

-- Statements ------------------------------------------------------------------

-- Emit up to n statements in their own scope.
function block(n, d)
  local first = nvars
  indent = indent + 2
  for _ = 1, n do
    if fuel <= 0 then break end
    if statement(d) then break end
  end
  indent = indent - 2
  leave(first)
end

local function loopbody(d)
  fn.loop = fn.loop + 1
  indent = indent + 2
  emit("T()")
  indent = indent - 2
  block(rnd(3), d - 1)
  fn.loop = fn.loop - 1
end

-- Print some of the variables, to notice values that changed by mistake.
local function show(n)
  local t = {}
  for i = 1, n do
    local v = getvar("any")
    if v then t[i] = v.name else break end
  end
  return "P(" .. table.concat({ rnd(99), unpack(t) }, ", ") .. ")"
end

-- An operation on unchecked operands, as statements that return its results.
local function bareop()
  local r = rnd(12)
  local a, b = pick{ "a", "a", "b", literal("num"), literal("str"), literal("nil") }, pick{ "b", "b", "a", literal("num"), literal("nstr"), '"k"' }
  if r <= 3 then return "return " .. binary(a, pick(ARITH), b)
  elseif r <= 5 then return "return " .. binary(a, pick(COMPARE), b)
  elseif r == 6 then return "return " .. binary(a, pick(BITOP), b)
  elseif r == 7 then return "return " .. pick{ "-a", "#a", "~a", "a.x", "a.x.y", "a[b]", "a[1]", "a[300]", "a:m()", "a.v:m(b)", "not a" }
  elseif r == 8 then return "return " .. binary(a, "..", b) .. pick{ "", " .. a", ' .. 1 .. "s"' }
  elseif r == 9 then return pick{ "a.x = b", "a[b] = 1", "a[1] = b", "a[200] = b", "a.x.y = b", "a[b] = nil", "a.x += b" } .. " return a"
  elseif r == 10 then return "return " .. pick{ "a(b)", "a.x(b)", "b:m(a)", "gg1(a)", "gg1.x", "a()()" }
  elseif r == 11 then return "for i = " .. a .. ", " .. b .. pick{ "", ", 1", ", b", ", -1" } .. " do T() end return 1"
  end
  return "return " .. binary(a, pick{ "==", "~=" }, b)
end

local STATEMENT = {}

STATEMENT["local"] = function(d)
  if not room(4) then return end
  local n = pick{ 1, 1, 1, 2, 3 }
  local names, types, vals = {}, {}, {}
  for i = 1, n do types[i] = anytype() end
  if chance(60) then
    for i = 1, n do vals[i] = expr(types[i], d) end
  else  -- Fewer or more values than names.
    vals = list(rnd(4) - 1, nil, d - 1)
    if chance(50) then vals[#vals + 1] = multi(d - 1) end
    for i = 1, n do types[i] = "any" end
  end
  for i = 1, n do names[i] = newname("a") end
  emit("local " .. table.concat(names, ", ") .. (#vals > 0 and " = " .. table.concat(vals, "," .. nl()) or ""))
  for i = 1, n do declare(names[i], types[i]) end
end

STATEMENT.pressure = function()
  local n = pick{ 3, 8, 20, 50, 120 }
  if not room(n) then return end
  local t = {}
  for i = 1, n do t[i] = newname("r") end
  emit("local " .. table.concat(t, ", ") .. " = " .. pick{ "1, 2, 3", "unpack(A(" .. n .. "))", '"s"', fn.vararg and "..." or "nil" })
  for i = 1, n do declare(t[i], "any") end
end

STATEMENT.assign = function(d)
  local v = getvar("any")
  if not v then return end
  local r = rnd(6)
  if r == 1 then
    local w = getvar("any")
    if w and w ~= v then
      emit(v.name .. ", " .. w.name .. " = " .. expr(w.ty, d) .. ", " .. expr(v.ty, d))
      return
    end
  elseif r == 2 and v.ty == "num" then
    emit(v.name .. pick{ " += ", " -= ", " *= ", " /= ", " %= ", " &= ", " <<= " } .. operand("num", d))
    return
  elseif r == 3 and v.ty ~= "fun" then
    v.ty = "any"
    emit(v.name .. " = " .. literal(pick{ "num", "str", "nil", "bool" }))
    return
  end
  emit(v.name .. " = " .. expr(v.ty, d))
end

STATEMENT.setfield = function(d)
  local v = getvar(pick{ "tab", "nt", "obj" })
  if not v then return end
  if v.ty == "nt" then
    emit(v.name .. "[" .. pick{ "#" .. v.name .. " + 1", tostring(rnd(3)), "I(" .. expr("num", 0) .. ") + 1" } .. "] = " .. expr("num", d))
  else
    emit(v.name .. pick{ ".x", ".y", ".v", "[" .. rnd(300) .. "]", "[" .. expr("str", d - 1) .. "]", "[" .. number() .. "]" } ..
      (chance(15) and " ..= " or " = ") .. expr(anytype(), d))
  end
end

STATEMENT.global = function(d)
  local g = "gg" .. rnd(4)
  if chance(50) then emit(g .. " = " .. expr(anytype(), d)) else emit("P(" .. g .. ", " .. expr("any", d) .. ")") end
end

STATEMENT.print = function(d)
  if chance(50) then emit(show(rnd(8))) else emit("P(" .. rnd(99) .. ", " .. args(4, d):gsub("^$", "0") .. ")") end
end

STATEMENT.call = function(d)
  local c = call(d)
  if c:sub(1, 1) == "(" or not c:find("%)$") then emit("P(" .. c .. ")") else emit(c) end
end

STATEMENT.pcall = function(d)
  local r = rnd(4)
  if r == 1 then
    local f, types = func({ typed = true }, d - 1)
    emit("P(pcall(" .. f .. ", " .. fitting(types, d - 1):gsub("^$", "1") .. "))")
  elseif r == 2 then
    emit("P(xpcall(" .. func(nil, d - 1) .. ", " .. pick{ "debug.traceback", "F", func({ params = { "any" } }, 0), "error", "nil" } .. ", " .. args(3, 0):gsub("^$", "1") .. "))")
  elseif r == 3 then emit("P(pcall(" .. call(d):gsub("%(", ", ", 1):gsub(", %)$", ")"):gsub("^, ", "type, ") .. ")")
  else emit("P(pcall(" .. expr("fun", d) .. "))") end
end

-- Operations on operands of any type, with the error text.
STATEMENT.bareop = function(d)
  local a, b = expr(anytype(), d - 1), expr(anytype(), d - 1)
  if chance(50) then
    emit("P(pcall(function(a, b) " .. bareop() .. " end, " .. a .. ", " .. b .. "))")
  else
    emit("P(pcall(function()")
    emit("  local a, b = " .. a .. ", " .. b)
    emit("  " .. (chance(40) and "local function f() " .. bareop() .. " end return f()" or bareop()))
    emit("end))")
  end
end

-- The same instructions with values of changing types.
STATEMENT.poly = function(d)
  if not room(12) then return end
  local first = nvars
  local t = list(3 + rnd(3), nil, 0)
  if chance(60) then for i = 1, #t do t[i] = expr(pick{ "num", "nstr", "obj", "cd", "num" }, 0) end end
  local i, v = newname("i"), newname("v")
  emit("for " .. i .. " = 1, " .. #t .. " do")
  declare(i, "int")
  declare(newname("h"), "none"); declare(newname("h"), "none"); declare(newname("h"), "none")
  emit("  local " .. v .. " = ({" .. table.concat(t, ", ") .. "})[" .. i .. "]")
  declare(v, chance(70) and "mix" or "any")
  if chance(50) then
    emit("  P(pcall(function(a, b) " .. bareop() .. " end, " .. v .. ", " .. expr("mix", 0) .. "))")
  end
  if chance(50) then emit("  P(" .. binary(v, pick(ARITH), operand("num", 0)) .. ")") end
  if chance(30) then emit("  P(" .. binary(operand("num", 0), pick(ARITH), v) .. ")") end
  if chance(40) then emit("  P(" .. v .. " == " .. operand("mix", 0) .. ", " .. v .. " ~= " .. v .. ")") end
  loopbody(d)
  emit("end")
  leave(first)
end

STATEMENT["if"] = function(d)
  emit("if " .. expr(chance(70) and "bool" or "any", d) .. " then")
  block(rnd(3), d - 1)
  if chance(20) then emit("elseif " .. expr("bool", d - 1) .. " then") block(rnd(2), d - 1) end
  if chance(50) then emit("else") block(rnd(3), d - 1) end
  emit("end")
end

STATEMENT.fornum = function(d)
  if not room(8) then return end
  local first = nvars
  local i = newname("i")
  local r = rnd(8)
  local head = r <= 4 and "1, " .. rnd(4) or r == 5 and rnd(4) .. ", 0, -1" or r == 6 and "0, 1, 0.25" or
    r == 7 and expr("num", d - 1) .. ", " .. expr("num", d - 1) .. ", " .. expr("num", 0) or expr("int", d - 1) .. ", " .. expr("num", d - 1)
  emit("for " .. i .. " = " .. head .. " do")
  for _ = 1, 3 do declare("", "none") end
  declare(i, "num")
  loopbody(d)
  emit("end")
  leave(first)
end

STATEMENT.forin = function(d)
  if not room(10) then return end
  local first = nvars
  local k, v = newname("k"), newname("v")
  local r = rnd(10)
  if r <= 3 then emit("for " .. k .. ", " .. v .. " in ipairs(" .. expr("nt", d - 1) .. ") do")
  elseif r <= 5 then emit("for " .. k .. ", " .. v .. " in " .. pick{ "pairs(", "next, (" } .. "A(" .. (rnd(6) - 1) .. pick{ "", ', "s"', ", false" } .. ")) do")
  elseif r == 6 then  -- Order is not known: only count.
    local n = newname("c")
    emit("local " .. n .. " = 0")
    declare(n, "num")
    emit("for _ in " .. pick{ "pairs", "next," } .. "(" .. constructor("tab", 1) .. ") do T() " .. n .. " = " .. n .. " + 1 end")
    return
  elseif r == 7 then emit("for " .. k .. ", " .. v .. " in coroutine.wrap(" .. func({ inco = true }, d - 1) .. ") do")
  elseif r == 8 then
    emit("for " .. k .. ", " .. v .. " in " .. func({ params = { "any", "any" } }, d - 1) .. ", " .. expr("any", 0) .. ", " .. expr("any", 0) .. " do")
  elseif r == 9 then emit("for " .. k .. ", " .. v .. " in setmetatable({}, {__call = function(_, s, c) T() c = (c or 0) + 1 if c < " .. rnd(5) .. " then return c, s end end}), " .. expr("any", 0) .. " do")
  else emit("for " .. k .. ", " .. v .. " in " .. args(3, d - 1):gsub("^$", "nil") .. " do") end
  for _ = 1, 3 do declare("", "none") end
  declare(k, "any")
  declare(v, "any")
  loopbody(d)
  emit("end")
  leave(first)
end

STATEMENT["while"] = function(d)
  if not room(3) then return end
  local n = declare(newname("w"), "none")
  emit("local " .. n .. " = 0")
  local limit = rnd(4)
  if chance(50) then
    emit("while " .. n .. " < " .. limit .. (chance(40) and " and " .. expr("any", d - 1) or "") .. " do")
    emit("  " .. n .. " = " .. n .. " + 1")
    loopbody(d)
    emit("end")
  else
    emit("repeat")
    emit("  " .. n .. " = " .. n .. " + 1")
    emit("  local x" .. n .. " = " .. n)
    local up = chance(50)
    if up then emit("  G[" .. rnd(6) .. "] = function() x" .. n .. " = x" .. n .. " + 1 return x" .. n .. " end") end
    fn.norepeatjump = (fn.norepeatjump or 0) + 1
    loopbody(d)
    fn.norepeatjump = fn.norepeatjump - 1
    emit("until x" .. n .. " >= " .. limit)
  end
end

STATEMENT["do"] = function(d)
  emit("do")
  block(rnd(4), d - 1)
  emit("end")
end

STATEMENT.jump = function()
  if fn.loop == 0 then return end
  if chance(30) then
    local l = newname("L")
    emit("do")
    emit("  if " .. expr("bool", 1) .. " then goto " .. l .. " end")
    block(1, 1)
    emit("  ::" .. l .. "::")
    emit("end")
    return
  end
  emit("if " .. expr("any", 1) .. " then " .. ((fn.norepeatjump or 0) > 0 and "break" or pick{ "break", "continue" }) .. " end")
end

STATEMENT["return"] = function(d)
  if fn.depth == 0 then return end
  emit("if " .. expr(pick{ "bool", "any" }, 1) .. " then return " .. (chance(40) and call(d) or args(4, d)) .. " end")
end

STATEMENT.error = function(d)
  if chance(60) then emit("if " .. expr("bool", 1) .. " then error(" .. pick{ '"e1"', "{x = 1}", "nil", "12", '"lvl", 2', '"lvl0", 0', expr("any", 1) } .. ") end")
  else emit("P(pcall(error, " .. args(3, d - 1):gsub("^$", "nil") .. "))") end
end

STATEMENT["function"] = function(d)
  if not room(2) then return end
  local name = newname("f")
  local f, types = func({ typed = true }, d)
  if chance(50) then
    emit("local function " .. name .. f:sub(9))
  else
    emit("local " .. name .. " = " .. f)
  end
  declare(name, "fun", types)
  if chance(50) then emit("N[" .. name .. '] = "' .. name .. '"') end
end

-- Closures over live variables that outlive the scope they are made in.
STATEMENT.escape = function(d)
  local n = rnd(6)
  local v = getvar("num")
  if chance(40) then
    v = getvar("any")
    if v then
      emit("G[" .. n .. "] = function(x, y) local o = " .. v.name .. " " .. v.name .. " = y or {x, " .. rnd(9) .. "} return o, x end")
    end
  elseif v and chance(70) then
    emit("G[" .. n .. "] = function(x) " .. v.name .. " = (tonumber(x) or 1) + " .. v.name .. " return " .. v.name .. (chance(30) and ", ..." or "") .. " end")
    if out[#out]:find(", %.%.%.") then out[#out] = out[#out]:gsub("function%(x%)", "function(x, ...)") end
  else
    emit("G[" .. n .. "] = " .. func(nil, d - 1))
  end
  if chance(30) and fn.depth > 0 then emit("if " .. expr("bool", 1) .. ' then error("esc") end') end
end

STATEMENT.escaped = function(d)
  emit("P(pcall(G[" .. rnd(6) .. "] or type, " .. args(3, d - 1):gsub("^$", "2") .. "))")
end

STATEMENT.coroutine = function(d)
  if not room(3) then return end
  local co = newname("co")
  local f = func({ inco = true }, d)
  if chance(75) then
    emit("local " .. co .. " = coroutine.create(" .. f .. ")")
    declare(co, "any")
    for _ = 1, rnd(4) do
      emit("P(coroutine.resume(" .. co .. (chance(70) and ", " .. args(3, 1):gsub("^$", "1") or "") .. "))")
      if chance(20) then statement(d - 1) end
      if chance(15) then emit('P((debug.traceback(' .. co .. ")))") end
    end
    emit("P(coroutine.status(" .. co .. "))")
  else
    emit("local " .. co .. " = coroutine.wrap(" .. f .. ")")
    declare(co, "fun")
    for _ = 1, rnd(4) do emit("P(pcall(" .. co .. ", " .. args(3, 1):gsub("^$", "1") .. "))") end
  end
end

STATEMENT.yield = function(d)
  if not fn.inco then return end
  local r = rnd(4)
  if r == 1 then emit("P(coroutine.yield(" .. args(4, d) .. "))")
  elseif r == 2 then emit("P(pcall(coroutine.yield, " .. args(3, d):gsub("^$", "1") .. "))")
  else emit("coroutine.yield(" .. args(3, d) .. ")") end
end

-- Metatables. The handlers are ordinary random functions.
local EVENTS = { "add", "sub", "mul", "div", "mod", "pow", "unm", "concat", "len", "eq", "lt", "le", "call",
  "index", "newindex", "band", "bor", "bnot", "shl", "tostring" }

STATEMENT.meta = function(d)
  local t = {}
  for i = 1, #EVENTS do
    if chance(45) then
      local e = EVENTS[i]
      local ret = (e == "eq" or e == "lt" or e == "le") and "any" or e == "tostring" and "str" or e == "concat" and "str" or "num"
      if (e == "index" or e == "newindex") and chance(40) then t[#t + 1] = "__" .. e .. " = " .. expr("tab", 1)
      else t[#t + 1] = "__" .. e .. " = " .. func({ params = { "any", "any" }, ret = ret }, fuel > 5 and chance(40) and d - 1 or 0) end
    end
  end
  emit("M[" .. rnd(cfg.metas) .. "] = {" .. table.concat(t, ",\n") .. "}")
end

STATEMENT.gc = function()
  emit(pick{ 'collectgarbage("step", ' .. rnd(200) .. ")", "collectgarbage()", 'collectgarbage("setpause", ' .. pick{ 1, 100, 200, 1000 } .. ")",
    'collectgarbage("setstepmul", ' .. pick{ 20, 100, 200, 5000 } .. ")", "for _ = 1, " .. rnd(60) .. " do local _ = {{}, {}, function() end} end",
    "newproxy(true)", "do local p = newproxy(true) getmetatable(p).__gc = function(x) local t = {1, 2, x} return #t end end" })
end

STATEMENT.info = function()
  local r = rnd(4)
  if r == 1 then emit("P((debug.traceback(" .. pick{ '"tb"', '"tb", 1', '"tb", 2', "nil", "5", '"tb", 0' } .. ")))")
  elseif r == 2 then emit("P(pcall(error, \"where\", " .. rnd(4) .. "))")
  else emit("D(" .. rnd(5) .. ")") end
end

STATEMENT.hook = function()
  if not cfg.hooks then return end
  if chance(25) then emit("debug.sethook()") return end
  emit("debug.sethook(H, " .. pick{ '"l"', '"c"', '"r"', '"cr"', '"crl"', '""' } .. (chance(60) and ", " .. pick{ 1, 2, 3, 7, 10, 50 } or "") .. ")")
end

STATEMENT.callback = function(d)
  local r = rnd(6)
  if r <= 2 then emit("P(pcall(table.sort, " .. expr("nt", 1) .. ", " .. func({ params = { "num", "num" }, ret = "bool" }, chance(30) and d - 1 or 0) .. "))")
  elseif r == 3 then
    local t = newname("t")
    if not room(2) then return end
    emit("local " .. t .. " = A(" .. rnd(12) .. ")")
    declare(t, "nt")
    emit("table.sort(" .. t .. ", function(a, b) return a > b end) P(" .. t .. ")")
  elseif r == 4 then emit("P(pcall(string.gsub, " .. expr("str", 1) .. ', "' .. pick{ ".", "%a", "(.)(.?)", "%d*" } .. '", ' .. func({ params = { "str", "str" }, ret = "any" }, d - 1) .. "))")
  elseif r == 5 then
    local n = rnd(4)
    emit("P(load(function() T() " .. (fn.inco and chance(20) and "coroutine.yield(1) " or "") .. "B = B - 1 local c = G.c or 0 G.c = c + 1 if c < " .. n .. ' then return c == 0 and "return 1" or " + 1" end end))')
    emit("G.c = nil")
  else emit("P(pcall(loadstring(" .. pick{ '"return ..."', '"local a, b = ... return b, a, select(2, ...)"', '"return 1 +"', '"error(...)"', '"return a.b"' } .. ") or type, " .. args(3, 1):gsub("^$", "1") .. "))") end
end

-- Recursion, with and without tail calls, to grow the stack.
STATEMENT.recurse = function(d)
  if not room(2) then return end
  local f = newname("f")
  if chance(10) then  -- Until the stack overflows. The depth must be the same.
    emit("local function " .. f .. "(n, ...) n[1] = n[1] + 1 " .. pick{ "return (" .. f .. "(n, ...))", "return 1 + " .. f .. "(n, n, ...)",
      "local a, b = " .. f .. "(n) return a", "return {" .. f .. "(n, ...)}" } .. " end")
    emit("if not N[1] then N[1] = 1 local n = {0} P(" .. pick{ "pcall(" .. f .. ", n", "xpcall(" .. f .. ", type, n", "coroutine.resume(coroutine.create(" .. f .. "), n" } ..
      ", " .. pick{ "1", "nil, 2", "unpack(A(200))" } .. ")) P(n[1]) end")
    return
  end
  local n = pick{ 3, 10, 40, 150, 700 }
  local body = expr("num", 1)
  local guard = " if not (n < 900) then T() end "
  if chance(40) then emit("local function " .. f .. "(n, ...) if n <= 0 then return " .. pick{ "...", "select('#', ...)", body } .. " end" .. guard .. "return " .. f .. "(n - 1, " .. pick{ "n, ...", "...", body } .. ") end")
    if n > 60 then n = 60 end
  else emit("local function " .. f .. "(n, ...) if n <= 0 then return " .. pick{ "0", "...", body, "error('deep')" } .. " end" .. guard .. "local x = n return " .. pick{ "x + (" .. f .. "(n - 1, ...) or 0)", "x, " .. f .. "(n - 1)", "(" .. f .. "(n - 1, x, x))" } .. " end")
    if n > 200 and out[#out]:find("x, f") then n = 200 end end
  declare(f, "fun")
  emit("P(pcall(" .. f .. ", " .. n .. (chance(50) and ", " .. args(3, 1):gsub("^$", "1") or "") .. "))")
end

STATEMENT.varargs = function(d)
  local r = rnd(5)
  if r == 1 then emit("P(select('#', " .. multi(d) .. "), " .. multi(d) .. ")")
  elseif r == 2 then emit("P({" .. args(3, 1):gsub("^$", "1") .. ", " .. multi(d) .. "})")
  elseif r == 3 then emit("P((" .. func(nil, 0) .. ")(" .. args(3, d) .. "))")
  elseif r == 4 then emit("P(select('#', unpack(A(" .. pick{ 10, 100, 240, 1000, cfg.big } .. "))))")
  else emit("P(" .. multi(d) .. ")") end
end

STATEMENT.ffi = function(d)
  if not cfg.ffi then return end
  -- Arrays only get valid indexes, there are no bounds checks.
  local c, op
  if chance(40) then
    c = pick{ 'ffi.new("int[4]", 1, 2, 3)', 'ffi.new("double[3]")' }
    op = pick{ "a[1] = b return a[1], a[0]", "return a[I(b) % 3]", "return a == b, a ~= nil", "return a.x", "return a()", "a.x = b", "return -a", "return a .. b", "return a < b" }
  else
    c = pick{ 'ffi.new("struct { int x; double v; }", ' .. number() .. ", 2)", "5LL", 'ffi.new("uint8_t", ' .. rnd(300) .. ")" }
    op = pick{ bareop(), bareop(), "a.x = b return a.x, a.v", "return tonumber(a) + b", "return a == b, a ~= nil" }
  end
  emit("P(pcall(function(a, b) " .. op .. " end, " .. c .. ", " .. expr("mix", 1) .. "))")
end

local KINDS = {  -- base weights
  { "local", 14 }, { "pressure", 1 }, { "assign", 9 }, { "setfield", 5 }, { "global", 3 }, { "print", 9 }, { "call", 6 },
  { "pcall", 7 }, { "bareop", 8 }, { "poly", 4 }, { "if", 6 }, { "fornum", 4 }, { "forin", 5 }, { "while", 3 }, { "do", 2 },
  { "jump", 3 }, { "return", 3 }, { "error", 3 }, { "function", 8 }, { "escape", 4 }, { "escaped", 4 }, { "coroutine", 6 },
  { "yield", 6 }, { "meta", 3 }, { "gc", 3 }, { "info", 3 }, { "hook", 3 }, { "callback", 3 }, { "recurse", 2 }, { "varargs", 4 },
  { "ffi", 1 },
}
local NAMES = {}
for i = 1, #KINDS do NAMES[i] = KINDS[i][1] end

function statement(d)
  if d <= 0 then d = 1 end
  local kind = weighted(NAMES, cfg.weights, cfg.total)
  if indent > 16 and not (kind == "local" or kind == "print" or kind == "assign" or kind == "yield") then kind = "print" end
  fuel = fuel - 1
  local before = #out
  if cfg.gcsteps and chance(cfg.gcsteps) then emit('collectgarbage("step", ' .. pick{ 0, 0, 0, 1, 10 } .. ")") end
  STATEMENT[kind](d)
  if #out > before then stats[kind] = (stats[kind] or 0) + 1 end
end

-- Programs --------------------------------------------------------------------

local SIMPLE = { "local", "local", "local", "function", "function", "pressure", "meta", "coroutine", "print", "hook", "gc",
  "escape", "escaped", "info", "global", "poly", "pcall", "bareop" }

local function program(seed)
  state = seed % 2147483646 + 1
  for _ = 1, 8 do rnd(10) end
  local weights, total = {}, 0
  for i = 1, #KINDS do
    weights[i] = KINDS[i][2] * pick{ 0, 0.5, 1, 1, 1, 2, 4 }
    total = total + weights[i]
  end
  cfg = { weights = weights, total = total,
    wrongtype = pick{ 0, 0.2, 0.5, 1, 4 }, wrong = pick{ 0, 5, 20, 50 }, mix = pick{ 0, 10, 40 },
    multi = pick{ 5, 20, 40 }, usevar = pick{ 50, 70, 85 }, breaks = pick{ false, 5, 20 },
    pressure = pick{ 0, 10, 40 }, hooks = chance(20), ffi = chance(30), metas = rnd(3), gcsteps = pick{ false, false, 10, 40 }, protect = pick{ 40, 60, 80 }, big = pick{ 250, 900, 3000, 7000 } }
  if cfg.hooks then
    for i = 1, #KINDS do if NAMES[i] == "hook" then total = total - weights[i]; weights[i] = 6; cfg.total = total + 6 end end
  end
  out, indent, vars, nvars, uid = {}, 0, {}, 0, 0
  fuel = pick{ 25, 50, 100, 180 }
  fn = { up = {}, nup = 0, locals = 12, maxlocals = 150, escaped = {}, depth = 0, loop = 0, vararg = true }
  if cfg.ffi then emit('local ffi = require("ffi")') end
  if chance(30) then emit('collectgarbage("setpause", ' .. pick{ 1, 100, 400 } .. ')') end
  if chance(cfg.gcsteps and 80 or 20) then emit('collectgarbage("setstepmul", ' .. pick{ 20, 20, 50, 1000 } .. ')') end
  if chance(cfg.pressure) then STATEMENT.pressure() end
  -- Metatables with all common operations, so that objects are usable.
  for i = 1, cfg.metas do
    emit("M[" .. i .. "] = {__index = function(t, k) return k end}")
    if chance(80) then
      emit("for _, e in ipairs{" .. '"add", "sub", "mul", "div", "mod", "pow", "unm", "len"' .. "} do")
      emit("  M[" .. i .. '"' .. '"] = nil')
      out[#out] = nil
      emit("  M[" .. i .. "][\"__\" .. e] = function(a, b) " .. pick{ "return 7", "return 7, 8", "T() return type(a) == \"table\" and rawget(a, \"v\") or 1", "return e", "return b" } .. " end")
      emit("end")
      emit("M[" .. i .. "].__concat = function(a, b) return " .. pick{ '"cat"', "type(a) .. type(b)", "1" } .. " end")
      emit("M[" .. i .. "].__lt = function(a, b) return " .. pick{ "true", "false", "nil", "1", "rawget(a, \"v\") == 1" } .. " end")
      emit("M[" .. i .. "].__le = " .. pick{ "nil", "function(a, b) return false end", "function() return 0, 1 end" })
      emit("M[" .. i .. "].__eq = function(a, b) return " .. pick{ "true", "false", "nil", "rawequal(a.v, b.v)" } .. " end")
      emit("M[" .. i .. "].__call = function(self, ...) return " .. pick{ "...", "select('#', ...)", "1, ...", "" } .. " end")
    end
    if chance(40) then STATEMENT.meta(1) end
  end
  emit("G[1] = function(...) return ... end")
  emit("do local n = 0 G[2] = function(x) n = n + 1 return n, x end end")
  while fuel > 0 do
    if chance(cfg.protect) then
      -- A protected part. Its error is part of the output.
      local f, types = func({ typed = true }, 4)
      emit("P(pcall(" .. f .. ", " .. fitting(types, 1):gsub("^$", "1") .. "))")
    elseif chance(85) then
      -- Unprotected, but simple: shared variables, functions and so on.
      local w = cfg.wrongtype
      cfg.wrongtype = 0
      fuel = fuel - 1
      STATEMENT[pick(SIMPLE)](1)
      cfg.wrongtype = w
    else
      statement(3)
    end
  end
  if chance(60) then for i = 1, 6 do emit("P(pcall(G[" .. i .. "] or type, 1))") end end
  if cfg.hooks then emit('debug.sethook() P(table.concat(E, " "))') end
  emit(show(8))
  if chance(10) then emit(pick{ 'error("end")', "error({})", "local x = nil + 1", "error()", "return 1, 2", "os.exit(3)" }) end
  local prelude = PRELUDE:gsub("@BUDGET@", cfg.hooks and 200 or pick{ 300, 1000, 3000 })
  local _, lines = prelude:gsub("\n", "\n")
  return (prelude:gsub("@PLINES@", lines)) .. table.concat(out, "\n") .. "\n"
end

-- Some combinations break a limit or a scope rule. Take the next variant then.
local function generate(seed)
  for try = 0, 50 do
    stats = { maxlocals = 0 }
    local s = program(seed * 64 + try)
    if loadstring(s) then return s end
    lasterror = select(2, loadstring(s))
  end
  error("no valid program for seed " .. seed .. ": " .. tostring(lasterror))
end

if arg[1] == "-stats" then
  local sum, programs, lines = {}, tonumber(arg[3]), 0
  local locals = {}
  for seed = tonumber(arg[2]), tonumber(arg[2]) + programs - 1 do
    local s = generate(seed)
    lines = lines + select(2, s:gsub("\n", ""))
    for k, v in pairs(stats) do if k ~= "maxlocals" then sum[k] = (sum[k] or 0) + v end end
    local b = stats.maxlocals <= 20 and "0-20" or stats.maxlocals <= 60 and "21-60" or stats.maxlocals <= 120 and "61-120" or "121-200"
    locals[b] = (locals[b] or 0) + 1
  end
  local total = 0
  for _, v in pairs(sum) do total = total + v end
  table.sort(NAMES, function(a, b) return (sum[a] or 0) > (sum[b] or 0) end)
  for _, k in ipairs(NAMES) do print(("%5.1f%%  %s"):format((sum[k] or 0) * 100 / total, k)) end
  print(("%.1f statements and %.0f lines per program"):format(total / programs, lines / programs))
  for _, k in ipairs{ "0-20", "21-60", "61-120", "121-200" } do print(("%5.1f%% of programs have a function with %s locals"):format((locals[k] or 0) * 100 / programs, k)) end
elseif arg[2] then
  for seed = tonumber(arg[1]), tonumber(arg[1]) + tonumber(arg[2]) - 1 do
    local f = assert(io.open(arg[3] .. "/" .. seed .. ".lua", "wb"))
    f:write(generate(seed))
    f:close()
  end
else
  io.write(generate(tonumber(arg[1])))
end
