-- Random signatures: calls, varargs, callbacks. Writes <dir>/fuzz.c and <dir>/fuzz.lua.
local dir, ncase, seed = arg[1], tonumber(arg[2] or 400), tonumber(arg[3] or 1)
math.randomseed(seed)
local R = math.random
local c, l, h = {}, {}, {}
local function pc(...) c[#c+1] = string.format(...) end
local function pl(...) l[#l+1] = string.format(...) end
local scal = {
  { "bool", function() return R(0, 1) end }, { "int8_t", function() return R(-128, 127) end },
  { "uint8_t", function() return R(0, 255) end }, { "int16_t", function() return R(-32768, 32767) end },
  { "uint16_t", function() return R(0, 65535) end }, { "int32_t", function() return R(-2^30, 2^30)*2 end },
  { "uint32_t", function() return R(0, 2^30)*3 end }, { "int64_t", "i64" }, { "uint64_t", "u64" },
  { "float", function() return R(-1000, 1000)/8 end }, { "double", function() return R(-2^30, 2^30)/1024 end },
  { "void *", "ptr" },
}
local function val(k)
  local t = scal[k]
  if t[2] == "i64" then
    local s = string.format("%s%d%09d", R(2) == 1 and "-" or "", R(1, 9e8), R(0, 999999999))
    return s .. "LL", s .. "LL"
  elseif t[2] == "u64" then
    local s = string.format("%d%09d", R(1, 9e8), R(0, 999999999))
    return s .. "ULL", s .. "ULL"
  elseif t[2] == "ptr" then
    local n = R(1, 2^28)*4
    return "(void *)" .. n, "ptr(" .. n .. ")"
  end
  local v = string.format("%.17g", t[2]())
  if t[1] == "bool" then return v, v == "1" and "true" or "false" end
  if t[1] == "uint32_t" then return v .. "u", v end
  return "(" .. t[1] .. ")" .. v, v
end
-- A type is { cname, leaves = { {path, scalar kind [, bits]} } }
local structs = 0
local function scalar(k) return { scal[k][1], leaves = { { "", k } } } end
local function mkstruct(depth)
  structs = structs + 1
  local name = "S" .. structs
  local union = R(8) == 1
  local n = R(10) <= 5 and 1 or R(2, 4)
  if R(30) == 1 then n = 0 end
  local t = { name, leaves = {}, struct = true }
  local d = {}
  for i = 1, n do
    local f
    if depth < 3 and R(4) == 1 then f = mkstruct(depth + 1) else f = scalar(R(#scal)) end
    local dim, bits = "", ""
    local r = R(10)
    if r == 1 then dim = "[1]" elseif r == 2 then dim = "[" .. R(2, 3) .. "]"
    elseif r == 3 and not f.struct and f.leaves[1][2] >= 6 and f.leaves[1][2] <= 7 then bits = " : 5" end
    d[#d+1] = "  " .. f[1] .. " f" .. i .. dim .. bits .. ";"
    if not union or i == 1 then
      for j = 0, dim == "" and 0 or tonumber(dim:match("%d")) - 1 do
        for _, lf in ipairs(f.leaves) do
          t.leaves[#t.leaves+1] = { ".f" .. i .. (dim ~= "" and "[" .. j .. "]" or "") .. lf[1], lf[2], lf[3] or bits ~= "" }
        end
      end
    end
  end
  h[#h+1] = (union and "union " or "struct ") .. name .. " {\n" .. table.concat(d, "\n") .. "\n};\ntypedef " ..
    (union and "union " or "struct ") .. name .. " " .. name .. ";"
  return t
end
local complex = { { "_Complex float", 1 }, { "_Complex double", 1 } }
local function mktype(nostruct)
  local r = R(10)
  if r <= 6 or nostruct then return scalar(R(#scal)) end
  return mkstruct(1)
end
local function leafval(lf)
  if lf[3] then local v = tostring(lf[2] == 7 and R(0, 31) or R(-16, 15)); return v, v end
  return val(lf[2])
end
-- Lua code to create a value, C code to create it, and checks.
local function luamake(t, vals)
  if not t.struct then return vals[1][2] end
  local s = {}
  for i, lf in ipairs(t.leaves) do s[i] = "s" .. lf[1] .. "=" .. vals[i][2] end
  return "(function() local s=ffi.new('" .. t[1] .. "') " .. table.concat(s, " ") .. " return s end)()"
end
local function luacheck(t, vals, e, what)
  for i, lf in ipairs(t.leaves) do pl("  check(%s%s, %s, %q)", e, lf[1], vals[i][2], what) end
end
local function vals(t) local v = {} for i, lf in ipairs(t.leaves) do v[i] = { leafval(lf) } end return v end
local ncb, nva = 0, 0
for i = 1, ncase do
  local va, cb = R(5) == 1, R(3) == 1
  local rt = R(8) == 1 and { "void", leaves = {} } or mktype(cb)
  local n = R(0, 12)
  if va and n == 0 then n = 1 end
  local at, av, ps, as = {}, {}, {}, {}
  local nfix = va and R(1, n) or n
  local vak = { 6, 7, 8, 9, 11, 12 }
  for j = 1, n do
    at[j] = j > nfix and scalar(vak[R(#vak)]) or mktype(cb)
    av[j] = vals(at[j])
    if j <= nfix then ps[#ps+1] = at[j][1] .. " a" .. j end
  end
  local rv = vals(rt)
  if va then ps[#ps+1] = "..."; nva = nva + 1 end
  local proto = string.format("%s f%d(%s)", rt[1], i, #ps > 0 and table.concat(ps, ", ") or "void")
  h[#h+1] = proto .. ";"
  pc("%s\n{", proto)
  if rt[1] ~= "void" then
    pc("  %s r;", rt[1])
    if rt.struct then pc("  memset(&r, 0, sizeof(r));") end
    for k, lf in ipairs(rt.leaves) do pc("  r%s = %s;", lf[1], rv[k][1]) end
  end
  if va then pc("  va_list ap; va_start(ap, a%d);", nfix) end
  for j = 1, n do
    if j > nfix then pc("  if (va_arg(ap, %s) != %s) bad(%d, %d);", at[j][1], av[j][1][1], i, j)
    else
      for k, lf in ipairs(at[j].leaves) do pc("  if (a%d%s != %s) bad(%d, %d);", j, lf[1], av[j][k][1], i, j) end
      if at[j].struct then pc("  memset(&a%d, 0x5a, sizeof(a%d));", j, j) end
    end
  end
  if va then pc("  va_end(ap);") end
  if rt[1] ~= "void" then pc("  return r;") end
  pc("}")
  for j = 1, n do
    local s = luamake(at[j], av[j])
    if j > nfix and at[j][2] ~= 11 and not at[j].struct then
      s = ("ffi.new('%s', %s)"):format(at[j][1], s)
    end
    as[j] = s
  end
  pl("T[%d] = function()", i)
  pl("  local r = C.f%d(%s)", i, table.concat(as, ", "))
  if rt[1] ~= "void" then luacheck(rt, rv, "r", "result of f" .. i) end
  if cb and not va then
    ncb = ncb + 1
    local ts, vs = {}, {}
    for j = 1, n do ts[j] = at[j][1]; vs[j] = av[j][1][1] end
    local ty = string.format("%s (*cb)(%s)", rt[1], n > 0 and table.concat(ts, ", ") or "void")
    h[#h+1] = string.format("void g%d(%s);", i, ty)
    pc("void g%d(%s)\n{", i, ty)
    if rt[1] ~= "void" then pc("  if (cb(%s) != %s) bad(%d, 100);", table.concat(vs, ", "), rv[1][1], i)
    else pc("  cb(%s);", table.concat(vs, ", ")) end
    pc("}")
    local names = {}
    for j = 1, n do names[j] = "a" .. j end
    pl("  local called = 0")
    pl("  local cb = ffi.cast(%q, function(%s)", ty:gsub("cb", ""), table.concat(names, ", "))
    pl("  called = called + 1; check(select('#', %s), %d, 'nargs')", n > 0 and table.concat(names, ", ") or "nil, nil" , n > 0 and n or 2)
    for j = 1, n do luacheck(at[j], av[j], names[j], "callback arg") end
    if rt[1] ~= "void" then pl("  return %s", rv[1][2]) end
    pl("  end)\n  C.g%d(cb); C.g%d(cb) cb:free()\n  check(called, 2, 'called')", i, i)
  end
  pl("end")
end
local head = table.concat(h, "\n") .. "\nint fuzz_result(void);\n"
local fp = io.open(dir .. "/fuzz.c", "w")
fp:write('#include <stdint.h>\n#include <stdbool.h>\n#include <stdarg.h>\n#include <string.h>\n#include <stdio.h>\n',
  head, "static int nbad;\nint fuzz_result(void) { int n = nbad; nbad = 0; return n; }\n",
  "static void bad(int f, int a) { nbad++; printf(\"f%d: bad arg %d\\n\", f, a); }\n", table.concat(c, "\n"), "\n")
fp:close()
fp = io.open(dir .. "/fuzz.lua", "w")
fp:write('local ffi = require("ffi")\nffi.cdef[[\n', head, "]]\nlocal C, T, nbad = ffi.C, {}, 0\n",
  "local function ptr(n) return ffi.cast('void *', n) end\n",
  "local function check(a, b, what) if a ~= b then nbad = nbad + 1; print(what, a, b) end end\n",
  table.concat(l, "\n"),
  string.format("\nfor i = 1, #T do for _ = 1, 3 do T[i]() end if i %% 50 == 0 then collectgarbage() end end\nassert(C.fuzz_result() + nbad == 0, 'fuzz failed')\nprint('%d calls, %d with varargs, %d callback types')\nprint('fuzz: ok')\n", ncase, nva, ncb))
fp:close()
