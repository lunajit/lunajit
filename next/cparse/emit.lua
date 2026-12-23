-- Runs declarations through the FFI library and prints what comes out of it, for
-- ../compiler/check.lua, which compares two LuaJITs:
--   luajit ../compiler/check.lua <luajit> <reference luajit> <script> [arguments]
-- Needs ffi.typeinfo().
--
-- M.check(source, multi, ...) prints the error message or the type id, and all new
-- elements of the C type table. It returns the error message. Every M.every calls
-- it prints a checksum of the whole table, too. ffi.typeinfo() does not show
-- CType.next. M.lookup() prints what it is for: the id each name resolves to.
local ffi = require("ffi")
local typeinfo, cdef, typeof = ffi.typeinfo, ffi.cdef, ffi.typeof
local bxor, rol, tohex = bit.bxor, bit.rol, bit.tohex
local write, concat = io.write, table.concat

local M = { every = 1 }
local top, calls = 1, 0
while typeinfo(top) do top = top + 1 end

function M.top() return top end

local function sum()
  local h = 0
  for id = 1, top - 1 do
    local t = typeinfo(id)
    h = bxor(rol(h, 5), t.info)
    h = bxor(rol(h, 5), t.size or -2)
    h = bxor(rol(h, 5), t.sib or 0)
    local name = t.name or ""
    for i = 1, #name, 3 do h = bxor(rol(h, 5), name:byte(i)) end
  end
  return tohex(h)
end
M.sum = sum

function M.emit(name, s)
  write((tostring(name):gsub("%c", "?")), "\t", #s, "\n", s, "\n")
end

function M.check(source, multi, ...)
  local ok, res
  if multi then ok, res = pcall(cdef, source, ...) else ok, res = pcall(typeof, source, ...) end
  local t = { source, ok and (multi and "ok" or tonumber(res)) or res }
  if not ok and typeinfo(top) then t[#t + 1] = "not dropped" end
  while true do
    local e = typeinfo(top)
    if not e then break end
    t[#t + 1] = ("%d %s %s %s %s"):format(top, tohex(e.info), tostring(e.size), tostring(e.sib), tostring(e.name))
    top = top + 1
  end
  calls = calls + 1
  -- An old element can only change if it was incomplete.
  if calls % M.every == 0 then t[#t + 1] = sum() end
  M.emit(calls, concat(t, "\n"))
  return not ok and res or nil
end

-- Print which element a name resolves to, as an ordinary name and as a tag. The
-- size of char[NAME] shows the value of a constant.
function M.lookup(name)
  M.check(name, false)
  for _, tag in ipairs{ "struct ", "union ", "enum " } do M.check(tag .. name, false) end
  M.check("char[(" .. name .. ") & 0xfff]", false)
end

return M
