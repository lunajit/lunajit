-- Named vararg parameter: function(a, ...name).
local failed = false
local function check(name, got, want)
  if got ~= want then
    failed = true
    print("FAIL " .. name .. ": got " .. tostring(got) .. ", want " .. tostring(want))
  else
    print("ok " .. name)
  end
end
local function show(t)
  local s = { "n=" .. tostring(t.n) }
  for i = 1, t.n do s[i + 1] = tostring(t[i]) end
  return table.concat(s, " ")
end
local function syntax(s) return (select(2, loadstring(s, "=x"))) end

-- The examples of the documentation.
do
  local out = {}
  local function f(a, b, ...va)
    out[#out + 1] = va.n
    for i = 1, va.n do out[#out + 1] = va[i] end
  end
  f("a", "b", "c", "d", "e")
  check("documented", table.concat(out, " "), "3 c d e")
  check("#va with nil", (|...va| -> #va)(nil, nil), 0)
  check("va.n with nil", (|...va| -> va.n)(nil, nil), 2)
end

local function f(a, b, ...va) return show(va) end
check("none", f(1, 2), "n=0")
check("less than the parameters", f(1), "n=0")
check("no arguments", f(), "n=0")
check("one", f(1, 2, 3), "n=1 3")
check("nil", f(1, 2, nil, 4, nil), "n=3 nil 4 nil")
check("only a vararg", (function(...x) return show(x) end)(1, 2), "n=2 1 2")
check("space before the name", (function(... x) return show(x) end)(1, 2), "n=2 1 2")
check("method", (function() local o = { s = "s" } function o:m(a, ...va) return self.s .. a .. show(va) end return o:m(1, 2, 3) end)(), "s1n=2 2 3")
check("short function", (|a, ...va| -> a .. show(va))(1, 2, 3), "1n=2 2 3")
check("short function with a block", (|...va| -> do return show(va) end)(1), "n=1 1")
check("... still works", (function(a, ...va) return select("#", ...) .. ({ ... })[2] .. va[2] end)(1, 2, 3), "233")
check("a new table for each call", (function() local g = |...va| -> va return g(1) ~= g(1) end)(), true)
check("a plain table", (function(...va) va[1] = "x" va.k = 1 return show(va) .. va.k .. (...) .. type(getmetatable(va)) end)(1), "n=1 x11nil")
check("other keys", (function(...va) return next(va, "n") end)(), nil)
check("upvalue", (function(...va) return function() return show(va) end end)(1, 2)(), "n=2 1 2")
check("locals after it", (function(a, ...va) local x, y = a, va.n return x + y end)(5, 6, 7), 7)
check("soft keyword", (function(...continue) return continue.n end)(1, 2), 2)
check("shadows a global", (function(...print) return print.n end)(1, 2), 2)
check("shadows a parameter", (function(a, ...a) return a.n end)(1, 2), 1)
check("nested", (function(...va) return (function(...vb) return va.n + vb.n end)(1, 2) end)(1, 2, 3), 5)
check("tail call", (function(...va) return select("#", unpack(va, 1, va.n)) end)(nil, nil, nil), 3)
check("yield", (function() local co = coroutine.wrap(function(...va) coroutine.yield(va.n) return show(va) end) co(1, 2) return co() end)(), "n=2 1 2")
check("pcall", select(2, pcall(function(...va) return show(va) end, 1, nil)), "n=2 1 nil")

do  -- Many arguments, and a stack which has to grow.
  local t = {}
  for i = 1, 7000 do t[i] = i end
  local function g(a, ...va) local s = 0 for i = 1, va.n do s += va[i] end return va.n .. " " .. s .. " " .. #va end
  check("7000 arguments", g(unpack(t)), "6999 24503499 6999")
  check("in a new coroutine", coroutine.wrap(function() return g(unpack(t)) end)(), "6999 24503499 6999")
  local function r(d, ...va) if d == 0 then return va.n end return r(d - 1, d, ...) + 0 end
  check("recursion", r(100), 100)
  local x
  for i = 1, 3000 do x = (function(...va) return va end)(i, {}, i) end
  collectgarbage()
  check("garbage", x[1] + x[3], 6000)
end

-- It's a const variable.
check("assignment", syntax("function f(...va) va = 1 end"), "x:1: attempt to assign to const variable 'va'")
check("compound assignment", syntax("function f(...va) va += 1 end"), "x:1: attempt to assign to const variable 'va'")
check("assignment as an upvalue", syntax("function f(...va) return function() va = 1 end end"), "x:1: attempt to assign to const variable 'va'")
check("new variable", syntax("function f(...va) local va end"), "x:1: attempt to re-declare const variable 'va'")
check("const outside", syntax("const va = 1 function f(...va) end"), "x:1: attempt to re-declare const variable 'va'")
check("field", syntax("function f(...va) va.x = 1 va[1] += 1 end"), nil)
check("after the function", syntax("local function f(...va) end local va = 1 va = 2"), nil)

-- Syntax errors.
check("must be last", syntax("function f(...va, b) end"), "x:1: ')' expected near ','")
check("two names", syntax("function f(...va vb) end"), "x:1: ')' expected near 'vb'")
check("keyword", syntax("function f(...end) end"), "x:1: ')' expected near 'end'")
check("string", syntax("function f(...'x') end"), "x:1: ')' expected near ''x''")
check("not an expression", syntax("local va = {} return ...va"), "x:1: '<eof>' expected near 'va'")
check("four dots", syntax("function f(....va) end"), "x:1: ')' expected near '.'")

-- Limits.
do
  local p = {}
  for i = 1, 199 do p[i] = "p" .. i end
  local src = "return function(" .. table.concat(p, ",") .. ", ...va) return va.n end"
  check("200 variables", assert(loadstring(src))()(unpack(p)), 0)
  p[200] = "p200"
  src = "return function(" .. table.concat(p, ",") .. ", ...va) return va.n end"
  check("201 variables", syntax(src), "x:1: function at line 1 has more than 200 local variables")
end

-- Debug library.
do
  local function g(a, ...va) return debug.getinfo(1, "u"), debug.getlocal(1, 2) end
  local i, name, value = g(1, 2, 3)
  check("getinfo", i.nparams .. " " .. tostring(i.isvararg), "1 true")
  check("getlocal", name .. " " .. show(value), "va n=2 2 3")
  local lines = {}
  local h = assert(loadstring("return function(a,\n...va)\nreturn va\nend", "=x"))()
  debug.sethook(function(_, l) if debug.getinfo(2, "S").source == "=x" then lines[#lines + 1] = l end end, "l")
  h(1)
  debug.sethook()
  check("lines", table.concat(lines, " "), "2 3")
end

-- Bytecode.
do
  local f = loadstring("return function(a, ...va) return va.n, va[1] end")
  for _, mode in ipairs{ "", "s" } do
    local s = string.dump(f, mode)
    check("version with mode '" .. mode .. "'", s:byte(4), 0x82)
    check("loaded with mode '" .. mode .. "'", table.concat({ loadstring(s)()(1, 2, 3) }, " "), "2 2")
  end
end

-- The garbage collector runs while the table is created.
do
  local pause, mul = collectgarbage("setpause", 0), collectgarbage("setstepmul", 10000)
  local bad
  for i = 1, 20000 do
    local t = (function(a, ...va) return va end)({}, { i }, "s" .. i)
    if t.n ~= 2 or t[1][1] ~= i or t[2] ~= "s" .. i then bad = i end
  end
  collectgarbage("setpause", pause) collectgarbage("setstepmul", mul)
  check("collector", bad, nil)
end

if failed then os.exit(1) end
