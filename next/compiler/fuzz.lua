-- Token mutations of corpus functions, and random programs from a grammar, for
-- check.lua: check.lua <a> <b> fuzz.lua [seed] [count] [filelist]
local check = dofile("emit.lua")
local seed, count = tonumber(arg[1] or 1), tonumber(arg[2] or 5000)
math.randomseed(seed)
local R = math.random
local function pick(t) return t[R(#t)] end
-- mutation
local pool = {}
for path in io.lines(arg[3] or "corpus.txt") do
  local s = io.open(path):read("*a")
  local lines = {}
  for l in (s .. "\n"):gmatch("(.-\n)") do lines[#lines + 1] = l end
  local i = 1
  while i <= #lines do
    local ind = lines[i]:match("^(%s*)local function") or lines[i]:match("^(%s*)function [%w.:]+%(") or lines[i]:match("^(%s*)for ") or lines[i]:match("^(%s*)if ")
    if ind then
      for j = i + 1, math.min(i + 60, #lines) do
        if lines[j]:match("^" .. ind .. "end") then pool[#pool + 1] = table.concat(lines, "", i, j); break end
      end
    end
    i = i + 1
  end
end
local extra = { "(", ")", "{", "}", "[", "]", ",", ";", "=", "==", "~=", "..", "...", "and", "or", "not", "-", "#", "end", "do", "then",
  "function", "function()", "local", "return", "break", "nil", "true", "1", "0", "-1", "3.5", "1e300", "300", "'s'", "\"q\\n\\65\\x41\\u{20ac}\"", "a", "b", "f()", "t[1]",
  "x.y", ":", ".", "if", "while", "repeat", "until", "for", "in", "else", "elseif", "[[l\n]]", "+", "*", "/", "%", "^", "<", ">=", "goto", "const", "continue", "pairs", "next", "\n", "--c\n", "--[[ x\n]]", "\r\n", "1.5e", "'abc", "[==[", "\\", "$", "@", "\1", "0x1F", "0b11", ".5",
  "&", "|", "~", "<<", ">>", "~>>", "&&", "||", "!", "!=", "?", "?.", "??", "->", "::", "+=", "-=", "..=", "~=", "|=", "&=", "<<=", "~>", "x ->", "|a| ->", "|| ->",
  "const", "continue", "goto x", "::x::", "const q = 1", "1_000", "5LL", "0xffULL", "2i", "1e5LL", "\n# 10\n", "\n# 7 \"f.lua\"\n", "\n#", "\n\n\n", "[[\n\n]]", "'a\\z\n b'", "? 1 :", "?? 2", "?.x", ";;" }
local function tokens(s)
  local t, p = {}, 1
  while p <= #s do
    local m = s:match("^[%w_]+", p) or s:match("^%s+", p) or s:match("^%-%-[^\n]*", p) or s:match('^"[^"\n]*"', p) or s:match("^[=~<>!+*/%-|&]=", p) or s:match("^%?[?.]", p) or s:match("^%.+", p) or s:sub(p, p)
    t[#t + 1] = m; p = p + #m
  end
  return t
end
local function mutate()
  local t = tokens(pick(pool))
  for _ = 1, R(4) == 1 and 3 or 1 do
    local r, i = R(6), R(#t)
    if r == 1 then t[i] = ""
    elseif r == 2 then t[i] = " " .. pick(extra) .. " "
    elseif r == 3 then t[i] = t[i] .. " " .. pick(extra) .. " "
    elseif r == 4 then local j = R(#t); t[i], t[j] = t[j], t[i]
    elseif r == 5 then t[i] = t[i] .. " " .. t[R(#t)] .. " "
    else local o = tokens(pick(pool)); t[i] = " " .. o[R(#o)] .. " " end
  end
  return table.concat(t)
end
-- generation
local consts = { "K1", "K2", "K3", "K4", "K5" }
local names = { "K1", "const", "continue", "a", "b", "c", "d", "e", "self", "pairs", "next", "goto", "x1", "print" }
local nums = { "0", "1", "2", "255", "256", "-1", "32767", "32768", "-32768", "-32769", "65535", "2147483647", "2147483648", "-2147483648", "-2147483649", "4294967296",
  "0.5", "1e10", "1e400", "4.9e-324", "2.2250738585072014e-308", "0x7fffffffffffffff", "1e-400", "0x.8p1", "3.14159", "9007199254740993", "0.1", "-0.0", "1e308",
  "1_0", "0x_ff", "0xffff_ffff", "7LL", "0x8000000000000000LL", "18446744073709551615ULL", "0b101ull", "3i", "0.5i", "1e400i", "5llu", "-4294967296LL", "-0i" }
local expr, blk, short
local function var() return pick(names) end
local depth = 0
local function args(n) local t = {} for i = 1, R(0, n) do t[i] = expr() end return table.concat(t, ",") end
local function tab()
  local t = {}
  for i = 1, pick{0, 1, 2, 3, 5, 9, R(20)} do
    local r = R(12)
    if r <= 4 then t[i] = expr()
    elseif r == 5 then t[i] = pick(nums)
    elseif r == 6 then t[i] = var() .. "=" .. expr()
    elseif r == 7 then t[i] = var() .. "=" .. pick{"nil", "1", "'x'", "true", "false"}
    elseif r == 8 then t[i] = "[" .. R(0, 20) .. "]=" .. pick{"1", "'v'", "true", "2.5", "false", "nil"}
    elseif r == 9 then t[i] = "[" .. pick{"true", "false", "'k'", "1.5", "-3", "-7.25", "1e20", "400", "2^31"} .. "]=" .. pick{"1", "'v'", "nil", expr()}
    elseif r == 10 then t[i] = "[" .. expr() .. "]=" .. expr()
    elseif r == 11 then t[i] = pick{"nil", va and "..." or "g()", "f()", "1", "'a'"}
    else t[i] = tostring(R(100)) end
  end
  -- With number keys and nil values, the oracle's own output depends on
  -- string ids if there are string keys as well.
  local r = R(3)
  for i = 1, #t do
    if r == 1 and t[i]:find("^%[") or r == 2 and t[i]:find("nil[ )]*$")
       or r == 3 and (t[i]:find("^[%w_]+=") or t[i]:find("^%[") and not t[i]:find("^%[[-%d.^]+%]=") and not t[i]:find("^%[true%]=") and not t[i]:find("^%[false%]=")) then
      t[i] = pick{ "1", "a", "7" }
    end
  end
  return "{" .. table.concat(t, pick{",", ";", ",\n"}) .. (R(5) == 1 and #t > 0 and "," or "") .. "}"
end
local fndepth, va, loops = 0, true, 0
local function fun(self)
  fndepth = fndepth + 1
  local p = {}
  for i = 1, R(0, 3) do p[i] = var() end
  if R(3) == 1 then p[#p + 1] = "..." end
  local ova, ol = va, loops; va = p[#p] == "..."; loops = 0
  local s = "(" .. table.concat(p, ",") .. ") " .. blk(R(0, 4))
  va, loops = ova, ol
  fndepth = fndepth - 1
  return s .. " end"
end
function short()
  fndepth = fndepth + 1
  local ova, ol = va, loops
  va, loops = false, 0
  local h = R(4)
  if h == 1 then h = pick{"x1", "a", "b", "c"} .. " -> "
  elseif h == 2 then h = "|| -> "
  elseif h == 3 then va = true; h = "|a, ...| -> "
  else h = "|" .. pick{"a", "b,c", "self,d,e"} .. "| -> " end
  local s = h .. (R(3) == 1 and "do " .. blk(R(0, 3)) .. " end" or expr())
  va, loops = ova, ol
  fndepth = fndepth - 1
  return s
end
local function prefix()
  local r = R(8)
  if r <= 4 or depth > 5 then return var() end
  if r == 5 then return "(" .. expr() .. ")" end
  if r == 6 then return prefix_() .. "." .. var() end
  if r == 7 then return prefix_() .. "[" .. expr() .. "]" end
  if R(3) == 1 then
    return prefix_() .. pick{"?." .. var(), "?.[" .. expr() .. "]", "?.(" .. args(2) .. ")", "?.:m(" .. args(1) .. ")", ":m?.(" .. args(1) .. ")", "?.'s'", "?.:m?.{}"}
  end
  return prefix_() .. pick{":m(", "("} .. args(3) .. ")"
end
function prefix_() depth = depth + 1; local s = prefix(); depth = depth - 1; return s end
local bin = { "+", "-", "*", "/", "%", "^", "..", "==", "~=", "<", ">", "<=", ">=", "and", "or", "and", "or", "..",
  "&", "|", "~", "<<", ">>", "~>>", "&&", "||", "!=", "??", "??" }
function expr()
  depth = depth + 1
  local r, s = R(23), nil
  if depth > 6 then r = R(8) end
  if r <= 3 then s = var()
  elseif r == 4 then s = pick(nums)
  elseif r == 5 then s = pick{"'s'", '"a\\nb"', "[[x]]", "''", "'pairs'"}
  elseif r == 6 then s = pick{"nil", "true", "false", va and "..." or "nil"}
  elseif r == 7 then s = prefix()
  elseif r == 8 then s = pick(nums)
  elseif r <= 14 then s = expr() .. " " .. pick(bin) .. " " .. expr()
  elseif r == 15 then s = "(" .. expr() .. ")"
  elseif r == 16 then s = pick{"not ", "- ", "#", "not not ", "!", "~", "~ ", "-"} .. expr()
  elseif r == 17 then s = tab()
  elseif r == 18 and fndepth < 4 then s = "function" .. fun()
  elseif r == 21 then s = expr() .. " ? " .. (R(3) == 1 and expr() or "(" .. expr() .. ")") .. " : " .. expr()
  elseif r == 22 and fndepth < 4 then s = short()
  else s = prefix() end
  depth = depth - 1
  if R(40) == 1 then s = s .. pick{"\n", "\n\n", " --c\n", "\n# " .. R(400) .. "\n", "--[[\n]]"} end
  return s
end
local labels = 0
local function lhs() local s = R(2) == 1 and var() or prefix_() .. pick{"." .. var(), "[" .. expr() .. "]"}; return s end
local function stmt()
  local r = R(24)
  if depth > 7 then r = R(5) end
  depth = depth + 1
  local s
  if r <= 2 then local n = {} for i = 1, R(3) do n[i] = var() end s = "local " .. table.concat(n, ",") if R(5) > 1 then s = s .. " = " .. expr() .. (R(3) == 1 and "," .. expr() or "") end
  elseif r <= 4 then local n = {} for i = 1, pick{1, 1, 1, 2, 3} do n[i] = lhs() end s = table.concat(n, ",") .. " = " .. expr() .. (R(3) == 1 and "," .. expr() or "")
  elseif r == 5 then s = prefix_() .. pick{"(" .. args(3) .. ")", ":m(" .. args(2) .. ")", "'x'", tab()}
  elseif r == 6 then s = "if " .. expr() .. " then " .. blk(R(0, 3)) .. (R(3) == 1 and " elseif " .. expr() .. " then " .. blk(R(0, 2)) or "") .. (R(2) == 1 and " else " .. blk(R(0, 2)) or "") .. " end"
  elseif r <= 11 then
    local l = loops; loops = 1
    local b = blk(R(0, 3))
    if r == 7 then s = "while " .. expr() .. " do " .. b .. " end"
    elseif r == 8 then s = "repeat " .. b .. " until " .. expr()
    elseif r == 9 then s = "for " .. var() .. "=" .. expr() .. "," .. expr() .. (R(2) == 1 and "," .. expr() or "") .. " do " .. b .. " end"
    else s = "for " .. var() .. (R(3) > 1 and "," .. var() or "") .. (R(4) == 1 and "," .. var() or "") .. " in " .. pick{"pairs(" .. expr() .. ")", "next," .. expr(), expr(), prefix_() .. "(" .. args(1) .. ")"} .. " do " .. b .. " end" end
    loops = l
  elseif r == 12 then s = "do " .. blk(R(0, 3)) .. " end"
  elseif r == 13 then s = "local function " .. var() .. fun()
  elseif r == 14 then s = "function " .. var() .. pick{"", ".x", ":m"} .. fun()
  elseif r == 15 and loops > 0 then s = "if " .. expr() .. " then " .. blk(R(0, 1)) .. " break end"
  elseif r == 16 then s = "do return " .. args(3) .. " end"
  elseif r <= 19 then s = lhs() .. pick{" += ", " -= ", "*=", " /= ", " %=", " ..= ", " &= ", " |= ", " ~= ", " <<= ", " >>= ", " ~>>= "} .. expr()
  elseif r == 20 then
    local n = {}
    for i = 1, R(2) do n[i] = pick(consts) end
    s = R(4) == 1 and "const function " .. n[1] .. fun() or "const " .. table.concat(n, ",") .. (R(4) > 1 and " = " .. expr() or "")
  elseif r == 21 and loops > 0 then s = "if " .. expr() .. " then " .. blk(R(0, 1)) .. " continue end"
  elseif r == 22 then
    labels = labels + 1
    local l = "l" .. labels
    if R(2) == 1 then s = "::" .. l .. ":: " .. blk(R(0, 2)) .. " if " .. expr() .. " then goto " .. l .. " end"
    else s = "do " .. blk(R(0, 1)) .. " goto " .. l .. " end " .. pick{"", "local z; ", "f() "} .. " ::" .. l .. "::" end
  elseif r == 23 then s = prefix_() .. "?." .. var() .. pick{" = ", " += "} .. expr()
  elseif r == 24 then s = "\n# " .. R(70000) .. pick{"", " \"n.lua\"", "\"=z\""} .. "\n f()"
  else s = "f()" end
  depth = depth - 1
  return s .. pick{"\n", ";", "\n", " ;"}
end
function blk(n)
  local t = {}
  for i = 1, n do t[i] = stmt() end
  return table.concat(t, " ") .. ((n > 0 and R(5) == 1) and "return " .. args(2) or "")
end
for i = 1, count do
  check("mutation " .. i, mutate())
  depth, loops, va = 0, 0, true
  check("program " .. i, blk(R(12)))
end
