-- Run a script with two LuaJITs and compare what emit.lua prints:
--   luajit check.lua <luajit> <reference luajit> <script> [arguments]
local cmd = " -joff '" .. table.concat(arg, "' '", 3) .. "'"
local a = assert(io.popen(arg[1] .. cmd))
local b = assert(io.popen(arg[2] .. cmd))
local n, bad, bytes = 0, 0, 0
while true do
  local x, y = a:read("*l"), b:read("*l")
  if not x and not y then break end
  n = n + 1
  local lx, ly = (x or ""):match("\t(%d+)$"), (y or ""):match("\t(%d+)$")
  if not lx or not ly then
    print("output is out of step", x, y)
    bad = bad + 1
    break
  end
  local s, t = a:read(lx + 1), b:read(ly + 1)
  bytes = bytes + ly
  if x ~= y or s ~= t then
    bad = bad + 1
    if bad <= 20 then
      print("DIFFERS", x, y)
      if #s < 300 and #t < 300 then print(("%q\n%q"):format(s, t)) end
    end
  end
end
a:close() b:close()
print(n .. " results, " .. bytes .. " bytes, " .. bad .. " different")
os.exit(bad == 0 and n > 0 and 0 or 1)
