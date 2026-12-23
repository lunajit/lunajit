-- Compile the library functions which are written in Lua, in comments after
-- LJLIB_LUA(name). Writes host/buildvm_libbc.h, which is used for the build.
-- Derived from LuaJIT, Copyright (C) 2005-2026 Mike Pall. See COPYRIGHT.
--
-- Usage: luajit genlibbc.lua <output file> <C files>
--
-- CHECK_type(var) and PAIRS(t) are replaced by special instructions.
local ffi, bit, vmdef = require("ffi"), require("bit"), require("jit.vmdef")

local BC, BCN = {}, {}
for i = 0, #vmdef.bcnames / 6 - 1 do
  local name = vmdef.bcnames:sub(i * 6 + 1, i * 6 + 6):gsub(" ", "")
  BC[name], BCN[i] = i, name
end

local ITYPE = { str = 5, func = 9, tab = 12, int = 14, num = 15 }  -- ORDER LJ_T

-- The special parts are written as constants, which are found in the bytecode.
local function transform(code)
  local fixup, n = {}, -30000
  code = code:gsub("CHECK_(%w*)%((.-)%)", function(tp, var)
    n = n + 1
    fixup[n] = tp
    return ("%s=%d"):format(var, n)
  end)
  code = code:gsub("PAIRS%((.-)%)", function(var)
    fixup.PAIRS = true
    return ("nil, %s, 0x4dp80"):format(var)
  end)
  return "return " .. code, fixup
end

local function uleb128(p)
  local v, sh = 0, 0
  repeat
    local b = p[0]
    v = v + bit.lshift(bit.band(b, 127), sh)
    sh, p = sh + 7, p + 1
  until b < 128
  return p, v
end

-- Returns the prototype, and offset and number of its instructions.
local function fixup_dump(dump, fixup)
  local buf = ffi.new("uint8_t[?]", #dump + 1, dump)
  local start, size = uleb128(buf + 5)
  local p, nbc = uleb128((uleb128((uleb128(start + 4)))))
  local ofs = tonumber(p - start)
  local rawtab = {}
  for _ = 1, nbc do
    local op, a, b = p[0], p[1], p[3]
    if op == BC.KSHORT then
      local tp = fixup[ffi.cast("int16_t *", p + 2)[0]]
      if tp then
        if tp == "tab" then rawtab[a] = true end
        p[0] = tp == "num" and BC.ISNUM or BC.ISTYPE
        p[2], p[3] = ITYPE[tp], 0
      end
    elseif op == BC.TGETV then
      if rawtab[b] then p[0] = BC.TGETR end
    elseif op == BC.TSETV then
      if rawtab[b] then p[0] = BC.TSETR end
    elseif op == BC.ITERC then
      if fixup.PAIRS then p[0] = BC.ITERN end
    end
    p = p + 4
  end
  -- The upper half of 0x4dp80 becomes LJ_KEYINDEX.
  local code = ffi.string(start, size):gsub("\x80\x80\xcd\xaa\x04", "\xff\xff\xf9\xff\x0f")
  return code, ofs, nbc
end

local outname = table.remove(arg, 1)
local t = { "// This is a generated file. DO NOT EDIT! See host/genlibbc.lua.\n\nstatic const uint8_t libbc_code[] = {" }
local map, total = {}, 0
for _, file in ipairs(arg) do
  local fp = assert(io.open(file))
  local src = fp:read("*a")
  fp:close()
  for name, code in src:gmatch("LJLIB_LUA%(([^)]*)%)%s*/%*(.-)%*/") do
    local lua, fixup = transform(code)
    local bc, ofs, nbc = fixup_dump(string.dump(assert(load(lua, "", "Xdts")), "Xdts"), fixup)
    map[#map + 1] = ('\t{"%s", %d},'):format(name, total)
    total = total + #bc
    t[#t + 1] = "\t// " .. name:gsub("_", ".")
    local line = "\t"
    for i = 1, #bc do
      local x = bc:byte(i)
      local k = i - 1 - ofs
      local isop = k >= 0 and k < nbc * 4 and k % 4 == 0
      line = line .. (isop and "BC_" .. BCN[x] or x) .. ", "
      if #line > 88 then t[#t + 1] = line:sub(1, -2); line = "\t" end
    end
    if line ~= "\t" then t[#t + 1] = line:sub(1, -2) end
  end
end
map[#map + 1] = ("\t{NULL, %d},"):format(total)
t[#t + 1] = "};\n\nstatic const struct {\n\tconst char *name;\n\tint ofs;\n} libbc_map[] = {"
t[#t + 1] = table.concat(map, "\n")
t[#t + 1] = "};\n"
local fp = assert(io.open(outname, "wb"))
fp:write(table.concat(t, "\n"))
fp:close()
