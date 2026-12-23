-- Generate the symbol table, call thunks and callback entries for an app.
-- Must run on lj for wasm32 (the C types have the layout of the target):
--   node luajit ffigen.lua -o out.c [options] app.lua ...
--     --lib name=file.a|file.o[,file...]  static library, name for ffi.load()
--     --js name[=prefix]  functions of a JS library whose names start with
--                      prefix; signatures from the cdefs
--     --cdef file.h    more declarations
--     --all            all exported symbols, not only the declared ones
--     --common file    also add the signatures listed in the file
--     --callbacks n    callback entries per signature (default 4)
--     --no-thunks      only the symbol table
--     --no-thunks-app  only thunks for the signatures from --common
--     --used           only symbols whose name occurs in an app file
--     --list file      also write "library name signature" of each symbol; --all
--                      then includes hidden ones, as those of the C library are
local ffi, bit = require("ffi"), require("bit")

local out, listname, libs, apps, cdefs = nil, nil, {}, {}, {}
local all, thunks, appsigs, used, ncb, common = false, true, true, false, 4, nil
local function die(...) io.stderr:write("ffigen: ", string.format(...), "\n") os.exit(1) end
local function warn(...) io.stderr:write("ffigen: warning: ", string.format(...), "\n") end
local function slurp(name)
  local fp = io.open(name, "rb") or die("cannot open %s", name)
  local s = fp:read("*a"); fp:close(); return s
end
do
  local i = 1
  local function nxt() i = i + 1; return arg[i] or die("missing argument for %s", arg[i-1]) end
  while arg[i] do
    local a = arg[i]
    if a == "-o" then out = nxt()
    elseif a == "--lib" then
      local name, files = nxt():match("^([^=]+)=(.+)$")
      libs[#libs+1] = { name = name, files = files }
    elseif a == "--js" then
      local name, prefix = nxt():match("^([^=]+)=?(.*)$")
      libs[#libs+1] = { name = name, js = prefix }
    elseif a == "--cdef" then cdefs[#cdefs+1] = nxt()
    elseif a == "--all" then all = true
    elseif a == "--common" then common = nxt()
    elseif a == "--callbacks" then ncb = tonumber(nxt())
    elseif a == "--no-thunks" then thunks = false
    elseif a == "--no-thunks-app" then appsigs = false
    elseif a == "--used" then used = true
    elseif a == "--list" then listname = nxt()
    else apps[#apps+1] = a end
    i = i + 1
  end
end

-- Signatures of functions in wasm object files ------------------------------

local byte, sub = string.byte, string.sub
local letter = { [0x7f] = "i", [0x7e] = "l", [0x7d] = "f", [0x7c] = "d" }

local function readobj(s, base, stop, syms)
  if sub(s, base, base+3) ~= "\0asm" then return end
  local p = base + 8
  local function uleb()
    local r, m = 0, 1
    while true do
      local b = byte(s, p); p = p + 1
      r = r + b % 128 * m
      if b < 128 then return r end
      m = m * 128
    end
  end
  local function str() local n = uleb(); p = p + n; return sub(s, p-n, p-1) end
  local function limits() local f = uleb(); uleb(); if f % 2 == 1 then uleb() end end
  local types, funcs, nimp = {}, {}, 0
  while p < stop do
    local id = byte(s, p); p = p + 1
    local size = uleb()
    local e = p + size
    if id == 1 then
      for i = 0, uleb()-1 do
        p = p + 1  -- 0x60
        local a = {}
        for j = 1, uleb() do a[j] = letter[byte(s, p)] or "?"; p = p + 1 end
        local nr, r = uleb(), "v"
        for j = 1, nr do r = letter[byte(s, p)] or "?"; p = p + 1 end
        types[i] = nr < 2 and r .. "(" .. table.concat(a) .. ")" or "?"
      end
    elseif id == 2 then
      for i = 1, uleb() do
        str() str()
        local k = byte(s, p); p = p + 1
        if k == 0 then funcs[nimp] = types[uleb()]; nimp = nimp + 1
        elseif k == 1 then p = p + 1; limits()
        elseif k == 2 then limits()
        elseif k == 3 then p = p + 2
        else p = p + 1; uleb() end
      end
    elseif id == 3 then
      for i = 0, uleb()-1 do funcs[nimp+i] = types[uleb()] end
    elseif id == 0 and str() == "linking" then
      uleb()  -- version
      while p < e do
        local sk = byte(s, p); p = p + 1
        local se = uleb(); se = p + se
        if sk == 8 then
          for i = 1, uleb() do
            local kind = byte(s, p); p = p + 1
            local fl = uleb()
            local undef = bit.band(fl, 0x10) ~= 0
            if kind == 1 then
              local name = str()
              if not undef then
                uleb() uleb() uleb()
                if bit.band(fl, 2) == 0 then
                  syms[name] = { sig = "data", hidden = bit.band(fl, 4) ~= 0 }
                end
              end
            elseif kind == 3 then uleb()
            else
              local idx = uleb()
              if not undef or bit.band(fl, 0x40) ~= 0 then
                local name = str()
                if kind == 0 and not undef and bit.band(fl, 2) == 0 then
                  syms[name] = { sig = funcs[idx], hidden = bit.band(fl, 4) ~= 0 }
                end
              end
            end
          end
        end
        p = se
      end
    end
    p = e
  end
end

local function readfile(name, syms)
  local s = slurp(name)
  if sub(s, 1, 8) ~= "!<arch>\n" then return readobj(s, 1, #s+1, syms) end
  local p = 9
  while p < #s do
    local size = tonumber(sub(s, p+48, p+57):match("%d+"))
    if byte(s, p) ~= 47 or sub(s, p+1, p+1):find("%d") then
      readobj(s, p+60, p+60+size, syms)
    end
    p = p + 60 + size + size % 2
  end
end

for _, lib in ipairs(libs) do
  lib.syms = {}
  for f in (lib.files or ""):gmatch("[^,]+") do readfile(f, lib.syms) end
end

-- Declarations and types used by the app -------------------------------------

local function unescape(s)
  return (s:gsub("\\\r?\n", "\n"):gsub("\\(.)", { n = "\n", t = "\t" }):gsub("\\", ""))
end

-- String literals behind a name, e.g. ffi.cdef[[...]] or cdef("...").
local function literals(src, name, func)
  local p = 1
  while true do
    local _, e = src:find("%f[%w_]" .. name .. "%s*%(?%s*", p)
    if not e then break end
    p = e + 1
    local eq = src:match("^%[(=*)%[", p)
    local q = src:match("^[\"']", p)
    if eq then
      local close = src:find("]" .. eq .. "]", p, true)
      func(src:sub(p + #eq + 2, close - 1))
      p = close
    elseif q then
      local i = p + 1
      while src:sub(i, i) ~= q do i = i + (src:sub(i, i) == "\\" and 2 or 1) end
      func(unescape(src:sub(p + 1, i - 1)))
      p = i
    elseif name == "cdef" and src:sub(e, e) == "(" then
      local _, line = src:sub(1, e):gsub("\n", "")
      func(nil, line + 1)
    end
  end
end

local first = 1
while ffi.typeinfo(first) do first = first + 1 end
for _, f in ipairs(cdefs) do ffi.cdef(slurp(f)) end
local srcs = {}
for i, f in ipairs(apps) do
  srcs[i] = slurp(f)
  literals(srcs[i], "cdef", function(s, line)
    if not s then return warn("%s:%d: cdef without a string literal", f, line) end
    local ok, err = pcall(ffi.cdef, s)
    if not ok then warn("%s: %s", f, err) end
  end)
end
for i in ipairs(apps) do
  for _, name in ipairs { "cast", "typeof", "new", "metatype" } do
    literals(srcs[i], name, function(s)
      if s and s:find("%(") then pcall(ffi.typeof, s) end
    end)
  end
end

-- alias: the names which programs use for a symbol.
local declared, alias, callsig, cbsig = {}, {}, {}, {}
do
  local id = first
  while true do
    local t = ffi.typeinfo(id)
    if not t then break end
    local ct = bit.rshift(t.info, 28)
    if ct == 6 then  -- CT_FUNC
      if t.name then
        local sym = t.name
        local a = t.sib and ffi.typeinfo(t.sib)  -- asm("name") redirection
        if a and bit.rshift(a.info, 28) == 8 and
           bit.band(bit.rshift(a.info, 16), 255) == 4 then sym = a.name end
        declared[sym] = t.sig or "?"
        alias[sym] = alias[sym] or {}
        table.insert(alias[sym], t.name)
      elseif t.sig then
        callsig[t.sig] = true
        cbsig[t.sig] = true
      end
    elseif ct == 12 and t.name then declared[t.name] = "data" end  -- CT_EXTERN
    id = id + 1
  end
end

-- Select the symbols ----------------------------------------------------------

if used then  -- Names outside of the declarations.
  local names = {}
  for _, src in ipairs(srcs) do
    literals(src, "cdef", function(s)
      if s then local a, b = src:find(s, 1, true); if a then src = src:sub(1, a-1) .. src:sub(b+1) end end
    end)
    for name in src:gmatch("[%a_][%w_]*") do names[name] = true end
  end
  for sym in pairs(declared) do
    local isused = names[sym]
    for _, name in ipairs(alias[sym] or {}) do isused = isused or names[name] end
    if not isused then declared[sym] = nil end
  end
end

local found = {}
for _, lib in ipairs(libs) do
  local list = {}
  if lib.js then
    for name, sig in pairs(declared) do
      local other = found[name]
      for _, l in ipairs(libs) do other = other or l.syms[name] end
      if not other and sig ~= "data" and name:sub(1, #lib.js) == lib.js then list[#list+1] = { name = name, sig = sig } end
    end
  else
    for name, s in pairs(lib.syms) do
      local d = declared[name]
      if not found[name] and (d or (all and (not s.hidden or (listname and not name:find("^_"))))) and name ~= "main" and
         s.sig and not s.sig:find("?", 1, true) and name:find("^[%a_][%w_]*$") then
        list[#list+1] = { name = name, sig = s.sig }
        if d and d ~= s.sig then
          warn("%s is declared as %s, but %s has %s", name, d, lib.name, s.sig)
        end
      end
    end
  end
  for _, s in ipairs(list) do
    found[s.name] = true
    if s.sig ~= "data" then callsig[s.sig] = true end
  end
  table.sort(list, function(a, b) return a.name < b.name end)
  lib.list = list
end
do  -- Normal for functions of other platforms.
  local missing = {}
  for name in pairs(declared) do if not found[name] then missing[#missing+1] = name end end
  table.sort(missing)
  if missing[1] then warn("declared, but not in any library: %s", table.concat(missing, " ")) end
end
if not appsigs then callsig, cbsig = {}, {} end
if common then
  for sig in slurp(common):gmatch("%S+%b()") do callsig[sig] = true; cbsig[sig] = true end
end

-- Output ------------------------------------------------------------------------

if listname then
  local fp = assert(io.open(listname, "w"))
  for _, lib in ipairs(libs) do
    for _, s in ipairs(lib.list) do fp:write(lib.name, " ", s.name, " ", s.sig, "\n") end
  end
  fp:close()
end

local o = {}
local function put(...) o[#o+1] = string.format(...) end
local ctype = { v = "void", i = "int", l = "long long", f = "float", d = "double" }
local typeno = { i = 0, l = 1, f = 2, d = 3 }

local function sigbits(sig)
  local n = 1ULL
  for c in sig:sub(3, -2):gmatch(".") do n = n * 4 + typeno[c] end
  return n * 8 + (sig:sub(1, 1) == "v" and 0 or typeno[sig:sub(1, 1)] + 1)
end
local function params(sig, name)
  local t = {}
  for c in sig:sub(3, -2):gmatch(".") do
    t[#t+1] = ctype[c] .. (name and " " .. name .. #t or "")
  end
  return #t > 0 and table.concat(t, ", ") or "void", #t
end
local function sorted(t)
  local r = {}
  for k in pairs(t) do if #k <= 33 then r[#r+1] = k end end
  table.sort(r)
  return r
end

put("/* Generated by ffigen.lua. Compile with -fno-builtin. */")
put('#include "ffi/ccall_wasm.h"\n')
put("#pragma clang diagnostic ignored \"-Wincompatible-library-redeclaration\"\n")

-- Symbols. The declarations only need the right wasm signature.
local symsig, nsymsig, sigorder = {}, 0, {}
for _, lib in ipairs(libs) do
  for _, s in ipairs(lib.list) do
    if s.sig == "data" then put("extern char %s[];", s.name)
    else
      put("extern %s %s(%s);", ctype[s.sig:sub(1, 1)], s.name, (params(s.sig)))
      if not symsig[s.sig] then
        nsymsig = nsymsig + 1
        symsig[s.sig] = nsymsig
        sigorder[nsymsig] = s.sig
      end
    end
  end
end
for i, lib in ipairs(libs) do
  if #lib.list > 0 then
    put("static const char name%d[] =", i)
    for _, s in ipairs(lib.list) do put('  "%s\\0"', s.name) end
    put(";\nstatic void *const sym%d[] = {", i)
    for _, s in ipairs(lib.list) do put("  (void *)%s,", s.name) end
    put("};\nstatic const uint16_t sig%d[] = {", i)
    for _, s in ipairs(lib.list) do put("  %d,", symsig[s.sig] or 0) end
    put("};")
  end
end
put("const WasmLib lj_wasm_lib[] = {")
for i, lib in ipairs(libs) do
  if #lib.list > 0 then
    put('  { "%s", name%d, sym%d, sig%d, %d },', (lib.name:gsub("^lib", "")), i, i, i, #lib.list)
  else
    put('  { "%s", 0, 0, 0, 0 },', (lib.name:gsub("^lib", "")))
  end
end
put("  { 0, 0, 0, 0, 0 }\n};")
put("const WasmSig lj_wasm_symsig[] = {\n  0,")
for _, sig in ipairs(sigorder) do put("  %s,  /* %s */", tostring(sigbits(sig)), sig) end
put("};\n")

-- Thunks.
local list = thunks and sorted(callsig) or {}
local cbs, slot = {}, 0
for i, sig in ipairs(list) do
  local r = sig:sub(1, 1)
  local a = {}
  for c in sig:sub(3, -2):gmatch(".") do a[#a+1] = "a[" .. #a .. "]." .. c end
  put("static void c%d(WasmFunc f, const WasmArg *a, WasmArg *r)  /* %s */\n{ %s((%s (*)(%s))f)(%s); }",
    i, sig, r ~= "v" and "r->" .. r .. " = " or "(void)r; (void)a; ",
    ctype[r], (params(sig)), table.concat(a, ", "))
  if cbsig[sig] and #a <= 17 and ncb > 0 then
    cbs[sig] = slot
    for j = 1, ncb do
      put("static %s b%d(%s)\n{ WasmCbOwner *o = &lj_wasm_owner[%d]; WasmArg *a = o->arg; (void)a;",
        ctype[r], slot, (params(sig, "x")), slot)
      for k = 1, #a do put("  a[%d].%s = x%d;", k-1, sig:sub(2+k, 2+k), k-1) end
      put("  lj_ccallback_run(o->cts, %d);%s }", slot, r ~= "v" and " return a[0]." .. r .. ";" or "")
      slot = slot + 1
    end
  end
end

-- Hash table. Search for a multiplier with few probes.
local k = 1
while 2^k < #list * 1.5 do k = k + 1 end
local best, bestmul, besttab
math.randomseed(1)
for try = 1, #list > 0 and 300 or 0 do
  local mul = 0ULL
  for i = 1, 4 do mul = mul * 65536 + math.random(0, 65535) end
  mul = bit.bor(mul, 1ULL)
  local t, cost, last = {}, 0, 0
  for i, sig in ipairs(list) do
    local h = tonumber(bit.rshift(sigbits(sig) * mul, 64 - k))
    while t[h] do h = h + 1; cost = cost + 1 end
    t[h] = i
    if h > last then last = h end
  end
  if not best or cost < best then best, bestmul, besttab = cost, mul, t; t.last = last end
end
put("static const WasmSigEntry sigs[] = {")
if best then
  for h = 0, math.max(besttab.last, 2^k - 1) do
    local i = besttab[h]
    if i then
      local sig = list[i]
      put("  { %s, c%d, %d, %d },", tostring(sigbits(sig)), i, cbs[sig] or 0, cbs[sig] and ncb or 0)
    else put("  { 0, 0, 0, 0 },") end
  end
end
put("  { 0, 0, 0, 0 }\n};")
if slot > 0 then
  put("static const WasmFunc cbs[] = {")
  for i = 0, slot-1 do put("  (WasmFunc)b%d,", i) end
  put("};\nWasmCbOwner lj_wasm_owner[%d];", slot)
end
put("const WasmSigTab lj_wasm_sigtab = { %s, %d, %d, sigs, %s };", tostring(bestmul or 0ULL),
  best and 64 - k or 1, slot, slot > 0 and "cbs, lj_wasm_owner" or "0, 0")

local fp = assert(io.open(out or die("missing -o"), "w"))
fp:write(table.concat(o, "\n"), "\n")
fp:close()
local nsym = 0
for _, lib in ipairs(libs) do nsym = nsym + #lib.list end
io.stderr:write(string.format("ffigen: %d symbols, %d signatures, %d callback entries, %d extra probes\n",
  nsym, #list, slot, best or 0))
