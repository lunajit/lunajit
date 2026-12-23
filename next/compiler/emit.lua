-- emit(name, source [, chunkname]) loads source and prints what comes out of it,
-- for check.lua: the bytecode or the error message, with the source as a string and
-- in pieces from a reader. The number of calls of the reader must match, too.
local dump, write = string.dump, io.write
local function out(name, fn, err)
  if fn then
    local a, b = dump(fn, "d"), dump(fn, "sd")
    write(name, "\t", #a + #b, "\n", a, b, "\n")
  else
    write(name, "\t", #err, "\n", err, "\n")
  end
end
return function(name, src, chunk)
  local seed = #src + 1  -- The same pieces, no matter how the ones before were read.
  chunk = chunk or "=x"
  name = name:gsub("%c", "?")
  out(name, loadstring(src, chunk))
  -- Pieces of one size, or of mixed sizes.
  local small = #src < 3000
  for _, size in ipairs(small and { 1, 2, 5, 0 } or { 997, 0 }) do
    local pos, calls = 1, 0
    local fn, err = load(function()
      calls = calls + 1
      local n = size
      if n == 0 then
        seed = (seed * 16807) % 2147483647
        n = seed % (small and 12 or 3000) + 1
      end
      local s = src:sub(pos, pos + n - 1)
      pos = pos + n
      if s ~= "" then return s end
    end, chunk)
    out(name .. " pieces " .. size .. " calls " .. calls, fn, err)
  end
end
