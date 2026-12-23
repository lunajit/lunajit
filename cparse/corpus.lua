-- All strings of a file written by gather.lua, for check.lua:
--   check.lua <a> <b> corpus.lua file [first [step]]
-- Without first, all strings go into one C type table. With first and step, only
-- every step-th file is run, for a fresh table per process.
local M = dofile((arg[0]:match("^(.*)/[^/]*$") or ".") .. "/emit.lua")
M.every = 200
local list = dofile(arg[1])
for i = tonumber(arg[2]) or 1, #list, tonumber(arg[3]) or 1 do
  for _, t in ipairs(list[i]) do M.check(t[2], t[1]) end
end
M.emit("end", M.sum())
