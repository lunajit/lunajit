-- The files of a list, for check.lua: check.lua <a> <b> compare.lua [filelist]
local emit = dofile("emit.lua")
for path in io.lines(arg[1] or "corpus.txt") do
  local f = assert(io.open(path, "rb"))
  emit(path, f:read("*a"), "@" .. path)
  f:close()
end
