-- Throughput on a list of files, as they are and with comments and blank lines
-- removed (the removed text is not counted):
--   taskset -c 2 luajit -joff bench.lua [filelist] [passes]
local list = arg[1] or "corpus.txt"
local passes = tonumber(arg[2] or 9)

local function strip(s)
  local out, p, n = {}, 1, 0
  while true do
    local q = s:find("[\"'%[%-]", p)
    if not q then break end
    n = n + 1; out[n] = s:sub(p, q - 1)
    local c = s:sub(q, q)
    local e
    if c == "-" then
      if s:sub(q, q + 1) == "--" then
        local eq = s:match("^%-%-%[(=*)%[", q)
        if eq then e = select(2, s:find("]" .. eq .. "]", q, true)); n = n + 1; out[n] = " "
        else e = (s:find("\n", q, true) or #s + 1) - 1 end
        p = e + 1
      end
    elseif c == "[" then
      local eq = s:match("^%[(=*)%[", q)
      if eq then e = select(2, s:find("]" .. eq .. "]", q, true)) end
    else
      e = q + 1
      while s:sub(e, e) ~= c do e = e + (s:sub(e, e) == "\\" and 2 or 1) end
    end
    if not (e and p == e + 1) then e = e or q; n = n + 1; out[n] = s:sub(q, e); p = e + 1 end
  end
  out[n + 1] = s:sub(p)
  s = table.concat(out)
  return (s:gsub("[ \t]+\n", "\n"):gsub("\n\n+", "\n"):gsub("^\n", ""))
end

local full, bare, bytes, bbytes = {}, {}, 0, 0
for file in io.lines(list) do
  local h = assert(io.open(file, "rb"))
  local s = h:read("*a")
  h:close()
  local b = strip(s)
  local g = loadstring(b)
  if not g or string.dump(g, "sd") ~= string.dump(loadstring(s), "sd") then b = s end
  full[#full + 1], bare[#bare + 1] = s, b
  bytes, bbytes = bytes + #s, bbytes + #b
end

local function best(f, list)
  local b = 1e9
  for _ = 1, passes do
    collectgarbage()
    local t = os.clock()
    for i = 1, #list do f(list[i]) end
    t = os.clock() - t
    if t < b then b = t end
  end
  return b
end
io.write(#full, " files, ", bytes, " bytes, ", bbytes, " without comments, jit ", tostring(jit.status()), "\n")
local a, b = best(loadstring, full), best(loadstring, bare)
io.write(("as is %6.2f MB/s   without comments %6.2f MB/s\n"):format(bytes / a / 1e6, bbytes / b / 1e6))

-- The averages hide dense files: spread per file over 2 KB.
local speeds = {}
for i = 1, #bare do
  local s = bare[i]
  if #s > 2000 then
    local n = math.ceil(1e5 / #s)
    local b = 1e9
    for _ = 1, 3 do
      local t = os.clock()
      for _ = 1, n do loadstring(s, "=x") end
      t = os.clock() - t
      if t < b then b = t end
    end
    speeds[#speeds + 1] = #s * n / b / 1e6
  end
end
table.sort(speeds)
io.write(("per file, without comments: slowest %.2f, 10%% %.2f, median %.2f MB/s\n"):format(
  speeds[1], speeds[math.ceil(#speeds / 10)], speeds[math.ceil(#speeds / 2)]))
