-- Fuzzer, for check.lua: check.lua <a> <b> fuzz.lua seed cases [valid|invalid]
-- Generates C declarations and types from a grammar, in "invalid" mode with
-- mutations. Cases share one C type table, so later cases see what earlier and
-- failed ones left behind. Run many seeds with few hundred cases each, see fuzz.sh.
-- With FUZZ_STATS set, prints how many cases passed the parser and all error
-- messages to stderr.
local ffi = require("ffi")
local M = dofile((arg[0]:match("^(.*)/[^/]*$") or ".") .. "/emit.lua")
local seed, cases, invalid = tonumber(arg[1]) or 1, tonumber(arg[2]) or 200, arg[3] == "invalid"
math.randomseed(seed * 2 + (invalid and 1 or 0))
for _ = 1, 10 do math.random() end
local random = math.random
local function chance(p) return random() < p end
local function pick(t) return #t > 0 and t[random(#t)] or nil end

local names = { type = {}, struct = {}, union = {}, enum = {}, const = {}, var = {}, func = {} }
local fields = { "a", "b", "x", "y1", "len" }
local pending, params, counter, forward = {}, {}, 0, {}
local KINDS = { "type", "struct", "union", "enum", "const", "var", "func" }

local function name(kind)
  local s
  if chance(0.03) and #names[kind] > 0 then
    s = pick(names[pick(KINDS)]) or pick(names[kind])   -- redeclare something
  else
    counter = counter + 1
    s = pick{ "n", "_t", "Foo", "g" } .. counter
  end
  pending[#pending + 1] = { kind, s }
  return s
end

local function known(kind)
  if #names[kind] == 0 then return end
  return pick(names[kind])
end

local expr, decl_type, abstract, struct_body

local function sp()
  if chance(0.93) then return " " end
  return pick{ "\n", "\t", "  ", " /* c */ ", " /* a\n * b **/", " // x\n", "\r\n", "\n\r", "\n\n",
    "\\\n", " \\\r\n ", "\f", "\v", "/**/", "\r", "/*\r\n\r*/" }
end

local function number()
  local r = random(12)
  if r <= 5 then return tostring(random(0, 20))
  elseif r == 6 then return ("0x%x"):format(random(0, 0xffff))
  elseif r == 7 then return ("0%o"):format(random(0, 4000))
  elseif r == 8 then return pick{ "0b101", "0B11", "'a'", "'\\n'", "'\\x7f'", "'\\377'", "'\\0'", "'\\''", "00", "0u", "0x0U" }
  elseif r == 9 then return pick{ "2147483647", "2147483648", "4294967295u", "0x80000000", "0xffffffff", "0x7FFFFFFFU", "037777777777", "1u", "65535" }
  elseif r == 10 and known("const") then return known("const")
  else return tostring(random(1, 64)) end
end

local BINARY = { "+", "-", "*", "/", "%", "<<", ">>", "&", "|", "^", "&&", "||", "==", "!=", "<", ">", "<=", ">=" }
function expr(depth)
  if chance(0.004) then  -- around the nesting limit of 20
    local n = random(15, 21)
    return ("("):rep(n) .. number() .. (")"):rep(n)
  end
  if depth <= 0 or chance(0.35) then return number() end
  local r = random(14)
  if r <= 6 then
    return expr(depth - 1) .. sp() .. pick(BINARY) .. sp() .. expr(depth - 1)
  elseif r == 7 then return "(" .. expr(depth - 1) .. ")"
  elseif r == 8 then return pick{ "-", "~", "!", "+", "- -" } .. expr(depth - 1)
  elseif r == 9 then return expr(depth - 1) .. " ? " .. expr(depth - 1) .. " : " .. expr(depth - 1)
  elseif r == 10 then return pick{ "sizeof", "__alignof__", "sizeof", "__alignof" } .. "(" .. abstract(depth - 1) .. ")"
  elseif r == 11 then return "(" .. pick{ "int", "unsigned", "char", "unsigned int", "short", "int32_t", "uint32_t" } .. ")" .. expr(depth - 1)
  elseif r == 12 then return "sizeof " .. pick{ '"abc"', '"a" "b\\n"', '""', "1", "(1)", "'a'" }
  elseif r == 13 then
    local s = known("struct")
    if not s then return number() end
    local p = "((struct " .. s .. " *)0)"
    return "sizeof(" .. pick{ p .. "->" .. pick(fields), "*" .. p, p .. "[0]." .. pick(fields), "&" .. p .. "->" .. pick(fields) } .. ")"
  else
    local v = known("var") or known("func")
    return v and pick{ "sizeof(" .. v .. ")", "sizeof(" .. v .. "[1])", "sizeof(*" .. v .. ")", "sizeof(&" .. v .. ")", "__alignof__(" .. v .. ")" } or number()
  end
end

local function size_expr()
  if chance(0.7) then return tostring(random(1, 9)) end
  if chance(0.5) then return "(" .. expr(2) .. ") & 15" end
  return expr(2)
end

local BASIC = { "int", "char", "unsigned", "unsigned int", "signed char", "unsigned char", "short",
  "unsigned short int", "long", "unsigned long", "long long", "long long int", "unsigned long long",
  "long unsigned int", "float", "double", "long double", "bool", "_Bool", "int8_t", "uint16_t", "int64_t",
  "size_t", "wchar_t", "__int64", "unsigned __int8", "__int128", "uint128_t", "double _Complex", "_Complex float",
  "complex", "signed", "short signed", "va_list", "int _Bool", "unsigned _Bool", "__int16", "long int long", "ptrdiff_t" }
local ATTRS = { "aligned(8)", "aligned", "__aligned__(16)", "packed", "__packed__", "mode(DI)", "mode(__V4SF__)",
  "mode(__QI__)", "mode(V16QI)", "mode(TI)", "mode(OI)", "vector_size(16)", "__vector_size__(8)", "vector_size(64)", "const",
  "noreturn", "format(printf, 1, 2)", "aligned(1), packed", "__mode__(SF)", "aligned(0)", "unused", "" }
local function attribute()
  if chance(0.1) then return pick{ "__declspec(align(16)) ", "__declspec(dllexport) ", "__declspec(noinline align(2)) " } end
  return pick{ "__attribute__((", "__attribute__((", "__attribute((" } .. pick(ATTRS) .. ")) "
end
local function qualifier()
  return pick{ "const ", "volatile ", "const ", "__const ", "const volatile ", "__restrict ", "__extension__ " }
end

-- Types for "$".
local PARAMTYPES = {}
for i, s in ipairs{ "int", "const char *", "float", "double[3]", "uint8_t", "const volatile short" } do
  PARAMTYPES[i] = ffi.typeof(s)
end

local function spec(depth)
  local s
  local r = random(20)
  if r <= 9 then s = pick(BASIC)
  elseif r <= 13 then s = known("type")
  elseif r <= 15 then s = known("struct") if s then s = "struct " .. s end
  elseif r == 16 then s = known("enum") if s then s = "enum " .. s end
  elseif r == 17 then s = known("union") if s then s = "union " .. s end
  elseif r == 18 and depth > 0 then s = struct_body(depth - 1, true)
  elseif r == 19 and #params < 3 then
    if chance(0.6) then
      params[#params + 1] = pick(PARAMTYPES)
      s = "$"
    end
  end
  s = s or pick(BASIC)
  if chance(0.15) then s = qualifier() .. s end
  if chance(0.05) then s = s .. " " .. qualifier() end
  if chance(0.04) then s = attribute() .. s end
  if chance(0.03) then s = s .. " " .. attribute() end
  return s
end

local function param_list(depth)
  local r = random(8)
  if r == 1 then return "" elseif r == 2 then return "void" end
  local t = {}
  for i = 1, random(3) do
    local s = decl_type(depth - 1, chance(0.6) and pick{ "p", "a", "s", "fmt" } or "", true)
    t[i] = chance(0.03) and "register " .. s or s
  end
  if chance(0.15) then t[#t + 1] = "..." end
  return table.concat(t, "," .. sp())
end

-- Wrap a name into a declarator.
local function declarator(s, depth, inparam)
  local last = nil
  for _ = 1, random(0, depth > 0 and 3 or 1) do
    local r = random(10)
    if r <= 6 then
      s = pick{ "*", "*", "*", "* ", "*const ", "* volatile ", "*__restrict ", "*__ptr32 " } .. s
      last = "*"
    elseif r <= 8 then
      if last == "*" then s = "(" .. s .. ")" end
      if last ~= "(" then
        s = s .. "[" .. (inparam and chance(0.5) and "" or size_expr()) .. "]"
        last = "["
      end
    elseif r == 9 and depth > 0 then
      if last == "*" then
        s = "(" .. pick{ "", "", "", "__stdcall ", "__cdecl ", "__attribute__((stdcall)) " } .. s .. ")"
        s = s .. "(" .. param_list(depth) .. ")"
        last = "("
      end
    elseif r == 10 and not last and chance(0.3) then
      s = pick{ "&", "&&" } .. s
      break
    end
  end
  return s
end

function decl_type(depth, nm, inparam)
  local s = spec(depth)  -- First, for the order of the parameters.
  local d = declarator(nm, depth, inparam)
  if inparam and nm == "" and chance(0.1) then d = d .. "[]" end
  return s .. (d ~= "" and sp() .. d or "")
end

function abstract(depth)
  return decl_type(depth, "")
end

local function bitfield()
  local t, n = unpack(pick{ { "int", 32 }, { "unsigned", 32 }, { "unsigned char", 8 }, { "short", 16 }, { "bool", 1 }, { "uint32_t", 32 }, { "signed char", 8 } })
  local s = t .. " "
  for i = 1, random(3) do
    if i > 1 then s = s .. ", " end
    if chance(0.12) then s = s .. ":" .. (chance(0.5) and 0 or random(n))
    else s = s .. "f" .. random(1000) .. ":" .. (chance(0.15) and n or random(n)) end
    if chance(0.05) then s = s .. " " .. attribute() end
  end
  return s
end

function struct_body(depth, anonymous)
  local kind = chance(0.7) and "struct" or "union"
  local s = kind .. " "
  if chance(0.06) then s = s .. attribute() end
  if not anonymous then
    local f = forward[1]
    if f and chance(0.5) then
      table.remove(forward, 1)
      s = f .. " "
    else
      s = s .. name(kind) .. " "
    end
  elseif chance(0.02) then
    s = s .. name(kind) .. " "
  end
  s = s .. "{" .. sp()
  for _ = 1, random(0, 5) do
    local r = random(20)
    local f
    if r <= 11 then
      f = decl_type(depth, pick(fields))
      if chance(0.1) then f = f .. ", " .. declarator(pick(fields), 0) end
      if chance(0.06) then f = f .. " " .. attribute() end
    elseif r <= 15 then f = bitfield()
    elseif r <= 17 and depth > 0 then f = struct_body(depth - 1, true)
    elseif r == 18 then f = "static const int " .. pick(fields) .. " = " .. expr(2)
    elseif r == 19 then f = "enum { E" .. random(100000) .. (chance(0.5) and " = " .. expr(1) or "") .. " }" .. (chance(0.3) and " e" or "")
    else f = decl_type(0, pick(fields)) end
    s = s .. f .. ";" .. sp()
  end
  if chance(0.05) then s = s .. "int last[" .. pick{ "", "?" } .. "];" end
  s = s .. "}"
  if chance(0.08) then s = s .. " " .. attribute() end
  return s
end

local function enum_body(anonymous)
  local s = "enum " .. (anonymous and "" or name("enum") .. " ") .. "{ "
  for i = 1, random(4) do
    if i > 1 then s = s .. "," .. sp() end
    s = s .. name("const")
    if chance(0.5) then s = s .. " = " .. expr(3) end
  end
  return s .. pick{ "", "," } .. " }"
end

local BODIES = { "{ }", "{ return 1.5e10L; }", "{ if (a) { b(); } else { c = 09; } }", "{ return \"}\"; }", "{ x = 'c'; /* } */ }" }
local function declaration()
  local r = random(25)
  if r <= 5 then
    local s = "typedef " .. decl_type(2, name("type"))
    if chance(0.12) then s = s .. ", " .. declarator(name("type"), 1) end
    if chance(0.05) then s = s .. " " .. attribute() end
    return s .. ";"
  elseif r <= 9 then
    local s = struct_body(2)
    if chance(0.3) then s = "typedef " .. s .. " " .. declarator(name("type"), 0) end
    return s .. ";"
  elseif r <= 11 then return enum_body(chance(0.4)) .. ";"
  elseif r <= 15 then
    local s = pick{ "", "", "extern ", "static ", "inline " } .. spec(1) .. " " .. pick{ "", "", "*", "__stdcall " } ..
      name("func") .. "(" .. param_list(2) .. ")"
    if chance(0.1) then s = s .. pick{ ' __asm__("_x" "y")', ' asm("z")', ' asm("a\\0b" "c")' } end
    if chance(0.1) then s = s .. " " .. attribute() end
    if chance(0.1) then return s .. " " .. pick(BODIES) end
    return s .. ";"
  elseif r <= 17 then
    return pick{ "", "extern " } .. decl_type(2, name("var")) .. (chance(0.1) and ' asm("v")' or "") .. ";"
  elseif r <= 19 then
    return "static const " .. pick{ "int", "unsigned char", "short", "char", "unsigned", "uint32_t", "bool", "int8_t" } ..
      " " .. name("const") .. " = " .. expr(3) .. ";"
  elseif r == 20 then
    local s = pick{ "struct ", "union " }
    s = s .. name(s:sub(1, -2))
    forward[#forward + 1] = s
    return s .. ";"
  elseif r == 21 then return "enum " .. name("enum") .. ";"
  elseif r == 22 then
    if chance(0.05) then return "\n" .. ("#pragma pack(push,2)\n"):rep(random(4, 7)) end
    return "\n#pragma pack(" .. pick{ "push", "pop", "push,1", "push, 2", "4", "", "pop,8", "0" } .. ")\n"
  elseif r == 23 then
    return pick{ "\n#line 7 \"x.h\"\n", "\n# 100 \"a.c\" 2 3\n", "\n#pragma once upon 1 time\n", "\n# 1\n", "\n#line 4000000000\n" }
  elseif r == 24 and #params < 3 then  -- A name given as a parameter may hide another one.
    params[#params + 1] = chance(0.03) and pick{ "int", "const", "__attribute__", "struct", "volatile" } or
      pick(names.type) or name("type")
    return pick{ "typedef int $;", "typedef char *$;", "struct $ { int a; };", "enum { $ };", "extern short $;" }
  else return ";" end
end

local TOKENS = { "(", ")", "{", "}", "[", "]", ";", ",", "*", "&", "&&", "=", ":", "?", "...", ".", "->", "#", "$", "$$", "$x",
  "int", "const", "struct", "union", "enum", "typedef", "static", "extern", "sizeof", "long", "void", "unsigned", "register",
  "auto", "inline", "__attribute__", "asm", "__declspec", "__ptr32", "foo", "1", "0", "0x", "08", "1.5", "1L", "1ul", "99999999999",
  "0x123456789", "'", '"', "'ab'", "''", '"s"', "@", "\\", "\0", "\1", "\127", "\200", "/*", "//", "*/", "\n", "||", "<<", "-", "/", "%",
  "#pragma pack(", "#line", "\\\n", "0b2", "'\\", "\"\\x", "!", "~", "`", "1e5", "0b", "0b1u", "0xfU", "12u3", "__stdcall" }

local function mutate(s)
  for _ = 1, random(1, 3) do
    local n = #s
    if n == 0 then return pick(TOKENS) end
    local p = random(n)
    local r = random(9)
    if r == 1 then s = s:sub(1, p - 1) .. s:sub(p + 1)
    elseif r == 2 then s = s:sub(1, p)
    elseif r <= 4 then s = s:sub(1, p) .. " " .. pick(TOKENS) .. " " .. s:sub(p + 1)
    elseif r == 5 then s = s:sub(1, p - 1) .. pick(TOKENS) .. s:sub(p)
    elseif r <= 7 then  -- replace, drop or double a word
      local a, b = s:find("[%w_]+", p)
      if not a then a, b = s:find("%S", 1) end
      if a then
        s = s:sub(1, a - 1) .. pick{ "", pick(TOKENS), pick(TOKENS), s:sub(a, b) .. " " .. s:sub(a, b) } .. s:sub(b + 1)
      end
    elseif r == 8 then
      local q = random(n)
      if p > q then p, q = q, p end
      if q - p < 40 then s = s:sub(1, p - 1) .. s:sub(q) end
    else
      local a, b = s:find("%p", p)
      if a then s = s:sub(1, a - 1) .. pick(TOKENS) .. s:sub(b + 1) end
    end
  end
  return s
end

local PARAMVALUES = { 5, -1, 3.7, 1e10, 0/0, "foo", "int", "a\0b", ffi.new("char", 1), true, {}, "" }
local passed, mutated, errors = 0, 0, {}
local seen = {}   -- type strings, to be repeated
local function run()
  for case = 1, cases do
    pending, params = {}, {}
    local multi = chance(0.7)
    local s
    if multi then
      local t = {}
      for i = 1, random(1, 4) do t[i] = declaration() end
      s = table.concat(t, sp())
      if chance(0.05) then s = s:gsub(";%s*$", "") end
    elseif #seen > 0 and chance(0.25) then
      s = pick(seen)
    else
      s = abstract(3)
      if #params == 0 then seen[#seen + 1] = s end
    end
    if #params == 0 and chance(0.03) then
      local k = random(3)
      s = s:gsub("%f[%w]%d%f[%W]", function() if k > 0 then k = k - 1 params[#params + 1] = 7 return "$" end end)
    end
    if invalid and chance(0.7) then  -- The others fill the tables.
      mutated = mutated + 1
      s = mutate(s)
      if chance(0.05) then params[#params + 1] = pick(PARAMVALUES) end
      if chance(0.02) then params[random(3)] = pick(PARAMVALUES) end
    end
    local err = M.check(s, multi, unpack(params, 1, table.maxn(params)))
    if chance(0.1) then
      local k = known(pick(KINDS))
      if k then M.lookup(k) end
    end
    if err then
      err = err:gsub(" near .*", ""):gsub("'[^<][^']*'", "'X'"):gsub(" at line .*", ""):gsub("%d+", "N")
      errors[err] = (errors[err] or 0) + 1
    else
      passed = passed + 1
      for _, p in ipairs(pending) do table.insert(names[p[1]], p[2]) end
    end
  end
end
run()
if os.getenv("FUZZ_STATS") then
  io.stderr:write(("cases %d mutated %d passed %d elements %d\n"):format(cases, mutated, passed, M.top()))
  for k, v in pairs(errors) do io.stderr:write("E\t", v, "\t", k, "\n") end
end
